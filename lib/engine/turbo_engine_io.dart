import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

import '../core/models.dart';
import 'resilient_download_manager.dart';
import 'request_rate_limiter.dart';
import 'multi_recipient_scheduler.dart';
import 'pairing_crypto.dart';
import 'pairing_ticket.dart';
import 'local_network_policy.dart';
import 'turbo_engine.dart';
import 'turbo_engine_stub.dart';
import '../platform/native_bridge.dart';

TurboEnginePlatform createTurboEnginePlatform() => _IoTurboEngine();

class _IoTurboEngine implements TurboEnginePlatform {
  static const int _maxChunkBytes = 4 * 1024 * 1024; // 4 MB hard cap per chunk
  static const int _maxUploadBytes = 10 * 1024 * 1024 * 1024;
  static const int _maxUploadChunks = 20480;
  static const int _maxConcurrentUploads = 3;
  static const Duration _stagingRetention = Duration(hours: 24);

  HttpServer? _server;
  RawDatagramSocket? _udpSocket;
  Timer? _beaconTimer;

  final Random _secureRng = Random.secure();
  final PairingTicketAuthority _pairingTicketAuthority = PairingTicketAuthority();
  final SlidingWindowRateLimiter _requestRateLimiter =
      SlidingWindowRateLimiter(maxRequests: 1200, window: Duration(seconds: 10));
  final Set<String> _pausedTransfers = {};
  final Map<String, ResilientDownloadManager> _activeDownloadManagers = {};

  final _peerController = StreamController<PeerDevice>.broadcast();
  final _fileController = StreamController<IncomingWebFile>.broadcast();
  final _incomingProgressController =
      StreamController<RealTransferProgress>.broadcast();
  final _sessionController =
      StreamController<IncomingTransferSession>.broadcast();

  String _deviceName = 'TurboDrop Device';
  String _destinationFolder = '';
  int _port = 53318;
  String _localIp = '127.0.0.1';
  List<String> _allLocalIps = [];
  int _receivedCount = 0;
  bool _readyToReceive = false;
  late String _sessionToken = _generateSecureToken();

  final Map<String, String> _sharedSendFiles = {};
  final Map<String, String> _sharedFileCrcCache = {};
  final Map<String, String> _sharedFileCrcCacheKeys = {};
  final Map<String, int> _incomingBytesByUpload = {};
  final Map<String, Stopwatch> _incomingWatchByUpload = {};
  final Map<String, Map<int, int>> _incomingChunkLengths = {};
  final Set<String> _activeIncomingUploads = {};
  final Map<String, DateTime> _incomingUploadTouchedAt = {};
  final Map<String, Future<void>> _incomingUploadLocks = {};
  final Map<String, ({String fileName, DateTime expiresAt})> _downloadTickets = {};
  final Map<String, ({SecretKey key, DateTime expiresAt, Map<String, int> nonceChunks})> _incomingSecureSessions = {};

  Future<T> _withIncomingUploadLock<T>(
    String uploadId,
    Future<T> Function() action,
  ) async {
    final previous = _incomingUploadLocks[uploadId] ?? Future<void>.value();
    final release = Completer<void>();
    final queued = previous.then((_) => release.future);
    _incomingUploadLocks[uploadId] = queued;
    await previous;
    try {
      return await action();
    } finally {
      release.complete();
      if (identical(_incomingUploadLocks[uploadId], queued)) {
        _incomingUploadLocks.remove(uploadId);
      }
    }
  }

  String _generateSecureToken() => List.generate(
    16,
    (_) => _secureRng.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ).join();

  bool _constantTimeEquals(String a, String b) {
    if (a.isEmpty || a.length != b.length) return false;
    var diff = 0;
    for (var i = 0; i < a.length; i++) {
      diff |= a.codeUnitAt(i) ^ b.codeUnitAt(i);
    }
    return diff == 0;
  }

  Future<String> _createPairingProof(String token, String transcript) =>
      TurboDropPairingCrypto.createTranscriptProof(
        secretKey: SecretKey(utf8.encode(token)),
        transcript: transcript,
      );

  Future<String> _createSecureRequestProof(
    SecretKey key,
    String method,
    String path,
    String uploadId,
    String detail,
  ) => TurboDropPairingCrypto.createTranscriptProof(
    secretKey: key,
    transcript: 'TurboDrop/v1/request/$method/$path/$uploadId/$detail',
  );

  Future<bool> _verifyPairingProof(HttpRequest req) async {
    final context = (req.headers.value('x-turbo-pairing-context') ?? '').trim();
    if (context.isEmpty || context.length > 128) return false;
    final expected = await _createPairingProof(
      _sessionToken,
      'TurboDrop/v1/pairing/${req.method}/${req.uri.path}/$context',
    );
    final proofHeader = req.uri.path == '/api/turbodrop/download'
        ? (req.method == 'HEAD' ? 'x-turbo-head-proof' : 'x-turbo-get-proof')
        : 'x-turbo-pairing-proof';
    if (req.uri.path == '/api/turbodrop/download' &&
        context != (req.uri.queryParameters['name'] ?? '')) {
      return false;
    }
    return _constantTimeEquals(expected, req.headers.value(proofHeader) ?? '');
  }

  Future<bool> _verifySecureUploadProof(
    HttpRequest req,
    String uploadId,
    String detail,
  ) async {
    final session = _incomingSecureSessions[uploadId];
    if (session == null || !DateTime.now().isBefore(session.expiresAt)) {
      _incomingSecureSessions.remove(uploadId);
      return false;
    }
    final expected = await _createSecureRequestProof(
      session.key,
      req.method,
      req.uri.path,
      uploadId,
      detail,
    );
    return _constantTimeEquals(
      expected,
      req.headers.value('x-turbo-session-proof') ?? '',
    );
  }

  bool _isAuthorized(HttpRequest req) {
    for (final cookie in req.cookies) {
      if (cookie.name == 'td_session' &&
          _constantTimeEquals(cookie.value, _sessionToken)) {
        return true;
      }
    }
    final headerToken = (req.headers.value('x-turbo-token') ?? '').trim();
    if (_constantTimeEquals(headerToken, _sessionToken)) return true;

    // Safari redeems the QR ticket once, receives an HttpOnly same-origin
    // cookie, and then removes the ticket from the address bar. The cookie
    // contains the session secret but is never readable by page JavaScript.
    if (req.uri.path == '/ios') {
      final portalTicket = (req.uri.queryParameters['ticket'] ?? '').trim();
      if (!_pairingTicketAuthority.consumeBootstrap(portalTicket)) {
        return false;
      }
      req.response.cookies.add(
        Cookie('td_session', _sessionToken)
          ..httpOnly = true
          ..path = '/'
          ..sameSite = SameSite.strict,
      );
      return true;
    }
    if (req.uri.path == '/api/turbodrop/download') {
      final ticket = (req.uri.queryParameters['ticket'] ?? '').trim();
      final grant = _downloadTickets[ticket];
      return ticket.isNotEmpty &&
          grant != null &&
          DateTime.now().isBefore(grant.expiresAt);
    }
    return false;
  }

  @override
  Stream<PeerDevice> get onPeerDiscovered => _peerController.stream;

  @override
  Stream<IncomingWebFile> get onIncomingWebFile => _fileController.stream;

  @override
  Stream<RealTransferProgress> get onIncomingProgress =>
      _incomingProgressController.stream;

  @override
  Stream<IncomingTransferSession> get onIncomingSession =>
      _sessionController.stream;

  @override
  String get sessionToken => _sessionToken;

  @override
  void setTransferPaused(String transferId, bool paused) {
    final manager = _activeDownloadManagers[transferId];
    if (paused) {
      _pausedTransfers.add(transferId);
      manager?.pause(transferId);
    } else {
      _pausedTransfers.remove(transferId);
      manager?.resume(transferId);
    }
  }

  @override
  bool isTransferPaused(String transferId) =>
      _pausedTransfers.contains(transferId);

  Future<void> _waitWhilePaused(
    String transferId,
    void Function() onPausedTick,
  ) async {
    var notified = false;
    while (_pausedTransfers.contains(transferId)) {
      if (!notified) {
        notified = true;
        onPausedTick();
      }
      await Future<void>.delayed(const Duration(milliseconds: 180));
    }
  }

  @override
  Future<WebDropStatus> startLocalServer({
    required String deviceName,
    required String destinationFolder,
    required SpeedProfile speedProfile,
    int preferredPort = 53318,
  }) async {
    _deviceName = deviceName;
    _destinationFolder = destinationFolder;
    await _cleanupStaleStageDirectories();
    await _refreshLocalIps();

    if (_server == null) {
      _sessionToken = _generateSecureToken();
      // Mobile transfer listeners bind only to the selected LAN address.
      // Desktop builds keep wildcard binding for multi-interface PC use.
      final bindAddress = (Platform.isAndroid || Platform.isIOS)
          ? (InternetAddress.tryParse(_localIp) ?? InternetAddress.anyIPv4)
          : InternetAddress.anyIPv4;
      try {
        _server = await HttpServer.bind(bindAddress, preferredPort);
      } catch (_) {
        _server = await HttpServer.bind(bindAddress, 0);
      }
      _port = _server!.port;
      _server!.listen(_handleRequest);
    }
    if (Platform.isAndroid) {
      await NativePlatformBridge.setTransferForegroundService(enabled: true);
    }

    await _startUdpDiscovery();
    await broadcastDiscoveryPing(
      deviceName: _deviceName,
      mode: CompatMode.turboDropNative,
    );

    _pairingTicketAuthority.clear();
    final pairingTicket = _pairingTicketAuthority.issueBootstrap();
    return WebDropStatus(
      isRunning: true,
      url: 'http://$_localIp:$_port/ios?ticket=${Uri.encodeQueryComponent(pairingTicket)}',
      localIp: _localIp,
      port: _port,
      receivedFilesCount: _receivedCount,
      sessionToken: _sessionToken,
      pairingTicket: pairingTicket,
    );
  }

  Future<void> _refreshLocalIps() async {
    final found = <String>[];
    try {
      final interfaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
        includeLoopback: false,
      );
      for (final iface in interfaces) {
        final name = iface.name.toLowerCase();
        // Skip cellular 4G/5G and VPN/virtual interfaces
        if (name.contains('rmnet') ||
            name.contains('ccmni') ||
            name.contains('pdp') ||
            name.contains('wwan') ||
            name.contains('clat') ||
            name.contains('tun') ||
            name.contains('ppp') ||
            name.contains('dummy')) {
          continue;
        }
        for (final addr in iface.addresses) {
          if (!addr.isLoopback && !addr.address.startsWith('169.254.')) {
            found.add(addr.address);
          }
        }
      }
    } catch (_) {}
    _allLocalIps = found;
    _localIp = found.firstWhere(
      (ip) => ip.startsWith('192.168.43.') || ip.startsWith('192.168.49.'),
      orElse: () => found.firstWhere(
        (ip) => ip.startsWith('192.168.') || ip.startsWith('10.'),
        orElse: () => found.isNotEmpty ? found.first : '127.0.0.1',
      ),
    );
  }

  Future<void> _startUdpDiscovery() async {
    if (_udpSocket != null) return;
    try {
      _udpSocket = await RawDatagramSocket.bind(
        InternetAddress.anyIPv4,
        53317,
        reuseAddress: true,
      );
      _udpSocket!.broadcastEnabled = true;
      _udpSocket!.listen((event) {
        if (event == RawSocketEvent.read) {
          final dg = _udpSocket?.receive();
          if (dg == null) return;
          final senderIp = dg.address.address;
          try {
            final decoded = jsonDecode(utf8.decode(dg.data));
            if (decoded is Map<String, dynamic>) {
              final qosNonce = decoded['qosProbe'];
              if (qosNonce is String && qosNonce.isNotEmpty && qosNonce.length <= 96) {
                _udpSocket?.send(
                  utf8.encode(jsonEncode({'qosProbeReply': qosNonce})),
                  dg.address,
                  dg.port,
                );
                return;
              }
              if (_allLocalIps.contains(senderIp) || senderIp == _localIp) return;
              final alias =
                  (decoded['alias'] ??
                          decoded['deviceName'] ??
                          'TurboDrop Peer')
                      .toString();
              final ready = decoded['readyToReceive'] == true;
              final protocol = ready
                  ? 'TurboDrop • مستعد للاستقبال ✅'
                  : (decoded['protocol']?.toString() ??
                        (decoded.containsKey('fingerprint')
                            ? 'LocalSend v2'
                            : 'TurboDrop LAN'));
              final port = (decoded['port'] is int)
                  ? decoded['port'] as int
                  : 53318;
              _peerController.add(
                PeerDevice(
                  id: 'lan_$senderIp:$port',
                  name: alias,
                  platform: _guessPlatform(
                    decoded['deviceModel']?.toString() ?? '',
                  ),
                  ip: senderIp,
                  port: port,
                  protocolLabel: protocol,
                  linkBand: ready ? 'LAN Ready to Receive' : 'LAN Direct',
                  estimatedMbps: 0,
                ),
              );

              if (decoded['isReply'] != true) {
                _sendUdpAnnouncementTo(dg.address, isReply: true);
              }
            }
          } catch (_) {}
        }
      });
    } catch (_) {}
  }

  void _sendUdpAnnouncementTo(InternetAddress target, {required bool isReply}) {
    final socket = _udpSocket;
    if (socket == null) return;
    final payload = jsonEncode({
      'alias': _deviceName,
      'deviceName': _deviceName,
      'deviceModel': Platform.operatingSystem,
      'protocol': _readyToReceive
          ? 'TurboDrop Ready to Receive'
          : 'TurboDrop Hyper-Turbo v3',
      'readyToReceive': _readyToReceive,
      'port': _port,
      'maxStreams': 20,
      'maxParallelStreams': 20,
      'announce': true,
      'isReply': isReply,
    });
    try {
      socket.send(utf8.encode(payload), target, 53317);
    } catch (_) {}
  }

  DevicePlatformKind _guessPlatform(String model) {
    final m = model.toLowerCase();
    if (m.contains('iphone') || m.contains('ipad') || m.contains('ios')) {
      return DevicePlatformKind.ios;
    }
    if (m.contains('win')) return DevicePlatformKind.windows;
    if (m.contains('mac')) return DevicePlatformKind.macos;
    if (m.contains('linux')) return DevicePlatformKind.linux;
    return DevicePlatformKind.android;
  }

  @override
  Future<void> updateDestinationFolder(String path) async {
    _destinationFolder = path;
  }

  @override
  Future<void> setReceiveMode(bool ready) async {
    _readyToReceive = ready;
    _beaconTimer?.cancel();
    if (ready) {
      await _refreshLocalIps();
      await broadcastDiscoveryPing(
        deviceName: _deviceName,
        mode: CompatMode.turboDropNative,
      );
      _beaconTimer = Timer.periodic(const Duration(seconds: 2), (_) {
        broadcastDiscoveryPing(
          deviceName: _deviceName,
          mode: CompatMode.turboDropNative,
        );
      });
    }
  }

  @override
  Future<void> setSharedSendQueue(List<String> filePaths) async {
    _sharedSendFiles.clear();
    final seenPaths = <String>{};
    for (final rawPath in filePaths) {
      final p = rawPath.trim();
      if (p.isEmpty || !seenPaths.add(p)) continue;
      final f = File(p);
      if (!await f.exists()) continue;

      final originalName = _sanitizeName(f.uri.pathSegments.last);
      if (originalName.isEmpty) continue;
      final dot = originalName.lastIndexOf('.');
      final stem = dot > 0 ? originalName.substring(0, dot) : originalName;
      final extension = dot > 0 ? originalName.substring(dot) : '';
      var name = originalName;
      var suffix = 2;
      while (_sharedSendFiles.containsKey(name)) {
        name = '$stem ($suffix)$extension';
        suffix++;
      }
      _sharedSendFiles[name] = p;
      _sharedFileCrcCache.remove(p);
      _sharedFileCrcCacheKeys.remove(p);
    }
  }

  @override
  Future<void> broadcastDiscoveryPing({
    required String deviceName,
    required CompatMode mode,
  }) async {
    _deviceName = deviceName;
    await _refreshLocalIps();
    final targets = <String>{'255.255.255.255'};
    for (final ip in _allLocalIps) {
      final parts = ip.split('.');
      if (parts.length == 4) {
        targets.add('${parts[0]}.${parts[1]}.${parts[2]}.255');
        targets.add('${parts[0]}.${parts[1]}.${parts[2]}.1');
      }
    }
    targets.addAll([
      '192.168.43.1',
      '192.168.43.255',
      '192.168.49.1',
      '192.168.137.1',
    ]);

    for (final ipStr in targets) {
      try {
        _sendUdpAnnouncementTo(InternetAddress(ipStr), isReply: false);
      } catch (_) {}
    }
  }

  @override
  Future<List<PeerDevice>> scanLanPeers({required String deviceName}) async {
    _deviceName = deviceName;
    await _refreshLocalIps();

    // Discovery is passive and bounded: announce over UDP broadcast, then
    // collect authenticated-capable TurboDrop peer advertisements. Do not
    // sweep every address in a /24 subnet with 254 TCP/HTTP probes.
    final localIps = <String>{..._allLocalIps, _localIp, '127.0.0.1'};
    final found = <String, PeerDevice>{};
    final subscription = _peerController.stream.listen((peer) {
      if (!localIps.contains(peer.ip)) {
        found[peer.id] = peer;
      }
    });

    try {
      await broadcastDiscoveryPing(
        deviceName: deviceName,
        mode: CompatMode.turboDropNative,
      );
      await Future<void>.delayed(const Duration(milliseconds: 1500));
    } finally {
      await subscription.cancel();
    }

    return found.values.toList(growable: false);
  }

  @override
  Future<PeerDevice?> probePeerByIp(
    String ip, {
    int port = 53318,
    String sessionToken = '',
  }) async {
    final cleanIp = ip.trim();
    if (!LocalNetworkPolicy.isLocalTransferAddress(cleanIp)) return null;
    final peer = await _quickProbeHttpPeer(
      cleanIp,
      port,
      timeoutMs: 2500,
      knownToken: sessionToken,
    );
    if (peer != null) {
      _peerController.add(peer);
    }
    return peer;
  }

  @override
  Future<String?> redeemPairingTicket(
    String ip, {
    int port = 53318,
    required String ticket,
  }) async {
    final cleanIp = ip.trim();
    if (!LocalNetworkPolicy.isLocalTransferAddress(cleanIp) ||
        ticket.length < 32 ||
        ticket.length > 128) {
      return null;
    }
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 4);
    try {
      final request = await client
          .postUrl(
            Uri(
              scheme: 'http',
              host: cleanIp,
              port: port,
              path: '/api/turbodrop/pairing/redeem',
            ),
          )
          .timeout(const Duration(seconds: 5));
      request.headers.contentType = ContentType.json;
      request.write(jsonEncode({'ticket': ticket}));
      final response = await request.close().timeout(
        const Duration(seconds: 5),
      );
      final body = await utf8.decoder.bind(response).join();
      if (response.statusCode != HttpStatus.ok || body.length > 2048) {
        return null;
      }
      final decoded = jsonDecode(body);
      if (decoded is! Map<String, dynamic> || decoded['ok'] != true) {
        return null;
      }
      final token = (decoded['sessionToken'] ?? '').toString();
      return RegExp(r'^[a-fA-F0-9]{32,}  Future<PeerDevice?> _quickProbeHttpPeer(
    String ip,
    int port, {
    required int timeoutMs,
    String knownToken = '',
  }) async {
    Socket? tcp;
    try {
      tcp = await Socket.connect(
        ip,
        port,
        timeout: Duration(milliseconds: timeoutMs),
      );
      tcp.destroy();
    } catch (_) {
      return null;
    }

    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 2);
    try {
      final req = await client.getUrl(
        Uri.parse('http://$ip:$port/api/turbodrop/info'),
      );
      final res = await req.close().timeout(const Duration(seconds: 2));
      if (res.statusCode != HttpStatus.ok) {
        await res.drain<void>();
        return null;
      }
      final body = await utf8.decoder.bind(res).join();
      final json = jsonDecode(body) as Map<String, dynamic>;
      final name = (json['deviceName'] ?? 'TurboDrop Device').toString();
      final ready = json['readyToReceive'] == true;

      // Public /info only proves that a device exists. A supplied QR token must
      // also pass the protected authentication endpoint before this peer can be
      // used by the pairing flow.
      if (knownToken.isNotEmpty) {
        final authReq = await client.getUrl(
          Uri.parse('http://$ip:$port/api/turbodrop/auth'),
        );
        authReq.headers.set('X-Turbo-Pairing-Context', 'probe');
        authReq.headers.set('X-Turbo-Pairing-Proof', await _createPairingProof(
          knownToken,
          'TurboDrop/v1/pairing/GET/${authReq.uri.path}/probe',
        ));
        final authRes = await authReq.close().timeout(
          const Duration(seconds: 2),
        );
        final authBody = await utf8.decoder.bind(authRes).join();
        if (authRes.statusCode != HttpStatus.ok) return null;
        final authJson = jsonDecode(authBody) as Map<String, dynamic>;
        if (authJson['authenticated'] != true ||
            authJson['deviceName'] != name) {
          return null;
        }
      }

      // Retain the token only after protected verification has succeeded.
      final peerToken = knownToken;
      return PeerDevice(
        id: 'lan_$ip:$port',
        name: name,
        platform: _guessPlatform((json['platform'] ?? '').toString()),
        ip: ip,
        port: port,
        protocolLabel: ready
            ? (peerToken.isEmpty
                ? 'TurboDrop • امسح QR للربط الآمن'
                : 'TurboDrop • مستعد للاستقبال ✅')
            : 'TurboDrop LAN Connected',
        linkBand: ready ? 'LAN Ready to Receive' : 'LAN Direct',
        estimatedMbps: 0,
        sessionToken: peerToken,
        maxParallelStreams: max(
          1,
          min((json['maxParallelStreams'] as num?)?.toInt() ?? 8, 32),
        ),
      );
    } catch (_) {
      return null;
    } finally {
      client.close(force: true);
    }
  }

  @override
  Future<bool> notifySessionStart({
    required PeerDevice peer,
    required String sessionId,
    required String senderName,
    required List<SessionManifestFile> files,
  }) async {
    if (!LocalNetworkPolicy.isLocalTransferAddress(peer.ip) ||
        peer.sessionToken.isEmpty) {
      return false;
    }
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 6);
    try {
      final uri = Uri.parse(
        'http://${peer.ip}:${peer.port}/api/turbodrop/session-start',
      );
      final req = await client.postUrl(uri);
      req.headers.set('X-Turbo-Pairing-Context', sessionId);
      req.headers.set('X-Turbo-Pairing-Proof', await _createPairingProof(
        peer.sessionToken,
        'TurboDrop/v1/pairing/POST/${uri.path}/$sessionId',
      ));
      req.headers.contentType = ContentType.json;
      req.write(
        jsonEncode({
          'sessionId': sessionId,
          'senderName': senderName,
          'files': files
              .map(
                (f) => {
                  'name': f.fileName,
                  'sizeBytes': f.sizeBytes,
                  'category': f.category,
                },
              )
              .toList(),
        }),
      );
      final res = await req.close().timeout(const Duration(seconds: 6));
      final responseBody = await utf8.decoder.bind(res).join();
      if (res.statusCode != HttpStatus.ok) return false;
      final acknowledgement = jsonDecode(responseBody) as Map<String, dynamic>;
      return acknowledgement['ok'] == true &&
          acknowledgement['count'] == files.length;
    } catch (_) {
      return false;
    } finally {
      client.close(force: true);
    }
  }

  /// Sends file bytes over up to 20 independent HTTP lanes. Upload IDs are stable
  /// for an unchanged source/peer pair so interrupted transfers can resume.
  @override
  Future<RealSendResult> sendRealFileToPeer({
    required PeerDevice peer,
    required String filePath,
    required String fileName,
    required String senderName,
    required SpeedProfile speedProfile,
    int? maxParallelStreams,
    bool vaultToVault = false,
    void Function(RealTransferProgress progress)? onProgress,
    MultiRecipientChunkDispatcher? scheduleChunk,
    String? schedulerSessionId,
    String? transferIdOverride,
  }) async {
    if (!LocalNetworkPolicy.isLocalTransferAddress(peer.ip)) {
      return RealSendResult(
        success: false,
        errorMessage: 'TurboDrop local-only mode refused a non-local network address.',
      );
    }
    if (peer.sessionToken.isEmpty) {
      return RealSendResult(
        success: false,
        errorMessage: 'لا يوجد تصريح اقتران لهذا الجهاز. امسح رمز QR الذي يعرضه جهاز الاستقبال أولاً.',
      );
    }
    final file = File(filePath);
    if (!await file.exists()) {
      return RealSendResult(
        success: false,
        errorMessage: 'File not found: $filePath',
      );
    }

    final stat = await file.stat();
    final totalBytes = stat.size;
    final chunkSize = min(speedProfile.chunkSizeKb * 1024, _maxChunkBytes);
    final concurrency = min(
      maxParallelStreams ?? speedProfile.maxStreams,
      min(peer.maxParallelStreams, 20),
    ).clamp(1, 20).toInt();
    final totalChunks = max(1, (totalBytes / chunkSize).ceil());
    final identity = utf8.encode(
      '$senderName|${peer.name}|$fileName|$totalBytes|${stat.modified.microsecondsSinceEpoch}',
    );
    final transferDigest = await Sha256().hash(identity);
    final uploadId = transferIdOverride ??
        'tx_${transferDigest.bytes.take(16).map((b) => b.toRadixString(16).padLeft(2, '0')).join()}';
    if (!RegExp(r'^[A-Za-z0-9_-]{1,96}$').hasMatch(uploadId)) {
      return const RealSendResult(
        success: false,
        errorMessage: 'Invalid transfer identifier.',
      );
    }
    // Full-file checksum is streamed from disk (constant memory) and is checked
    // again by the receiver before the final atomic rename.
    final expectedFileCrc = await _streamFileCrc32(file);
    final sw = Stopwatch()..start();
    var sentBytes = 0;

    onProgress?.call(
      RealTransferProgress(
        transferId: uploadId,
        fileName: fileName,
        peerName: peer.name,
        peerId: peer.id,
        transferredBytes: 0,
        totalBytes: totalBytes,
        speedMBps: 0,
        activeStreams: 0,
        isOutgoing: true,
        completed: false,
      ),
    );

    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 12)
      ..maxConnectionsPerHost = max(32, concurrency * 2 + 2);
    // Dart's per-client pool can bottleneck parallel uploads on some runtimes.
    // Give each negotiated lane its own one-connection pool, then reuse that
    // lane connection for subsequent batches.
    final laneClients = List<HttpClient>.generate(
      concurrency,
      (_) => HttpClient()
        ..connectionTimeout = const Duration(seconds: 12)
        ..maxConnectionsPerHost = 1,
      growable: false,
    );

    var secureSessionEstablished = false;
    try {
      // Native transfers fail closed when X25519 session negotiation fails.
      final localEphemeral = await TurboDropPairingCrypto.createEphemeralKey();
      final clientNonce = List<int>.generate(32, (_) => _secureRng.nextInt(256));
      final clientPublicKeyB64 = base64Url.encode(localEphemeral.publicKey);
      final clientNonceB64 = base64Url.encode(clientNonce);
      final clientTranscript = 'TurboDrop/v1/handshake/client/$uploadId/$clientPublicKeyB64/$clientNonceB64';
      final clientProof = await _createPairingProof(peer.sessionToken, clientTranscript);
      final secureSessionRequest = await client.postUrl(Uri.parse(
        'http://${peer.ip}:${peer.port}/api/turbodrop/secure-session',
      ));
      secureSessionRequest.headers.contentType = ContentType.json;
      secureSessionRequest.write(jsonEncode({
        'uploadId': uploadId,
        'publicKey': clientPublicKeyB64,
        'clientNonce': clientNonceB64,
        'proof': clientProof,
      }));
      final secureSessionResponse = await secureSessionRequest.close().timeout(const Duration(seconds: 12));
      final secureSessionBody = await utf8.decoder.bind(secureSessionResponse).join();
      if (secureSessionResponse.statusCode != HttpStatus.ok) {
        throw HttpException('Secure transfer negotiation failed: HTTP ${secureSessionResponse.statusCode}');
      }
      final secureSessionJson = jsonDecode(secureSessionBody) as Map<String, dynamic>;
      if (secureSessionJson['version'] != 1) throw const FormatException('Unsupported secure transfer protocol version.');
      final serverPublicKeyB64 = (secureSessionJson['publicKey'] ?? '').toString();
      final saltB64 = (secureSessionJson['salt'] ?? '').toString();
      final serverTranscript = 'TurboDrop/v1/handshake/server/$uploadId/$clientPublicKeyB64/$serverPublicKeyB64/$saltB64/$clientNonceB64';
      final expectedServerProof = await _createPairingProof(peer.sessionToken, serverTranscript);
      if (!_constantTimeEquals(expectedServerProof, (secureSessionJson['serverProof'] ?? '').toString())) {
        throw const FormatException('Secure peer identity proof failed.');
      }
      final sessionKey = await localEphemeral.derivePeerSessionKey(
        remotePublicKey: base64Url.decode(serverPublicKeyB64),
        salt: base64Url.decode(saltB64),
        sessionContext: uploadId,
      );
      secureSessionEstablished = true;


      // Ask the receiver which chunks are already durably stored. This makes a
      // retry (including after an app restart on the sender) skip intact chunks.
      final statusUri = Uri.parse(
        'http://${peer.ip}:${peer.port}/api/turbodrop/upload-status'
        '?uploadId=$uploadId&totalBytes=$totalBytes&totalChunks=$totalChunks&chunkSize=$chunkSize',
      );
      final statusReq = await client.getUrl(statusUri);
      final statusDetail = '$totalBytes/$totalChunks/$chunkSize';
      statusReq.headers.set('X-Turbo-Secure-Version', '1');
      statusReq.headers.set('X-Turbo-Session-Proof', await _createSecureRequestProof(
        sessionKey, 'GET', statusUri.path, uploadId, statusDetail,
      ));
      final statusRes = await statusReq.close().timeout(const Duration(seconds: 12));
      final statusBody = await utf8.decoder.bind(statusRes).join();
      final receivedChecksums = <String, String>{};
      if (statusRes.statusCode == HttpStatus.ok) {
        final statusJson = jsonDecode(statusBody) as Map<String, dynamic>;
        if (statusJson['completed'] == true &&
            (statusJson['crc32'] ?? '').toString().toUpperCase() == expectedFileCrc) {
          onProgress?.call(RealTransferProgress(
            transferId: uploadId,
            fileName: fileName,
            peerName: peer.name,
        peerId: peer.id,
            transferredBytes: totalBytes,
            totalBytes: totalBytes,
            speedMBps: 0,
            activeStreams: 0,
            isOutgoing: true,
            isEncrypted: secureSessionEstablished,
            completed: true,
          ));
          return RealSendResult(
            success: true,
            bytesSent: totalBytes,
            crc32Hex: expectedFileCrc,
            avgSpeedMBps: 0,
          );
        }
        final rawChecksums = statusJson['chunks'];
        if (rawChecksums is Map) {
          for (final entry in rawChecksums.entries) {
            receivedChecksums[entry.key.toString()] = entry.value.toString().toUpperCase();
          }
        }
      } else if (statusRes.statusCode != HttpStatus.notFound) {
        throw HttpException('Could not resume upload: HTTP ${statusRes.statusCode}');
      }

      for (var baseIdx = 0; baseIdx < totalChunks; baseIdx += concurrency) {
        // Real Pause / Resume check between batches!
        await _waitWhilePaused(uploadId, () {
          onProgress?.call(
            RealTransferProgress(
              transferId: uploadId,
              fileName: fileName,
              peerName: peer.name,
        peerId: peer.id,
              transferredBytes: sentBytes,
              totalBytes: totalBytes,
              speedMBps: 0,
              activeStreams: 0,
              isOutgoing: true,
                isEncrypted: secureSessionEstablished,
              completed: false,
              paused: true,
            ),
          );
        });

        final batchCount = min(concurrency, totalChunks - baseIdx);
        final futures = <Future<void>>[];
        // Prepare each bounded batch before opening sockets so slow local AEAD
        // work cannot serialize network lanes one at a time.
        final sendBarrier = Completer<void>();

        for (var offsetIdx = 0; offsetIdx < batchCount; offsetIdx++) {
          final chunkIdx = baseIdx + offsetIdx;
          futures.add(() async {
            final start = chunkIdx * chunkSize;
            final len = min(chunkSize, totalBytes - start);
            final raf = await file.open();
            late final List<int> slice;
            try {
              await raf.setPosition(start);
              slice = len > 0 ? await raf.read(len) : <int>[];
            } finally {
              await raf.close();
            }

            final crc = Crc32.hex(slice);
            // Receiver already has this exact chunk; do not waste bandwidth.
            if (receivedChecksums['$chunkIdx'] == crc) {
              sentBytes += slice.length;
              return;
            }
            final encryptedChunk = await TurboDropPairingCrypto.encryptChunk(
              sessionKey: sessionKey,
              plaintext: slice,
              transferId: uploadId,
              chunkIndex: chunkIdx,
            );
            final wireBytes = Uint8List.fromList([
              ...encryptedChunk.nonce,
              ...encryptedChunk.mac,
              ...encryptedChunk.cipherText,
            ]);
            await sendBarrier.future;
            Future<void> executeChunk() async {
              var uploaded = false;
              Object? lastErr;

            for (var attempt = 1; attempt <= 15; attempt++) {
              try {
                final uri = Uri.parse(
                  'http://${peer.ip}:${peer.port}/api/turbodrop/upload-chunk'
                  '?uploadId=$uploadId&chunk=$chunkIdx&crc32=$crc',
                );
                final req = await laneClients[offsetIdx].postUrl(uri);
                req.headers.set('X-Turbo-Upload-Id', uploadId);
                req.headers.set('X-Turbo-Chunk-Index', '$chunkIdx');
                req.headers.set('X-Turbo-Total-Chunks', '$totalChunks');
                req.headers.set('X-Turbo-Total-Bytes', '$totalBytes');
                req.headers.set('X-Turbo-Parallel-Streams', '$concurrency');
                req.headers.set(
                  'X-Turbo-File-Name',
                  Uri.encodeComponent(fileName),
                );
                req.headers.set(
                  'X-Turbo-Sender-Name',
                  Uri.encodeComponent(senderName),
                );
                req.headers.set('X-Chunk-CRC32', crc);
                req.headers.set('X-Turbo-Secure-Version', '1');
                final chunkProofDetail = [
                  '$chunkIdx',
                  '$totalChunks',
                  '$totalBytes',
                  Uri.encodeComponent(fileName),
                  Uri.encodeComponent(senderName),
                  '$concurrency',
                  crc,
                ].join('|');
                req.headers.set('X-Turbo-Session-Proof', await _createSecureRequestProof(
                  sessionKey, 'POST', '/api/turbodrop/upload-chunk', uploadId, chunkProofDetail,
                ));
                req.headers.contentLength = wireBytes.length;
                req.add(wireBytes);

                final res = await req.close().timeout(
                  const Duration(seconds: 25),
                );
                final respText = await utf8.decoder.bind(res).join();
                if (res.statusCode == HttpStatus.ok) {
                  uploaded = true;
                  break;
                }
                lastErr = 'HTTP ${res.statusCode}: $respText';
              } catch (e) {
                lastErr = e;
              }
              final backoffMs = min(8000, 250 * (1 << min(attempt - 1, 5)));
              await Future<void>.delayed(Duration(milliseconds: backoffMs));
            }

            if (!uploaded) {
              throw HttpException(
                'Chunk $chunkIdx failed after retries: $lastErr',
              );
            }

            sentBytes += slice.length;
            final sec = max(sw.elapsedMilliseconds / 1000.0, 0.05);
            final mbps = (sentBytes / (1024 * 1024)) / sec;
            onProgress?.call(
              RealTransferProgress(
                transferId: uploadId,
                fileName: fileName,
                peerName: peer.name,
        peerId: peer.id,
                transferredBytes: min(sentBytes, totalBytes),
                totalBytes: totalBytes,
                speedMBps: mbps,
                activeStreams: batchCount,
                isOutgoing: true,
                isEncrypted: secureSessionEstablished,
                completed: false,
              ),
            );

            }
            if (scheduleChunk != null) {
              await scheduleChunk(
                RecipientChunkTask(
                  peerId: peer.id,
                  sessionId: schedulerSessionId ?? uploadId,
                  payloadId: uploadId,
                  chunkIndex: chunkIdx,
                ),
                executeChunk,
              );
            } else {
              await executeChunk();
            }
          }());
        }

        sendBarrier.complete();
        await Future.wait(futures);
      }

      final commitUri = Uri.parse(
        'http://${peer.ip}:${peer.port}/api/turbodrop/commit-upload',
      );
      final commitReq = await client.postUrl(commitUri);
      commitReq.headers.set('X-Turbo-Secure-Version', '1');
      commitReq.headers.set('X-Turbo-Upload-Id', uploadId);
      final commitContext = [
        fileName,
        senderName,
        '$totalChunks',
        '$totalBytes',
        expectedFileCrc,
        '$concurrency',
        vaultToVault ? '1' : '0',
      ].join('|');
      commitReq.headers.set('X-Turbo-Commit-Context', commitContext);
      commitReq.headers.set('X-Turbo-Session-Proof', await _createSecureRequestProof(
        sessionKey, 'POST', commitUri.path, uploadId, commitContext,
      ));
      commitReq.headers.contentType = ContentType.json;
      commitReq.write(
        jsonEncode({
          'uploadId': uploadId,
          'fileName': fileName,
          'senderName': senderName,
          'totalChunks': totalChunks,
          'totalBytes': totalBytes,
          'expectedCrc32': expectedFileCrc,
          'parallelStreams': concurrency,
          'vaultToVault': vaultToVault,
        }),
      );
      final commitRes = await commitReq.close().timeout(
        const Duration(seconds: 30),
      );
      final commitBody = await utf8.decoder.bind(commitRes).join();
      final decoded = jsonDecode(commitBody) as Map<String, dynamic>;

      if (commitRes.statusCode != HttpStatus.ok || decoded['ok'] != true) {
        final msg = (decoded['error'] ?? 'Commit failed').toString();
        onProgress?.call(
          RealTransferProgress(
            transferId: uploadId,
            fileName: fileName,
            peerName: peer.name,
        peerId: peer.id,
            transferredBytes: sentBytes,
            totalBytes: totalBytes,
            speedMBps: 0,
            activeStreams: 0,
            isOutgoing: true,
                isEncrypted: secureSessionEstablished,
            completed: false,
            failed: true,
            errorMessage: msg,
          ),
        );
        return RealSendResult(success: false, errorMessage: msg);
      }

      final sec = max(sw.elapsedMilliseconds / 1000.0, 0.05);
      final avgSpeed = (totalBytes / (1024 * 1024)) / sec;
      final crcHex = (decoded['crc32'] ?? '').toString();

      onProgress?.call(
        RealTransferProgress(
          transferId: uploadId,
          fileName: fileName,
          peerName: peer.name,
        peerId: peer.id,
          transferredBytes: totalBytes,
          totalBytes: totalBytes,
          speedMBps: avgSpeed,
          activeStreams: 0,
          isOutgoing: true,
                isEncrypted: secureSessionEstablished,
          completed: true,
        ),
      );

      return RealSendResult(
        success: true,
        bytesSent: totalBytes,
        crc32Hex: crcHex,
        avgSpeedMBps: avgSpeed,
      );
    } catch (e) {
      onProgress?.call(
        RealTransferProgress(
          transferId: uploadId,
          fileName: fileName,
          peerName: peer.name,
        peerId: peer.id,
          transferredBytes: sentBytes,
          totalBytes: totalBytes,
          speedMBps: 0,
          activeStreams: 0,
          isOutgoing: true,
                isEncrypted: secureSessionEstablished,
          completed: false,
          failed: true,
          errorMessage: e.toString(),
        ),
      );
      return RealSendResult(success: false, errorMessage: e.toString());
    } finally {
      _pausedTransfers.remove(uploadId);
      for (final laneClient in laneClients) {
        laneClient.close(force: true);
      }
      client.close(force: true);
    }
  }

  /// Pulls queued files with peer-negotiated parallel Range lanes and durable
  /// per-chunk checkpoints, CRC verification, and pause/resume support.
  @override
  Future<int> pullQueuedFilesFromPeer({
    required PeerDevice peer,
    required String destinationFolder,
    required SpeedProfile speedProfile,
    int? maxParallelStreams,
    bool vaultToVault = false,
    void Function(RealTransferProgress progress)? onProgress,
    void Function(List<SessionManifestFile> manifest)? onManifestLoaded,
  }) async {
    if (peer.sessionToken.isEmpty ||
        !LocalNetworkPolicy.isLocalTransferAddress(peer.ip)) {
      return 0;
    }
    final targetDir = Directory(
      destinationFolder.isEmpty ? _storageDir().path : destinationFolder,
    );
    if (!await targetDir.exists()) {
      await targetDir.create(recursive: true);
    }

    final concurrency = min(
      maxParallelStreams ?? speedProfile.maxStreams,
      min(peer.maxParallelStreams, 20),
    ).clamp(1, 20).toInt();
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 12)
      ..maxConnectionsPerHost = concurrency + 2;
    var pulledCount = 0;

    try {
      final listUri = Uri.parse(
        'http://${peer.ip}:${peer.port}/api/turbodrop/files?queuedOnly=1',
      );
      final listReq = await client.getUrl(listUri);
      listReq.headers.set('X-Turbo-Pairing-Context', 'files');
      listReq.headers.set('X-Turbo-Pairing-Proof', await _createPairingProof(
        peer.sessionToken,
        'TurboDrop/v1/pairing/GET/${listUri.path}/files',
      ));
      final listRes = await listReq.close().timeout(const Duration(seconds: 10));
      if (listRes.statusCode != HttpStatus.ok) {
        await listRes.drain<void>();
        return 0;
      }
      final body = await utf8.decoder.bind(listRes).join();
      final decoded = jsonDecode(body) as Map<String, dynamic>;
      final rawFiles = (decoded['files'] as List<dynamic>?) ?? const [];

      final manifest = rawFiles
          .whereType<Map<dynamic, dynamic>>()
          .map((entry) => SessionManifestFile(
                fileName: _sanitizeName((entry['name'] ?? '').toString()),
                sizeBytes: (entry['sizeBytes'] as num?)?.toInt() ?? 0,
                category: 'Incoming',
              ))
          .where((m) => m.fileName.isNotEmpty)
          .toList();
      if (manifest.isNotEmpty) onManifestLoaded?.call(manifest);

      final manager = ResilientDownloadManager(
        chunkSizeBytes: min(speedProfile.chunkSizeKb * 1024, _maxChunkBytes),
        maxRetriesPerChunk: 15,
        retryBaseDelay: const Duration(milliseconds: 350),
        maxParallelChunks: concurrency,
      );

      for (final entry in rawFiles.whereType<Map<dynamic, dynamic>>()) {
        final safeName = _sanitizeName((entry['name'] ?? '').toString());
        final totalBytes = (entry['sizeBytes'] as num?)?.toInt() ?? 0;
        final etag = (entry['etag'] ?? '').toString();
        final expectedCrc = (entry['crc32'] ?? '').toString();
        if (safeName.isEmpty || totalBytes < 0 || totalBytes > _maxUploadBytes) {
          continue;
        }

        final identity = utf8.encode(
          '${peer.name}:${peer.port}|$safeName|$totalBytes|$etag',
        );
        final digest = await Sha256().hash(identity);
        final transferId =
            'pull_${digest.bytes.take(16).map((b) => b.toRadixString(16).padLeft(2, '0')).join()}';
        final downloadChunkSize = min(speedProfile.chunkSizeKb * 1024, _maxChunkBytes);
        final localEphemeral = await TurboDropPairingCrypto.createEphemeralKey();
        final clientNonce = List<int>.generate(32, (_) => _secureRng.nextInt(256));
        final clientPublicKeyB64 = base64Url.encode(localEphemeral.publicKey);
        final clientNonceB64 = base64Url.encode(clientNonce);
        final clientTranscript = 'TurboDrop/v1/handshake/client/$transferId/$clientPublicKeyB64/$clientNonceB64';
        final clientProof = await _createPairingProof(peer.sessionToken, clientTranscript);
        final handshakeReq = await client.postUrl(Uri.parse(
          'http://${peer.ip}:${peer.port}/api/turbodrop/secure-session',
        ));
        handshakeReq.headers.contentType = ContentType.json;
        handshakeReq.write(jsonEncode({
          'uploadId': transferId,
          'publicKey': clientPublicKeyB64,
          'clientNonce': clientNonceB64,
          'proof': clientProof,
        }));
        final handshakeRes = await handshakeReq.close().timeout(const Duration(seconds: 12));
        final handshakeBody = await utf8.decoder.bind(handshakeRes).join();
        if (handshakeRes.statusCode != HttpStatus.ok) {
          throw HttpException('Secure download negotiation failed: HTTP ${handshakeRes.statusCode}');
        }
        final handshakeJson = jsonDecode(handshakeBody) as Map<String, dynamic>;
        if (handshakeJson['version'] != 1) throw const FormatException('Unsupported secure download protocol.');
        final serverPublicKeyB64 = (handshakeJson['publicKey'] ?? '').toString();
        final saltB64 = (handshakeJson['salt'] ?? '').toString();
        final serverTranscript = 'TurboDrop/v1/handshake/server/$transferId/$clientPublicKeyB64/$serverPublicKeyB64/$saltB64/$clientNonceB64';
        final expectedServerProof = await _createPairingProof(peer.sessionToken, serverTranscript);
        if (!_constantTimeEquals(expectedServerProof, (handshakeJson['serverProof'] ?? '').toString())) {
          throw const FormatException('Secure download peer proof failed.');
        }
        final downloadSessionKey = await localEphemeral.derivePeerSessionKey(
          remotePublicKey: base64Url.decode(serverPublicKeyB64),
          salt: base64Url.decode(saltB64),
          sessionContext: transferId,
        );
        final downloadUri = Uri.parse(
          'http://${peer.ip}:${peer.port}/api/turbodrop/download'
          '?name=${Uri.encodeQueryComponent(safeName)}',
        );

        void emitSnapshot(ResilientDownloadSnapshot snapshot) {
          final isCompleted = snapshot.state == DownloadState.completed;
          final isPaused = snapshot.state == DownloadState.paused;
          final isFailed = snapshot.state == DownloadState.failed;
          final progress = RealTransferProgress(
            transferId: transferId,
            fileName: safeName,
            peerName: peer.name,
        peerId: peer.id,
            transferredBytes: min(snapshot.downloadedBytes, totalBytes),
            totalBytes: totalBytes,
            speedMBps: snapshot.speedMBps,
            activeStreams: (isCompleted || isPaused || isFailed)
                ? 0
                : (snapshot.state == DownloadState.downloading
                    ? min(
                        concurrency,
                        max(1, (totalBytes / min(speedProfile.chunkSizeKb * 1024, _maxChunkBytes)).ceil()),
                      )
                    : 0),
            isOutgoing: false,
            isEncrypted: true,
            completed: isCompleted,
            paused: isPaused,
            failed: isFailed,
            errorMessage: snapshot.errorDetail,
          );
          onProgress?.call(progress);
          _incomingProgressController.add(progress);
        }

        _activeDownloadManagers[transferId] = manager;
        late final ResilientDownloadSnapshot snapshot;
        try {
          snapshot = await manager.download(
            id: transferId,
            url: downloadUri.toString(),
            destinationDir: targetDir.path,
            fileName: safeName,
            expectedShaOrCrc32: expectedCrc.isEmpty ? null : expectedCrc,
            requestHeaders: {
              'X-Turbo-Pairing-Context': safeName,
              'X-Turbo-Head-Proof': await _createPairingProof(
                peer.sessionToken,
                'TurboDrop/v1/pairing/HEAD/${downloadUri.path}/$safeName',
              ),
              'X-Turbo-Get-Proof': await _createPairingProof(
                peer.sessionToken,
                'TurboDrop/v1/pairing/GET/${downloadUri.path}/$safeName',
              ),
              'X-Turbo-Secure-Version': '1',
              'X-Turbo-Download-Id': transferId,
              'X-Turbo-Download-Chunk-Size': '$downloadChunkSize',
            },
            decryptChunk: (chunkIndex, wireBytes) async {
              if (wireBytes.length < 28) {
                throw const FormatException('Encrypted download chunk is truncated.');
              }
              return TurboDropPairingCrypto.decryptChunk(
                sessionKey: downloadSessionKey,
                encrypted: EncryptedTransferChunk(
                  nonce: wireBytes.sublist(0, 12),
                  mac: wireBytes.sublist(12, 28),
                  cipherText: wireBytes.sublist(28),
                ),
                transferId: transferId,
                chunkIndex: chunkIndex,
              );
            },
            onProgress: emitSnapshot,
          );
        } finally {
          try {
            final closeUri = Uri.parse(
              'http://${peer.ip}:${peer.port}/api/turbodrop/secure-session-close',
            );
            final closeReq = await client.postUrl(closeUri);
            closeReq.headers.set('X-Turbo-Secure-Version', '1');
            closeReq.headers.set('X-Turbo-Upload-Id', transferId);
            closeReq.headers.set('X-Turbo-Session-Proof', await _createSecureRequestProof(
              downloadSessionKey, 'POST', closeUri.path, transferId, 'close',
            ));
            final closeRes = await closeReq.close().timeout(const Duration(seconds: 8));
            await closeRes.drain<void>();
          } catch (_) {}
          _activeDownloadManagers.remove(transferId);
          _pausedTransfers.remove(transferId);
        }

        if (snapshot.state != DownloadState.completed) {
          // Keep verified chunk files and manifest. A later retry resumes only
          // missing or damaged ranges; never delete a user's partial progress.
          continue;
        }

        final savedFile = File(snapshot.finalPath);
        if (!await savedFile.exists()) continue;
        final finalLen = await savedFile.length();
        _receivedCount++;
        pulledCount++;
        final crcHex = snapshot.crc32Hex.isNotEmpty
            ? snapshot.crc32Hex
            : await _streamFileCrc32(savedFile);
        _fileController.add(
          IncomingWebFile(
            fileName: savedFile.uri.pathSegments.last,
            sizeBytes: finalLen,
            savedPath: savedFile.path,
            checksumHex: crcHex,
            senderName: peer.name,
            vaultToVault: vaultToVault,
          ),
        );
      }
      return pulledCount;
    } catch (_) {
      return pulledCount;
    } finally {
      client.close(force: true);
    }
  }

  Future<Map<String, dynamic>?> _readValidUploadReceipt(String uploadId) async {
    try {
      final receiptFile = File(
        '${_storageDir().path}${Platform.pathSeparator}.td_receipts'
        '${Platform.pathSeparator}$uploadId.json',
      );
      if (!await receiptFile.exists()) return null;
      final receipt = jsonDecode(await receiptFile.readAsString())
          as Map<String, dynamic>;
      final savedName = (receipt['savedName'] ?? '').toString();
      final sizeBytes = (receipt['sizeBytes'] as num?)?.toInt() ?? -1;
      final expectedCrc = (receipt['crc32'] ?? '').toString().toUpperCase();
      if (savedName.isEmpty ||
          savedName == '.' ||
          savedName == '..' ||
          savedName.contains('/') ||
          savedName.contains(String.fromCharCode(92)) ||
          sizeBytes < 0 ||
          expectedCrc.isEmpty) {
        return null;
      }
      final savedFile = File(
        '${_storageDir().path}${Platform.pathSeparator}$savedName',
      );
      if (!await savedFile.exists() || await savedFile.length() != sizeBytes) {
        return null;
      }
      if (await _streamFileCrc32(savedFile) != expectedCrc) return null;
      return receipt;
    } catch (_) {
      return null;
    }
  }

  Future<void> _writeUploadReceipt({
    required String uploadId,
    required String originalName,
    required String savedName,
    required int sizeBytes,
    required String crc32,
  }) async {
    final receiptDir = Directory(
      '${_storageDir().path}${Platform.pathSeparator}.td_receipts',
    );
    await receiptDir.create(recursive: true);
    final receiptFile = File(
      '${receiptDir.path}${Platform.pathSeparator}$uploadId.json',
    );
    final tempFile = File('${receiptFile.path}.tmp');
    if (await tempFile.exists()) await tempFile.delete();
    await tempFile.writeAsString(
      jsonEncode({
        'uploadId': uploadId,
        'originalName': originalName,
        'savedName': savedName,
        'sizeBytes': sizeBytes,
        'crc32': crc32,
        'completedAt': DateTime.now().toIso8601String(),
      }),
      flush: true,
    );
    if (await receiptFile.exists()) await receiptFile.delete();
    await tempFile.rename(receiptFile.path);
  }

  /// Computes full IEEE CRC32 in streaming 256KB blocks (zero OOM on multi-GB files!).
  Future<String> _cachedFileCrc32(File file, FileStat stat) async {
    final cacheKey = '${stat.size}:${stat.modified.microsecondsSinceEpoch}';
    if (_sharedFileCrcCacheKeys[file.path] == cacheKey) {
      final cached = _sharedFileCrcCache[file.path];
      if (cached != null) return cached;
    }
    final crc = await _streamFileCrc32(file);
    _sharedFileCrcCacheKeys[file.path] = cacheKey;
    _sharedFileCrcCache[file.path] = crc;
    return crc;
  }

  Future<String> _streamFileCrc32(File file) async {
    var crc = 0;
    await for (final chunk in file.openRead()) {
      crc = Crc32.compute(chunk, crc);
    }
    return crc.toRadixString(16).padLeft(8, '0').toUpperCase();
  }

  /// Keep interrupted transfers for up to 24 hours, including across app restarts.
  /// The newest staged chunk timestamp is used so resumed transfers are not
  /// discarded merely because the receiver process was restarted.
  Future<void> _cleanupStaleStageDirectories() async {
    final root = _storageDir();
    if (!await root.exists()) return;
    final cutoff = DateTime.now().subtract(_stagingRetention);
    await for (final entity in root.list(followLinks: false)) {
      if (entity is! Directory ||
          !entity.path.split(Platform.pathSeparator).last.startsWith('.td_stage_')) {
        continue;
      }
      var lastTouched = (await entity.stat()).modified;
      await for (final child in entity.list(followLinks: false)) {
        final modified = (await child.stat()).modified;
        if (modified.isAfter(lastTouched)) lastTouched = modified;
      }
      if (lastTouched.isBefore(cutoff)) {
        try {
          await entity.delete(recursive: true);
        } catch (_) {
          // A concurrent writer may still own the staging directory.
        }
      }
    }
  }

  Directory _storageDir() => Directory(
    _destinationFolder.isEmpty
        ? Directory.systemTemp.path
        : _destinationFolder,
  );

  String _sanitizeName(String raw) =>
      raw.replaceAll(RegExp(r'[^a-zA-Z0-9._\-\u0600-\u06FF ]'), '_')
          .replaceAll(RegExp(r'^\.+'), '')
          .trim();

  /// Avoid silently replacing a file that already exists at the destination.
  Future<File> _availableDestinationFile(Directory dir, String rawName) async {
    final safeName = _sanitizeName(rawName);
    final dot = safeName.lastIndexOf('.');
    final stem = dot > 0 ? safeName.substring(0, dot) : safeName;
    final ext = dot > 0 ? safeName.substring(dot) : '';
    var candidate = File('${dir.path}${Platform.pathSeparator}$safeName');
    var suffix = 1;
    while (await candidate.exists()) {
      candidate = File(
        '${dir.path}${Platform.pathSeparator}$stem (${suffix++})$ext',
      );
    }
    return candidate;
  }

  void _applyRestrictedCors(HttpRequest req) {
    final origin = req.headers.value('origin');
    if (origin != null &&
        (origin == 'http://$_localIp:$_port' ||
            origin == 'http://127.0.0.1:$_port' ||
            origin == 'http://localhost:$_port')) {
      req.response.headers.set('Access-Control-Allow-Origin', origin);
      req.response.headers.set('Vary', 'Origin');
    }
    req.response.headers.set(
      'Access-Control-Allow-Methods',
      'GET, HEAD, POST, OPTIONS',
    );
    req.response.headers.set(
      'Access-Control-Allow-Headers',
      'Content-Type, Range, If-Range, X-Turbo-Token, X-Turbo-Pairing-Proof, X-Turbo-Pairing-Context, X-Turbo-Head-Proof, X-Turbo-Get-Proof, X-Turbo-Session-Proof, X-Turbo-Secure-Version, X-Turbo-Commit-Context, X-Turbo-Download-Id, X-Turbo-Download-Chunk-Size, X-Turbo-File-Name, X-Turbo-Sender-Name, X-Turbo-Upload-Id, X-Turbo-Chunk-Index, X-Turbo-Total-Chunks, X-Turbo-Total-Bytes, X-Turbo-Parallel-Streams, X-Chunk-CRC32',
    );
    req.response.headers.set(
      'Access-Control-Expose-Headers',
      'Accept-Ranges, Content-Range, Content-Length, ETag, X-Chunk-CRC32, X-File-CRC32',
    );
  }

  Future<void> _sendUnauthorized(HttpRequest req) async {
    req.response.statusCode = HttpStatus.unauthorized;
    req.response.headers.contentType = ContentType.json;
    req.response.write(
      jsonEncode({
        'ok': false,
        'error': 'Unauthorized: valid TurboDrop session token required',
      }),
    );
    await req.response.close();
  }

  Future<void> _handleRequest(HttpRequest req) async {
    _applyRestrictedCors(req);

    if (req.method == 'OPTIONS') {
      req.response.statusCode = HttpStatus.noContent;
      await req.response.close();
      return;
    }

    final path = req.uri.path;

    // A 60-second, one-use QR bootstrap exchanges for the internal session
    // secret. It is a bearer exchange over the current HTTP transport, not
    // authenticated peer identity; do not treat redemption as trust approval.
    if (path == '/api/turbodrop/pairing/redeem' && req.method == 'POST') {
      try {
        if (req.contentLength > 1024) {
          req.response.statusCode = HttpStatus.requestEntityTooLarge;
        } else {
          final body = await utf8.decoder.bind(req).join();
          if (body.length > 1024) {
            req.response.statusCode = HttpStatus.requestEntityTooLarge;
          } else {
            final decoded = jsonDecode(body);
            final ticket = decoded is Map<String, dynamic>
                ? (decoded['ticket'] ?? '').toString()
                : '';
            if (!_pairingTicketAuthority.consumeBootstrap(ticket)) {
              req.response.statusCode = HttpStatus.gone;
              req.response.write(jsonEncode({'ok': false, 'error': 'ticket_expired_or_used'}));
            } else {
              req.response.statusCode = HttpStatus.ok;
              req.response.headers.contentType = ContentType.json;
              req.response.write(jsonEncode({
                'ok': true,
                'sessionToken': _sessionToken,
              }));
            }
          }
        }
      } catch (_) {
        req.response.statusCode = HttpStatus.badRequest;
        req.response.write(jsonEncode({'ok': false, 'error': 'invalid_ticket_request'}));
      }
      await req.response.close();
      return;
    }

    // 1. Minimal Discovery Info Endpoint (NEVER leaks destinationFolder or file lists!)
    if (path == '/api/turbodrop/info') {
      req.response.headers.contentType = ContentType.json;
      req.response.write(
        jsonEncode({
          'app': 'TurboDrop',
          'version': '3.1.3',
          'deviceName': _deviceName,
          'platform': Platform.operatingSystem,
          'readyToReceive': _readyToReceive,
          'queuedFilesCount': _sharedSendFiles.length,
          'maxParallelStreams': 20,
          'iphoneBridgeReady': true,
        }),
      );
      await req.response.close();
      return;
    }

    if (path == '/api/localsend/v2/info') {
      req.response.headers.contentType = ContentType.json;
      req.response.write(
        jsonEncode({
          'alias': _deviceName,
          'version': '2.0',
          'deviceModel': 'TurboDrop (${Platform.operatingSystem})',
          'deviceType': Platform.isAndroid || Platform.isIOS
              ? 'mobile'
              : 'desktop',
          'fingerprint': 'turbodrop-${_deviceName.hashCode}',
          'download': true,
        }),
      );
      await req.response.close();
      return;
    }

    // Native bootstrap and native upload requests authenticate with transcript
    // proofs. The long-lived QR secret is never sent in an HTTP header.
    final isSecureBootstrap = path == '/api/turbodrop/secure-session' && req.method == 'POST';
    final isPairingProofRoute =
        (path == '/api/turbodrop/auth' && req.method == 'GET') ||
        (path == '/api/turbodrop/session-start' && req.method == 'POST') ||
        (path == '/api/turbodrop/files' && req.method == 'GET') ||
        (path == '/api/turbodrop/download' &&
            (req.method == 'GET' || req.method == 'HEAD'));
    final isSecureUploadRoute = req.headers.value('x-turbo-secure-version') == '1' &&
        ((path == '/api/turbodrop/upload-status' && req.method == 'GET') ||
         (path == '/api/turbodrop/upload-chunk' && req.method == 'POST') ||
         (path == '/api/turbodrop/commit-upload' && req.method == 'POST') ||
         (path == '/api/turbodrop/secure-session-close' && req.method == 'POST'));
    if (isPairingProofRoute) {
      // Download HEAD/GET use method-specific proof headers; recognize them as
      // pairing proofs instead of falling back to the legacy bearer-token path.
      final hasPairingProof =
          req.headers.value('x-turbo-pairing-proof') != null ||
          (path == '/api/turbodrop/download' &&
              (req.headers.value('x-turbo-head-proof') != null ||
                  req.headers.value('x-turbo-get-proof') != null));
      if (hasPairingProof) {
        if (!await _verifyPairingProof(req)) {
          await _sendUnauthorized(req);
          return;
        }
      } else if (!_isAuthorized(req)) {
        // Backward-compatible Safari portal path: browser requests cannot
        // attach custom pairing-proof headers and use the short-lived portal token.
        await _sendUnauthorized(req);
        return;
      }
    } else if (isSecureUploadRoute) {
      final uploadId = path == '/api/turbodrop/upload-status'
          ? (req.uri.queryParameters['uploadId'] ?? '')
          : (req.headers.value('x-turbo-upload-id') ?? '');
      final detail = path == '/api/turbodrop/upload-status'
          ? '${req.uri.queryParameters['totalBytes']}/${req.uri.queryParameters['totalChunks']}/${req.uri.queryParameters['chunkSize']}'
          : path == '/api/turbodrop/upload-chunk'
              ? [
                  req.headers.value('x-turbo-chunk-index') ?? '',
                  req.headers.value('x-turbo-total-chunks') ?? '',
                  req.headers.value('x-turbo-total-bytes') ?? '',
                  req.headers.value('x-turbo-file-name') ?? '',
                  req.headers.value('x-turbo-sender-name') ?? '',
                  req.headers.value('x-turbo-parallel-streams') ?? '',
                  req.headers.value('x-chunk-crc32') ?? '',
                ].join('|')
              : path == '/api/turbodrop/commit-upload'
                  ? (req.headers.value('x-turbo-commit-context') ?? '')
                  : 'close';
      if (!await _verifySecureUploadProof(req, uploadId, detail)) {
        await _sendUnauthorized(req);
        return;
      }
    } else if (!isSecureBootstrap && !_isAuthorized(req)) {
      await _sendUnauthorized(req);
      return;
    }

    // Bound authenticated write bursts per remote peer without throttling
    // ordinary discovery, reads, or the 20-lane download path.
    final isWriteBurstRoute = req.method == 'POST' &&
        (path == '/api/turbodrop/session-start' ||
         path == '/api/turbodrop/secure-session' ||
         path == '/api/turbodrop/secure-session-close' ||
         path == '/api/turbodrop/upload-chunk' ||
         path == '/api/turbodrop/commit-upload');
    if (isWriteBurstRoute) {
      final remoteKey = req.connectionInfo?.remoteAddress.address ?? 'unknown';
      if (!_requestRateLimiter.allow(remoteKey)) {
        req.response.statusCode = HttpStatus.tooManyRequests;
        req.response.headers.set(HttpHeaders.retryAfterHeader, '10');
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode({
          'ok': false,
          'error': 'Too many transfer write requests; retry shortly.',
        }));
        await req.response.close();
        return;
      }
    }

    // Per-upload ephemeral X25519 bootstrap for native transfer peers.
    if (path == '/api/turbodrop/secure-session' && req.method == 'POST') {
      try {
        if (req.contentLength > 4096) {
          req.response.statusCode = HttpStatus.requestEntityTooLarge;
          await req.response.close();
          return;
        }
        final bodyBuffer = BytesBuilder(copy: false);
        var bodyLength = 0;
        await for (final part in req) {
          bodyLength += part.length;
          if (bodyLength > 4096) {
            req.response.statusCode = HttpStatus.requestEntityTooLarge;
            await req.response.close();
            return;
          }
          bodyBuffer.add(part);
        }
        if (bodyLength < 2) {
          req.response.statusCode = HttpStatus.badRequest;
          await req.response.close();
          return;
        }
        final body = utf8.decode(bodyBuffer.takeBytes());
        final decoded = jsonDecode(body) as Map<String, dynamic>;
        final uploadId = (decoded['uploadId'] ?? '').toString();
        final remotePublicKey = base64Url.decode((decoded['publicKey'] ?? '').toString());
        final clientNonce = base64Url.decode((decoded['clientNonce'] ?? '').toString());
        final clientPublicKeyB64 = base64Url.encode(remotePublicKey);
        final clientNonceB64 = base64Url.encode(clientNonce);
        final clientTranscript = 'TurboDrop/v1/handshake/client/$uploadId/$clientPublicKeyB64/$clientNonceB64';
        final expectedClientProof = await _createPairingProof(_sessionToken, clientTranscript);
        if (!_constantTimeEquals(expectedClientProof, (decoded['proof'] ?? '').toString())) {
          req.response.statusCode = HttpStatus.unauthorized;
          await req.response.close();
          return;
        }
        if (clientNonce.length != 32 || uploadId.isEmpty || uploadId.length > 96 ||
            !uploadId.codeUnits.every((unit) =>
                (unit >= 48 && unit <= 57) || (unit >= 65 && unit <= 90) ||
                (unit >= 97 && unit <= 122) || unit == 45 || unit == 95) ||
            remotePublicKey.length != 32) {
          req.response.statusCode = HttpStatus.badRequest;
          await req.response.close();
          return;
        }
        final serverEphemeral = await TurboDropPairingCrypto.createEphemeralKey();
        final salt = List<int>.generate(32, (_) => _secureRng.nextInt(256));
        final sessionKey = await serverEphemeral.derivePeerSessionKey(
          remotePublicKey: remotePublicKey,
          salt: salt,
          sessionContext: uploadId,
        );
        final now = DateTime.now();
        _incomingSecureSessions.removeWhere((_, value) => !now.isBefore(value.expiresAt));
        if (!_incomingSecureSessions.containsKey(uploadId) &&
            _incomingSecureSessions.length >= 32) {
          req.response.statusCode = HttpStatus.tooManyRequests;
          await req.response.close();
          return;
        }
        _incomingSecureSessions[uploadId] = (
          key: sessionKey,
          expiresAt: DateTime.now().add(const Duration(hours: 2)),
          nonceChunks: <String, int>{},
        );
        final serverPublicKeyB64 = base64Url.encode(serverEphemeral.publicKey);
        final saltB64 = base64Url.encode(salt);
        final serverTranscript = 'TurboDrop/v1/handshake/server/$uploadId/$clientPublicKeyB64/$serverPublicKeyB64/$saltB64/$clientNonceB64';
        final serverProof = await _createPairingProof(_sessionToken, serverTranscript);
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode({
          'version': 1,
          'publicKey': serverPublicKeyB64,
          'salt': saltB64,
          'serverProof': serverProof,
        }));
      } catch (_) {
        req.response.statusCode = HttpStatus.badRequest;
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode({'ok': false, 'error': 'Invalid secure-session request'}));
      }
      await req.response.close();
      return;
    }

    if (path == '/api/turbodrop/secure-session-close' && req.method == 'POST') {
      final uploadId = req.headers.value('x-turbo-upload-id') ?? '';
      _incomingSecureSessions.remove(uploadId);
      req.response.headers.contentType = ContentType.json;
      req.response.write(jsonEncode({'ok': true}));
      await req.response.close();
      return;
    }

    if (path == '/api/turbodrop/download-ticket' && req.method == 'POST') {
      try {
        final body = await utf8.decoder.bind(req).join();
        final decoded = jsonDecode(body) as Map<String, dynamic>;
        final fileName = _sanitizeName((decoded['name'] ?? '').toString());
        if (fileName.isEmpty || !_sharedSendFiles.containsKey(fileName)) {
          req.response.statusCode = HttpStatus.notFound;
          req.response.write(jsonEncode({'ok': false, 'error': 'Shared file not found'}));
          await req.response.close();
          return;
        }
        final now = DateTime.now();
        _downloadTickets.removeWhere((_, grant) => !now.isBefore(grant.expiresAt));
        final ticket = _generateSecureToken();
        _downloadTickets[ticket] = (
          fileName: fileName,
          expiresAt: now.add(const Duration(seconds: 60)),
        );
        req.response.statusCode = HttpStatus.created;
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode({
          'ok': true,
          'url': '/api/turbodrop/download?ticket=$ticket',
          'expiresInSeconds': 60,
        }));
      } catch (_) {
        req.response.statusCode = HttpStatus.badRequest;
        req.response.write(jsonEncode({'ok': false, 'error': 'Invalid download ticket request'}));
      }
      await req.response.close();
      return;
    }

    if (path == '/api/turbodrop/auth' && req.method == 'GET') {
      req.response.headers.contentType = ContentType.json;
      req.response.write(jsonEncode({
        'authenticated': true,
        'deviceName': _deviceName,
        'protocol': 'TurboDrop',
      }));
      await req.response.close();
      return;
    }

    // 2. Apple-Grade Bidirectional Android ↔ iPhone Safari Bridge (/ios, /, /web-drop)
    if (path == '/' || path == '/ios' || path == '/web-drop') {
      req.response.headers.contentType = ContentType.html;
      req.response.headers.set('Referrer-Policy', 'no-referrer');
      req.response.headers.set(HttpHeaders.cacheControlHeader, 'no-store');
      req.response.write(
        _buildIphoneAndWebDropPortalHtml(_deviceName),
      );
      await req.response.close();
      return;
    }

    // 3. Batch Transfer Manifest Handshake -> opens SHAREit-style Live Transfer Screen!
    if (path == '/api/turbodrop/session-start' && req.method == 'POST') {
      try {
        final body = await utf8.decoder.bind(req).join();
        final decoded = jsonDecode(body) as Map<String, dynamic>;
        final proofContext = req.headers.value('x-turbo-pairing-context') ?? '';
        final sessionId =
            (decoded['sessionId'] ??
                    'sess_${DateTime.now().millisecondsSinceEpoch}')
                .toString();
        if (req.headers.value('x-turbo-pairing-proof') != null &&
            sessionId != proofContext) {
          req.response.statusCode = HttpStatus.badRequest;
          await req.response.close();
          return;
        }
        final senderName = (decoded['senderName'] ?? 'Nearby Device')
            .toString();
        final rawList = (decoded['files'] as List<dynamic>?) ?? const [];
        final files = rawList
            .whereType<Map<dynamic, dynamic>>()
            .map(
              (f) => SessionManifestFile(
                fileName: _sanitizeName((f['name'] ?? '').toString()),
                sizeBytes: (f['sizeBytes'] as num?)?.toInt() ?? 0,
                category: (f['category'] ?? 'File').toString(),
              ),
            )
            .where((f) => f.fileName.isNotEmpty)
            .toList();
        _sessionController.add(
          IncomingTransferSession(
            sessionId: sessionId,
            peerName: senderName,
            files: files,
          ),
        );
        req.response.statusCode = HttpStatus.ok;
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode({'ok': true, 'count': files.length}));
      } catch (e) {
        req.response.statusCode = HttpStatus.badRequest;
        req.response.write(jsonEncode({'ok': false, 'error': e.toString()}));
      }
      await req.response.close();
      return;
    }

    // 4. Strictly serve ONLY explicitly shared files (NEVER expose destinationFolder!)
    if (path == '/api/turbodrop/files' && req.method == 'GET') {
      final list = <Map<String, dynamic>>[];
      for (final entry in _sharedSendFiles.entries) {
        final f = File(entry.value);
        if (await f.exists()) {
          final stat = await f.stat();
          list.add({
            'name': entry.key,
            'sizeBytes': stat.size,
            'etag': '"td-${stat.size}-${stat.modified.millisecondsSinceEpoch}"',
            'crc32': await _cachedFileCrc32(f, stat),
          });
        }
      }
      req.response.headers.contentType = ContentType.json;
      req.response.write(jsonEncode({'files': list}));
      await req.response.close();
      return;
    }

    // 5. True Streaming Download (Range + Full Stream, ZERO full-file RAM buffering!)
    if (path == '/api/turbodrop/download' &&
        (req.method == 'GET' || req.method == 'HEAD')) {
      final ticket = (req.uri.queryParameters['ticket'] ?? '').trim();
      final grant = ticket.isEmpty
          ? null
          : (req.method == 'HEAD'
                ? _downloadTickets[ticket]
                : _downloadTickets.remove(ticket));
      if (ticket.isNotEmpty &&
          (grant == null || !DateTime.now().isBefore(grant.expiresAt))) {
        await _sendUnauthorized(req);
        return;
      }
      final rawName = grant?.fileName ?? (req.uri.queryParameters['name'] ?? '');
      final safeName = _sanitizeName(rawName);
      final queuedPath = _sharedSendFiles[safeName];
      if (safeName.isEmpty || queuedPath == null) {
        req.response.statusCode = HttpStatus.notFound;
        req.response.write('File not shared');
        await req.response.close();
        return;
      }
      final file = File(queuedPath);
      if (!await file.exists()) {
        req.response.statusCode = HttpStatus.notFound;
        req.response.write('File not found');
        await req.response.close();
        return;
      }

      final stat = await file.stat();
      final totalLen = stat.size;
      final etag = '"td-$totalLen-${stat.modified.millisecondsSinceEpoch}"';

      req.response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
      req.response.headers.set(HttpHeaders.etagHeader, etag);
      req.response.headers.set(
        'Content-Disposition',
        'attachment; filename="$safeName"',
      );

      final secureDownload = req.headers.value('x-turbo-secure-version') == '1';
      final secureDownloadId = req.headers.value('x-turbo-download-id') ?? '';
      final secureDownloadSession = secureDownload
          ? _incomingSecureSessions[secureDownloadId]
          : null;
      if (secureDownload &&
          (secureDownloadSession == null ||
           !DateTime.now().isBefore(secureDownloadSession.expiresAt))) {
        _incomingSecureSessions.remove(secureDownloadId);
        req.response.statusCode = HttpStatus.preconditionFailed;
        await req.response.close();
        return;
      }
      if (req.method == 'HEAD') {
        if (secureDownload) req.response.headers.set('X-Turbo-Secure-Version', '1');
        req.response.headers.contentLength = totalLen;
        req.response.statusCode = HttpStatus.ok;
        await req.response.close();
        return;
      }

      final rangeHeader = req.headers.value(HttpHeaders.rangeHeader);
      final ifRange = req.headers.value('if-range');
      final allowRange =
          rangeHeader != null &&
          rangeHeader.startsWith('bytes=') &&
          (ifRange == null || ifRange == etag);

      if (allowRange) {
        final spec = rangeHeader.substring(6).split('-');
        final start = int.tryParse(spec[0]) ?? 0;
        final end = (spec.length > 1 && spec[1].isNotEmpty)
            ? min(int.tryParse(spec[1]) ?? (totalLen - 1), totalLen - 1)
            : min(start + _maxChunkBytes - 1, totalLen - 1);

        if (start < 0 ||
            start >= totalLen ||
            end < start ||
            (end - start + 1) > _maxChunkBytes) {
          req.response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
          req.response.headers.set('Content-Range', 'bytes */$totalLen');
          await req.response.close();
          return;
        }

        final len = end - start + 1;
        final downloadChunkSize = int.tryParse(
          req.headers.value('x-turbo-download-chunk-size') ?? '',
        ) ?? 0;
        if (secureDownload &&
            (downloadChunkSize < 1 || downloadChunkSize > _maxChunkBytes ||
             start % downloadChunkSize != 0 || len > downloadChunkSize)) {
          req.response.statusCode = HttpStatus.badRequest;
          await req.response.close();
          return;
        }
        final raf = await file.open();
        try {
          await raf.setPosition(start);
          final chunkBytes = await raf.read(len);
          req.response.statusCode = HttpStatus.partialContent;
          req.response.headers.set(
            'Content-Range',
            'bytes $start-$end/$totalLen',
          );
          req.response.headers.set('X-Chunk-CRC32', Crc32.hex(chunkBytes));
          if (secureDownload) {
            final encrypted = await TurboDropPairingCrypto.encryptChunk(
              sessionKey: secureDownloadSession!.key,
              plaintext: chunkBytes,
              transferId: secureDownloadId,
              chunkIndex: start ~/ downloadChunkSize,
            );
            final wireBytes = Uint8List.fromList([
              ...encrypted.nonce,
              ...encrypted.mac,
              ...encrypted.cipherText,
            ]);
            req.response.headers.set('X-Turbo-Secure-Version', '1');
            req.response.headers.contentLength = wireBytes.length;
            req.response.add(wireBytes);
          } else {
            req.response.headers.contentLength = chunkBytes.length;
            req.response.add(chunkBytes);
          }
          await req.response.close();
          return;
        } finally {
          await raf.close();
        }
      }

      if (secureDownload) {
        req.response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
        await req.response.close();
        return;
      }

      // Full download (e.g. iPhone Safari 1-tap download) — pure disk-to-socket stream!
      req.response.statusCode = HttpStatus.ok;
      req.response.headers.contentLength = totalLen;
      await req.response.addStream(file.openRead());
      await req.response.close();
      return;
    }

    // Resume handshake: return only chunk digests that are fully present on disk.
    if (path == '/api/turbodrop/upload-status' && req.method == 'GET') {
      final uploadId = req.uri.queryParameters['uploadId'] ?? '';
      final totalBytes = int.tryParse(req.uri.queryParameters['totalBytes'] ?? '') ?? -1;
      final totalChunks = int.tryParse(req.uri.queryParameters['totalChunks'] ?? '') ?? 0;
      final chunkSize = int.tryParse(req.uri.queryParameters['chunkSize'] ?? '') ?? 0;
      final validId = uploadId.isNotEmpty &&
          uploadId.length <= 96 &&
          uploadId.codeUnits.every((unit) =>
              (unit >= 48 && unit <= 57) ||
              (unit >= 65 && unit <= 90) ||
              (unit >= 97 && unit <= 122) ||
              unit == 45 ||
              unit == 95);
      if (!validId || totalBytes < 0 || totalBytes > _maxUploadBytes ||
          totalChunks < 1 || totalChunks > _maxUploadChunks ||
          chunkSize < 1 || chunkSize > _maxChunkBytes ||
          totalChunks != max(1, (totalBytes / chunkSize).ceil())) {
        req.response.statusCode = HttpStatus.badRequest;
        req.response.write(jsonEncode({'ok': false, 'error': 'Invalid resume metadata'}));
        await req.response.close();
        return;
      }
      final receipt = await _readValidUploadReceipt(uploadId);
      if (receipt != null) {
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode({
          'ok': true,
          'completed': true,
          'fileName': receipt['originalName'],
          'savedName': receipt['savedName'],
          'sizeBytes': receipt['sizeBytes'],
          'crc32': receipt['crc32'],
        }));
        await req.response.close();
        return;
      }
      final stageDir = Directory(
        '${_storageDir().path}${Platform.pathSeparator}.td_stage_$uploadId',
      );
      final checksums = <String, String>{};
      if (await stageDir.exists()) {
        for (var i = 0; i < totalChunks; i++) {
          final chunkFile = File(
            '${stageDir.path}${Platform.pathSeparator}chunk_${i.toString().padLeft(6, '0')}.part',
          );
          if (!await chunkFile.exists()) continue;
          final expectedLength = totalBytes == 0
              ? 0
              : min(chunkSize, totalBytes - i * chunkSize);
          if (await chunkFile.length() != expectedLength) continue;
          checksums['$i'] = await _streamFileCrc32(chunkFile);
        }
      }
      req.response.headers.contentType = ContentType.json;
      req.response.write(jsonEncode({'ok': true, 'chunks': checksums}));
      await req.response.close();
      return;
    }

    // 6. Authenticated chunk receiver with a strict 4 MiB per-chunk cap.
    if (path == '/api/turbodrop/upload-chunk' && req.method == 'POST') {
      final uploadId = _sanitizeName(
        req.headers.value('x-turbo-upload-id') ??
            req.uri.queryParameters['uploadId'] ??
            '',
      );
      final totalChunksHeader = int.tryParse(
        req.headers.value('x-turbo-total-chunks') ?? '',
      ) ?? 0;
      if (uploadId.isEmpty || uploadId.length > 96 ||
          !RegExp(r'^[a-zA-Z0-9_-]+$').hasMatch(uploadId) ||
          totalChunksHeader < 1 || totalChunksHeader > _maxUploadChunks) {
        req.response.statusCode = HttpStatus.badRequest;
        req.response.write(jsonEncode({'ok': false, 'error': 'Invalid upload metadata'}));
        await req.response.close();
        return;
      }
      final chunkIdx =
          int.tryParse(
            req.headers.value('x-turbo-chunk-index') ??
                req.uri.queryParameters['chunk'] ??
                '0',
          ) ??
          0;
      final totalBytes =
          int.tryParse(req.headers.value('x-turbo-total-bytes') ?? '0') ?? 0;
      if (totalBytes < 0 || totalBytes > _maxUploadBytes ||
          chunkIdx < 0 || chunkIdx >= totalChunksHeader) {
        req.response.statusCode = HttpStatus.requestEntityTooLarge;
        req.response.write(jsonEncode({'ok': false, 'error': 'Upload size or chunk index is outside the allowed limit'}));
        await req.response.close();
        return;
      }
      final now = DateTime.now();
      final expiredUploads = _incomingUploadTouchedAt.entries
          .where((entry) => now.difference(entry.value) > _stagingRetention)
          .map((entry) => entry.key)
          .toList();
      for (final expiredId in expiredUploads) {
        _activeIncomingUploads.remove(expiredId);
        _incomingUploadTouchedAt.remove(expiredId);
        _incomingBytesByUpload.remove(expiredId);
        _incomingWatchByUpload.remove(expiredId);
        _incomingChunkLengths.remove(expiredId);
        final expiredDir = Directory(
          '${_storageDir().path}${Platform.pathSeparator}.td_stage_$expiredId',
        );
        if (await expiredDir.exists()) {
          try { await expiredDir.delete(recursive: true); } catch (_) {}
        }
      }
      if (req.contentLength > _maxChunkBytes + 28) {
        req.response.statusCode = HttpStatus.requestEntityTooLarge;
        await req.response.close();
        return;
      }
      if (!_activeIncomingUploads.contains(uploadId) &&
          _activeIncomingUploads.length >= _maxConcurrentUploads) {
        req.response.statusCode = HttpStatus.tooManyRequests;
        req.response.write(jsonEncode({'ok': false, 'error': 'Too many active uploads'}));
        await req.response.close();
        return;
      }
      _activeIncomingUploads.add(uploadId);
      _incomingUploadTouchedAt[uploadId] = now;
      final fileNameHeader = req.headers.value('x-turbo-file-name');
      final fileName = _sanitizeName(
        fileNameHeader != null
            ? Uri.decodeComponent(fileNameHeader)
            : 'Incoming_File',
      );
      if (fileName.isEmpty || fileName.length > 240) {
        req.response.statusCode = HttpStatus.badRequest;
        req.response.write(jsonEncode({'ok': false, 'error': 'Invalid filename'}));
        await req.response.close();
        return;
      }
      final senderHeader = req.headers.value('x-turbo-sender-name');
      final senderName = senderHeader != null
          ? Uri.decodeComponent(senderHeader)
          : 'Nearby Device';
      final expectedCrc =
          (req.headers.value('x-chunk-crc32') ??
                  req.uri.queryParameters['crc32'] ??
                  '')
              .toUpperCase();

      final chunks = BytesBuilder(copy: false);
      var byteCount = 0;
      var exceeded = false;
      await for (final data in req) {
        byteCount += data.length;
        if (byteCount > _maxChunkBytes + 28) {
          exceeded = true;
          break;
        }
        chunks.add(data);
      }

      if (exceeded) {
        req.response.statusCode = HttpStatus.requestEntityTooLarge;
        req.response.headers.contentType = ContentType.json;
        req.response.write(
          jsonEncode({'ok': false, 'error': 'Chunk exceeds 4 MB safety limit'}),
        );
        await req.response.close();
        return;
      }

      final wireBytes = chunks.takeBytes();
      List<int> bytes = wireBytes;
      if (req.headers.value('x-turbo-secure-version') == '1') {
        final secureSession = _incomingSecureSessions[uploadId];
        if (secureSession == null || !DateTime.now().isBefore(secureSession.expiresAt)) {
          _incomingSecureSessions.remove(uploadId);
          req.response.statusCode = HttpStatus.preconditionFailed;
          req.response.headers.contentType = ContentType.json;
          req.response.write(jsonEncode({'ok': false, 'error': 'Secure session expired; renegotiate before retry.'}));
          await req.response.close();
          return;
        }
        if (wireBytes.length < 28) {
          req.response.statusCode = HttpStatus.badRequest;
          await req.response.close();
          return;
        }
        final nonceKey = wireBytes.take(12).map((value) => value.toRadixString(16).padLeft(2, '0')).join();
        final nonceOwner = secureSession.nonceChunks[nonceKey];
        if (nonceOwner != null && nonceOwner != chunkIdx) {
          req.response.statusCode = HttpStatus.conflict;
          req.response.headers.contentType = ContentType.json;
          req.response.write(jsonEncode({'ok': false, 'error': 'AEAD nonce reuse across chunk indices rejected.'}));
          await req.response.close();
          return;
        }
        try {
          bytes = await TurboDropPairingCrypto.decryptChunk(
            sessionKey: secureSession.key,
            encrypted: EncryptedTransferChunk(
              nonce: wireBytes.sublist(0, 12),
              mac: wireBytes.sublist(12, 28),
              cipherText: wireBytes.sublist(28),
            ),
            transferId: uploadId,
            chunkIndex: chunkIdx,
          );
          secureSession.nonceChunks[nonceKey] = chunkIdx;
        } catch (_) {
          req.response.statusCode = HttpStatus.badRequest;
          req.response.headers.contentType = ContentType.json;
          req.response.write(jsonEncode({'ok': false, 'error': 'Encrypted chunk authentication failed.'}));
          await req.response.close();
          return;
        }
      }
      if (bytes.length > _maxChunkBytes) {
        req.response.statusCode = HttpStatus.requestEntityTooLarge;
        await req.response.close();
        return;
      }
      final actualCrc = Crc32.hex(bytes);
      if (expectedCrc.isNotEmpty && expectedCrc != actualCrc) {
        req.response.statusCode = HttpStatus.conflict;
        req.response.headers.contentType = ContentType.json;
        req.response.write(
          jsonEncode({
            'ok': false,
            'error': 'CRC32 mismatch on chunk $chunkIdx',
          }),
        );
        await req.response.close();
        return;
      }

      final dir = _storageDir();
      if (!await dir.exists()) {
        await dir.create(recursive: true);
      }
      final stageDir = Directory(
        '${dir.path}${Platform.pathSeparator}.td_stage_$uploadId',
      );
      if (!await stageDir.exists() ||
          !_activeIncomingUploads.contains(uploadId)) {
        await stageDir.create(recursive: true);
      }
      final chunkFile = File(
        '${stageDir.path}${Platform.pathSeparator}chunk_${chunkIdx.toString().padLeft(6, '0')}.part',
      );
      // Serialize per-upload accounting and disk writes. Parallel HTTP lanes
      // must not race while replacing chunk lengths or updating aggregate bytes.
      final chunkProgress = await _withIncomingUploadLock(uploadId, () async {
        final previousLength = await chunkFile.exists()
            ? await chunkFile.length()
            : 0;
        final chunkLengths =
            _incomingChunkLengths.putIfAbsent(uploadId, () => {});
        final knownPreviousLength = chunkLengths[chunkIdx] ?? previousLength;
        final receivedNow = (_incomingBytesByUpload[uploadId] ?? 0) -
            knownPreviousLength + bytes.length;
        if (receivedNow > _maxUploadBytes ||
            (totalBytes > 0 && receivedNow > totalBytes)) {
          return null;
        }
        await chunkFile.writeAsBytes(bytes, flush: true);
        chunkLengths[chunkIdx] = bytes.length;
        _incomingUploadTouchedAt[uploadId] = DateTime.now();
        _incomingBytesByUpload[uploadId] = receivedNow;
        final watch = _incomingWatchByUpload.putIfAbsent(
          uploadId,
          () => Stopwatch()..start(),
        );
        final sec = max(watch.elapsedMilliseconds / 1000.0, 0.05);
        final speed = (receivedNow / (1024 * 1024)) / sec;
        return (receivedNow: receivedNow, speed: speed);
      });
      if (chunkProgress == null) {
        req.response.statusCode = HttpStatus.requestEntityTooLarge;
        req.response.write(jsonEncode({'ok': false, 'error': 'Upload exceeds declared size limit'}));
        await req.response.close();
        return;
      }
      final receivedNow = chunkProgress.receivedNow;
      final speed = chunkProgress.speed;

      _incomingProgressController.add(
        RealTransferProgress(
          transferId: uploadId,
          fileName: _sanitizeName(fileName),
          peerName: senderName,
          transferredBytes: totalBytes > 0
              ? min(receivedNow, totalBytes)
              : receivedNow,
          totalBytes: totalBytes > 0 ? totalBytes : receivedNow,
          speedMBps: speed,
          activeStreams: min(totalChunksHeader, min(int.tryParse(req.headers.value('x-turbo-parallel-streams') ?? '') ?? 20, 20)),
          isOutgoing: false,
          isEncrypted: req.headers.value('x-turbo-secure-version') == '1',
          completed: false,
        ),
      );

      req.response.statusCode = HttpStatus.ok;
      req.response.headers.contentType = ContentType.json;
      req.response.write(
        jsonEncode({'ok': true, 'chunk': chunkIdx, 'crc32': actualCrc}),
      );
      await req.response.close();
      return;
    }

    // 7. Streaming Atomic Commit (assembles chunks via stream -> zero OOM!)
    if (path == '/api/turbodrop/commit-upload' && req.method == 'POST') {
      final body = await utf8.decoder.bind(req).join();
      final decoded = jsonDecode(body) as Map<String, dynamic>;
      final uploadId = _sanitizeName((decoded['uploadId'] ?? '').toString());
      final rawFileName = (decoded['fileName'] ?? '').toString();
      final fileName = _sanitizeName(rawFileName);
      if (req.headers.value('x-turbo-secure-version') == '1' &&
          req.headers.value('x-turbo-upload-id') != uploadId) {
        req.response.statusCode = HttpStatus.badRequest;
        await req.response.close();
        return;
      }
      if (uploadId.isEmpty || uploadId.length > 96 ||
          !RegExp(r'^[a-zA-Z0-9_-]+$').hasMatch(uploadId) ||
          fileName.isEmpty || fileName.length > 240) {
        req.response.statusCode = HttpStatus.badRequest;
        req.response.write(jsonEncode({'ok': false, 'error': 'Invalid upload ID or filename'}));
        await req.response.close();
        return;
      }
      final senderName = (decoded['senderName'] ?? 'Nearby Device').toString();
      final vaultToVault = decoded['vaultToVault'] == true;
      final totalChunks = (decoded['totalChunks'] as num?)?.toInt() ?? 0;
      final expectedTotalBytes = (decoded['totalBytes'] as num?)?.toInt();
      final commitContext = [
        rawFileName,
        senderName,
        '$totalChunks',
        '${expectedTotalBytes ?? ''}',
        (decoded['expectedCrc32'] ?? '').toString().toUpperCase(),
        '${(decoded['parallelStreams'] as num?)?.toInt() ?? 0}',
        vaultToVault ? '1' : '0',
      ].join('|');
      if (req.headers.value('x-turbo-secure-version') == '1' &&
          req.headers.value('x-turbo-commit-context') != commitContext) {
        req.response.statusCode = HttpStatus.badRequest;
        await req.response.close();
        return;
      }
      if (totalChunks < 1 || totalChunks > _maxUploadChunks ||
          (expectedTotalBytes != null &&
              (expectedTotalBytes < 0 || expectedTotalBytes > _maxUploadBytes))) {
        req.response.statusCode = HttpStatus.badRequest;
        req.response.write(jsonEncode({'ok': false, 'error': 'Invalid commit size metadata'}));
        await req.response.close();
        return;
      }

      final dir = _storageDir();
      final receipt = await _readValidUploadReceipt(uploadId);
      final requestedCrc = (decoded['expectedCrc32'] ?? '').toString().toUpperCase();
      if (receipt != null &&
          receipt['originalName'] == fileName &&
          (expectedTotalBytes == null || receipt['sizeBytes'] == expectedTotalBytes) &&
          (requestedCrc.isEmpty || receipt['crc32'] == requestedCrc)) {
        final receiptSavedName = receipt['savedName'].toString();
        final receiptSavedPath =
            '${dir.path}${Platform.pathSeparator}$receiptSavedName';
        req.response.statusCode = HttpStatus.ok;
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode({
          'ok': true,
          'savedPath': receiptSavedPath,
          'fileName': receiptSavedName,
          'sizeBytes': receipt['sizeBytes'],
          'crc32': receipt['crc32'],
          'alreadyCommitted': true,
        }));
        await req.response.close();
        return;
      }
      final stageDir = Directory(
        '${dir.path}${Platform.pathSeparator}.td_stage_$uploadId',
      );
      if (!await stageDir.exists()) {
        req.response.statusCode = HttpStatus.badRequest;
        req.response.write(
          jsonEncode({'ok': false, 'error': 'Missing staged chunks'}),
        );
        await req.response.close();
        return;
      }

      final partFile = File(
        '${dir.path}${Platform.pathSeparator}.$uploadId.tdpart',
      );
      final sink = partFile.openWrite(mode: FileMode.write);
      var totalLen = 0;
      var crcState = 0;
      try {
        for (var i = 0; i < totalChunks; i++) {
          final cf = File(
            '${stageDir.path}${Platform.pathSeparator}chunk_${i.toString().padLeft(6, '0')}.part',
          );
          if (!await cf.exists()) {
            await sink.close();
            await partFile.delete();
            req.response.statusCode = HttpStatus.conflict;
            req.response.write(
              jsonEncode({'ok': false, 'error': 'Missing chunk $i'}),
            );
            await req.response.close();
            return;
          }
          await for (final buf in cf.openRead()) {
            crcState = Crc32.compute(buf, crcState);
            totalLen += buf.length;
            sink.add(buf);
          }
        }
        await sink.flush();
      } finally {
        await sink.close();
      }

      if (totalLen > _maxUploadBytes ||
          (expectedTotalBytes != null && totalLen != expectedTotalBytes)) {
        await partFile.delete();
        req.response.statusCode = HttpStatus.requestEntityTooLarge;
        req.response.write(jsonEncode({'ok': false, 'error': 'Upload exceeds 10 GiB limit'}));
        await req.response.close();
        return;
      }

      final fullCrc = crcState
          .toRadixString(16)
          .padLeft(8, '0')
          .toUpperCase();
      final expectedCrc = (decoded['expectedCrc32'] ?? '').toString().toUpperCase();
      if (expectedCrc.isNotEmpty && expectedCrc != fullCrc) {
        await partFile.delete();
        req.response.statusCode = HttpStatus.conflict;
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode({
          'ok': false,
          'error': 'Full-file CRC32 mismatch; staged chunks are retained for retry',
          'expectedCrc32': expectedCrc,
          'actualCrc32': fullCrc,
        }));
        await req.response.close();
        return;
      }

      final archiveValid = await ArchiveIntegrityValidator.verifyFileIntegrity(
        partFile,
        expectedSize: totalLen,
      );
      if (!archiveValid) {
        await partFile.delete();
        req.response.statusCode = HttpStatus.unprocessableEntity;
        req.response.write(
          jsonEncode({
            'ok': false,
            'error': 'Archive ZIP/APK structural integrity check failed',
          }),
        );
        await req.response.close();
        return;
      }

      final finalFile = await _availableDestinationFile(dir, fileName);
      // Commit the payload before publishing its durable success receipt. If
      // receipt persistence fails, roll the payload back and retain staged
      // chunks so the sender can safely retry without a false-success record.
      await partFile.rename(finalFile.path);
      try {
        await _writeUploadReceipt(
          uploadId: uploadId,
          originalName: fileName,
          savedName: finalFile.uri.pathSegments.last,
          sizeBytes: totalLen,
          crc32: fullCrc,
        );
      } catch (_) {
        try {
          if (await finalFile.exists()) await finalFile.delete();
        } catch (_) {}
        rethrow;
      }
      try {
        await stageDir.delete(recursive: true);
      } catch (_) {}

      _receivedCount++;

      final watch = _incomingWatchByUpload.remove(uploadId);
      _incomingBytesByUpload.remove(uploadId);
      _incomingChunkLengths.remove(uploadId);
      _incomingUploadLocks.remove(uploadId);
      _activeIncomingUploads.remove(uploadId);
      _incomingUploadTouchedAt.remove(uploadId);
      final wasEncrypted = _incomingSecureSessions.containsKey(uploadId);
      _incomingSecureSessions.remove(uploadId);
      final sec = max((watch?.elapsedMilliseconds ?? 100) / 1000.0, 0.05);
      final avgSpeed = (totalLen / (1024 * 1024)) / sec;

      _incomingProgressController.add(
        RealTransferProgress(
          transferId: uploadId,
          fileName: fileName,
          peerName: senderName,
          transferredBytes: totalLen,
          totalBytes: totalLen,
          speedMBps: avgSpeed,
          activeStreams: 0,
          isOutgoing: false,
          completed: true,
          isEncrypted: wasEncrypted,
        ),
      );

      _fileController.add(
        IncomingWebFile(
          fileName: finalFile.uri.pathSegments.last,
          sizeBytes: totalLen,
          savedPath: finalFile.path,
          checksumHex: fullCrc,
          senderName: senderName,
          vaultToVault: vaultToVault,
        ),
      );

      req.response.statusCode = HttpStatus.ok;
      req.response.headers.contentType = ContentType.json;
      req.response.write(
        jsonEncode({
          'ok': true,
          'savedPath': finalFile.path,
          'fileName': finalFile.uri.pathSegments.last,
          'sizeBytes': totalLen,
          'crc32': fullCrc,
        }),
      );
      await req.response.close();
      return;
    }

    req.response.statusCode = HttpStatus.notFound;
    await req.response.close();
  }

  /// Apple-style Mobile-First Bidirectional iPhone Safari & Web Bridge Portal:
  /// - Works directly inside iPhone Safari (ZERO App Store install, 0 MB 4G data!)
  /// - Authenticated by per-session cryptographic token (`TOKEN`)
  /// - Supports sending multiple iPhone Photos, 4K Videos, Audio & Files -> Android
  ///   (triggers Android's SHAREit-style Live Transfer Screen via `/session-start`!)
  /// - Supports downloading Android's shared files directly to iPhone Photos/Files!
  String _buildIphoneAndWebDropPortalHtml(String deviceName) {
    final safeName = htmlEscape.convert(deviceName);
    return '''<!DOCTYPE html>
<html lang="ar" dir="rtl">
<head>
<meta charset="utf-8"/>
<meta name="viewport" content="width=device-width,initial-scale=1,maximum-scale=1,user-scalable=no"/>
<title>TurboDrop 🍎 iPhone ↔ Android</title>
<style>
  *{box-sizing:border-box;-webkit-tap-highlight-color:transparent}
  body{font-family:-apple-system,BlinkMacSystemFont,'Segoe UI',system-ui,sans-serif;background:#070B16;color:#F8FAFC;margin:0;padding:18px 14px 40px}
  .wrap{max-width:560px;margin:0 auto}
  .hero{background:linear-gradient(135deg,#0EA5E9 0%,#6366F1 55%,#A855F7 100%);border-radius:24px;padding:20px;margin-bottom:16px;box-shadow:0 12px 32px rgba(14,165,233,.28)}
  .hero h1{margin:0 0 6px;font-size:21px;font-weight:900}
  .hero p{margin:0;font-size:13px;opacity:.92;line-height:1.5}
  .badge{display:inline-block;background:rgba(255,255,255,.2);padding:4px 10px;border-radius:999px;font-size:11px;font-weight:800;margin-top:10px}
  .card{background:#11182C;border:1px solid #223055;border-radius:22px;padding:18px;margin-bottom:14px}
  .card h2{margin:0 0 8px;font-size:16px;font-weight:800;color:#38BDF8}
  .hint{margin:0 0 12px;font-size:12px;color:#94A3B8;line-height:1.5}
  .pick-btn{display:flex;align-items:center;justify-content:center;gap:8px;width:100%;padding:16px;border-radius:16px;border:none;background:linear-gradient(135deg,#00F0FF,#3B82F6);color:#040814;font-size:15px;font-weight:900;cursor:pointer}
  .sub-btn{width:100%;margin-top:10px;padding:12px;border-radius:14px;border:1px solid #38BDF8;background:rgba(56,189,248,.12);color:#38BDF8;font-size:13px;font-weight:800;cursor:pointer}
  input[type=file]{display:none}
  .bar-bg{height:10px;background:#070B16;border-radius:99px;overflow:hidden;margin:12px 0 6px}
  .bar{height:100%;width:0;background:linear-gradient(90deg,#00F0FF,#22C55E);transition:width .15s}
  .status{font-size:12.5px;font-weight:700;color:#38BDF8;min-height:18px}
  .file-row{display:flex;align-items:center;justify-content:space-between;gap:10px;padding:12px;background:#0B1222;border:1px solid #1E293B;border-radius:14px;margin-top:8px}
  .fname{font-size:13px;font-weight:800;word-break:break-all}
  .fmeta{font-size:11px;color:#94A3B8;margin-top:2px}
  .dl-btn{background:#22C55E;color:#04110A;border:none;border-radius:12px;padding:9px 14px;font-weight:900;font-size:12px;text-decoration:none;white-space:nowrap}
</style>
</head>
<body>
<div class="wrap">
  <div class="hero">
    <h1>⚡ TurboDrop • بوابة الآيفون 🍎</h1>
    <p>متصل محلياً بجهاز: <b>$safeName</b><br>نقل فائق السرعة بين iPhone و Android بدون إنترنت وبدون استهلاك باقة.</p>
    <span class="badge">🔒 جلسة مؤمّنة برمز مصادقة خاص • 0 MB Data</span>
  </div>

  <div class="card">
    <h2>📤 إرسال من الآيفون إلى الأندرويد</h2>
    <p class="hint">اختر صوراً، فيديوهات 4K، أو ملفات من مكتبة الصور أو تطبيق «الملفات» — ستظهر فوراً على شاشة النقل في الأندرويد!</p>
    <input type="file" id="iphonePicker" multiple accept="*/*" onchange="sendFromIphone(this.files)"/>
    <button class="pick-btn" onclick="document.getElementById('iphonePicker').click()">📷 اختر صور أو فيديوهات أو ملفات للإرسال</button>
    <div class="bar-bg"><div id="upBar" class="bar"></div></div>
    <div id="upStatus" class="status">جاهز لاستقبال ملفاتك من الآيفون...</div>
    <div id="upQueue"></div>
  </div>

  <div class="card">
    <h2>📥 استقبال ملفات من الأندرويد</h2>
    <p class="hint">أي ملفات حدّدها جهاز الأندرويد تظهر هنا تلقائياً — اضغط «حفظ» لتنزيلها مباشرة على الآيفون.</p>
    <div id="fileList">جاري تحميل القائمة...</div>
    <button class="sub-btn" onclick="loadFiles()">🔄 تحديث قائمة ملفات الأندرويد</button>
  </div>
</div>

<script>
const TOKEN = '';
try{history.replaceState(null,'',location.pathname);}catch(_){}
const CHUNK_SIZE = 1024 * 1024;
const MAX_STREAMS = 20;
const CRC_TABLE = (()=>{const t=new Uint32Array(256);for(let i=0;i<256;i++){let c=i;for(let k=0;k<8;k++)c=(c&1)?(0xEDB88320^(c>>>1)):(c>>>1);t[i]=c>>>0;}return t;})();
function crc32Hex(u8){let c=0xFFFFFFFF;for(let i=0;i<u8.length;i++)c=CRC_TABLE[(c^u8[i])&0xFF]^(c>>>8);return((c^0xFFFFFFFF)>>>0).toString(16).padStart(8,'0').toUpperCase();}
async function fileCrc32(file){
  let c=0xFFFFFFFF;
  for(let offset=0;offset<file.size;offset+=CHUNK_SIZE){
    const bytes=new Uint8Array(await file.slice(offset,Math.min(file.size,offset+CHUNK_SIZE)).arrayBuffer());
    for(let i=0;i<bytes.length;i++)c=CRC_TABLE[(c^bytes[i])&0xFF]^(c>>>8);
  }
  return ((c^0xFFFFFFFF)>>>0).toString(16).padStart(8,'0').toUpperCase();
}
function safeFileName(v){return String(v).replace(/[^a-zA-Z0-9._\u0600-\u06FF -]/g,'_').replace(/^[.]+/,'').trim();}
function fmt(b){if(b<1024)return b+' B';if(b<1048576)return (b/1024).toFixed(1)+' KB';return (b/1048576).toFixed(2)+' MB';}
function escapeHtml(v){return String(v).replace(/[&<>"']/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));}
function updateUploadProgress(fi,files,totalBatchBytes,sentBatchBytes){
  const pct=totalBatchBytes>0?Math.min(100,Math.round((sentBatchBytes/totalBatchBytes)*100)):100;
  document.getElementById('upBar').style.width=pct+'%';
  document.getElementById('upStatus').textContent='⚡ '+MAX_STREAMS+' مسار نقل متوازي: '+(fi+1)+'/'+files.length+' • '+pct+'%';
}
async function sendFromIphone(fileList){
  const files=Array.from(fileList||[]);
  if(!files.length)return;
  let sessionId='';
  try{sessionId=sessionStorage.getItem('td_ios_session')||'';}catch(_){}
  if(!sessionId){sessionId='ios_'+Date.now();try{sessionStorage.setItem('td_ios_session',sessionId);}catch(_){}}
  const totalBatchBytes=files.reduce((sum,f)=>sum+f.size,0);
  let sentBatchBytes=0;
  let anyFileFailed=false;

  try{
    await fetch('/api/turbodrop/session-start',{
      method:'POST',
      headers:{'Content-Type':'application/json',},
      body:JSON.stringify({sessionId:sessionId,senderName:'🍎 iPhone Safari',files:files.map(f=>({name:f.name,sizeBytes:f.size,category:'iPhone'}))})
    });
  }catch(_){}

  const qEl=document.getElementById('upQueue');
  qEl.innerHTML=files.map((f,idx)=>'<div class="file-row"><div><div class="fname">'+escapeHtml(f.name)+'</div><div class="fmeta" id="st_'+idx+'">⏳ '+fmt(f.size)+'</div></div></div>').join('');

  for(let fi=0;fi<files.length;fi++){
    const file=files[fi];
    const totalChunks=Math.max(1,Math.ceil(file.size/CHUNK_SIZE));
    const uploadId='ios_'+sessionId.replace(/[^a-zA-Z0-9_-]/g,'_')+'_'+fi;
    const statusEl=document.getElementById('st_'+fi);
    statusEl.textContent='🔎 فحص الملف واستعادة الشرائح المحفوظة...';
    try{
      const expectedCrc32=await fileCrc32(file);
      const statusUrl='/api/turbodrop/upload-status?'+new URLSearchParams({
        uploadId:uploadId,totalBytes:String(file.size),totalChunks:String(totalChunks),chunkSize:String(CHUNK_SIZE)
      }).toString();
      const sr=await fetch(statusUrl,{headers:{'X-Turbo-Token':TOKEN}});
      if(!sr.ok)throw new Error('تعذر استعادة حالة النقل ('+sr.status+')');
      const statusJson=await sr.json();
      if(statusJson.completed===true && statusJson.fileName===safeFileName(file.name) &&
         Number(statusJson.sizeBytes)===file.size &&
         String(statusJson.crc32||'').toUpperCase()===expectedCrc32){
        statusEl.textContent='✅ الملف مكتمل بالفعل وتم التحقق منه ('+fmt(file.size)+')';
        continue;
      }
      const received=statusJson.chunks||{};
      statusEl.textContent='⚡ إرسال '+totalChunks+' شريحة عبر '+MAX_STREAMS+' مساراً...';

      for(let base=0;base<totalChunks;base+=MAX_STREAMS){
        const jobs=[];
        const count=Math.min(MAX_STREAMS,totalChunks-base);
        for(let k=0;k<count;k++){
          const ci=base+k;
          jobs.push((async()=>{
            const slice=new Uint8Array(await file.slice(ci*CHUNK_SIZE,Math.min(file.size,(ci+1)*CHUNK_SIZE)).arrayBuffer());
            const crc=crc32Hex(slice);
            if(String(received[String(ci)]||'').toUpperCase()===crc){
              sentBatchBytes+=slice.length;
              updateUploadProgress(fi,files,totalBatchBytes,sentBatchBytes);
              return;
            }
            let ok=false;
            let lastError='';
            for(let attempt=1;attempt<=15;attempt++){
              try{
                const r=await fetch('/api/turbodrop/upload-chunk?uploadId='+encodeURIComponent(uploadId)+'&chunk='+ci+'&crc32='+crc,{
                  method:'POST',
                  headers:{
                    
                    'X-Turbo-Upload-Id':uploadId,
                    'X-Turbo-Chunk-Index':String(ci),
                    'X-Turbo-Total-Chunks':String(totalChunks),
                    'X-Turbo-Total-Bytes':String(file.size),
                    'X-Turbo-Parallel-Streams':String(MAX_STREAMS),
                    'X-Turbo-File-Name':encodeURIComponent(file.name),
                    'X-Turbo-Sender-Name':encodeURIComponent('🍎 iPhone'),
                    'X-Chunk-CRC32':crc
                  },
                  body:slice
                });
                if(r.ok){ok=true;break;}
                lastError='HTTP '+r.status;
              }catch(e){lastError=String(e);}
              await new Promise(res=>setTimeout(res,Math.min(8000,250*Math.pow(2,Math.min(attempt-1,5)))));
            }
            if(!ok)throw new Error('فشل إرسال الشريحة '+(ci+1)+': '+lastError);
            sentBatchBytes+=slice.length;
            updateUploadProgress(fi,files,totalBatchBytes,sentBatchBytes);
          })());
        }
        const results=await Promise.allSettled(jobs);
        const failed=results.find(x=>x.status==='rejected');
        if(failed)throw failed.reason||new Error('فشل جزء من النقل');
      }

      const cr=await fetch('/api/turbodrop/commit-upload',{
        method:'POST',
        headers:{'Content-Type':'application/json','X-Turbo-Token':TOKEN},
        body:JSON.stringify({
          uploadId:uploadId,fileName:file.name,senderName:'🍎 iPhone',
          totalChunks:totalChunks,totalBytes:file.size,
          expectedCrc32:expectedCrc32,parallelStreams:MAX_STREAMS
        })
      });
      const cj=await cr.json();
      if(!cr.ok||cj.ok!==true)throw new Error(cj.error||'فشل التحقق النهائي من الملف');
      statusEl.textContent='✅ تم النقل والتحقق من الملف ('+fmt(file.size)+')';
    }catch(e){
      anyFileFailed=true;
      statusEl.textContent='⏸️ '+escapeHtml(e&&e.message?e.message:String(e))+' — الشرائح السليمة محفوظة لإعادة المحاولة';
    }
  }
  document.getElementById('upStatus').textContent=anyFileFailed
    ?'⚠️ توجد ملفات غير مكتملة. أعد اختيار الملفات في نفس تبويب Safari لاستكمال الشرائح المحفوظة.'
    :'✅ اكتمل نقل جميع الملفات مع التحقق من سلامتها.';
}

async function downloadSharedFile(name){
  const grantResponse=await fetch('/api/turbodrop/download-ticket',{
    method:'POST',
    headers:{'Content-Type':'application/json','X-Turbo-Token':TOKEN},
    body:JSON.stringify({name:name})
  });
  if(!grantResponse.ok)throw new Error('تعذر إنشاء رابط تنزيل آمن');
  const grant=await grantResponse.json();
  if(!grant.url)throw new Error('رابط التنزيل غير صالح');
  const anchor=document.createElement('a');
  anchor.href=grant.url;
  anchor.download=name;
  document.body.appendChild(anchor);
  anchor.click();
  anchor.remove();
}
async function loadFiles(){
  const el = document.getElementById('fileList');
  try{
    const r = await fetch('/api/turbodrop/files',{headers:{'X-Turbo-Token':TOKEN}});
    const d = await r.json();
    if(!d.files || !d.files.length){
      el.innerHTML = '<p class="hint">لا توجد ملفات محددة للإرسال من الأندرويد حالياً — اختر ملفات من الأندرويد ثم اضغط تحديث.</p>';
      return;
    }
    el.innerHTML = d.files.map(f=>'<div class="file-row"><div><div class="fname">'+escapeHtml(f.name)+'</div><div class="fmeta">'+fmt(f.sizeBytes)+'</div></div><button class="dl-btn" type="button" data-download-name="'+escapeHtml(f.name)+'">حفظ ⬇️</button></div>').join('');
    el.querySelectorAll('[data-download-name]').forEach(button=>{
      button.addEventListener('click',async()=>{
        button.disabled=true;
        try{await downloadSharedFile(button.getAttribute('data-download-name')||'');}
        catch(_){button.textContent='فشل التنزيل';}
        finally{button.disabled=false;}
      });
    });
  }catch(e){
    el.innerHTML = '<p class="hint">⚠️ تعذّر الاتصال — تأكد من اتصالك بنفس الهوتسبوت أو الواي فاي.</p>';
  }
}
loadFiles();
setInterval(loadFiles, 5000);
</script>
</body>
</html>''';
  }

  @override
  Future<void> dispose() async {
    _beaconTimer?.cancel();
    if (Platform.isAndroid) {
      await NativePlatformBridge.setTransferForegroundService(enabled: false);
    }
    await _server?.close(force: true);
    _udpSocket?.close();
    await _peerController.close();
    await _fileController.close();
    await _incomingProgressController.close();
    await _sessionController.close();
  }
}
).hasMatch(token) ? token : null;
    } catch (_) {
      return null;
    } finally {
      client.close(force: true);
    }
  }

  Future<PeerDevice?> _quickProbeHttpPeer(
    String ip,
    int port, {
    required int timeoutMs,
    String knownToken = '',
  }) async {
    Socket? tcp;
    try {
      tcp = await Socket.connect(
        ip,
        port,
        timeout: Duration(milliseconds: timeoutMs),
      );
      tcp.destroy();
    } catch (_) {
      return null;
    }

    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 2);
    try {
      final req = await client.getUrl(
        Uri.parse('http://$ip:$port/api/turbodrop/info'),
      );
      final res = await req.close().timeout(const Duration(seconds: 2));
      if (res.statusCode != HttpStatus.ok) {
        await res.drain<void>();
        return null;
      }
      final body = await utf8.decoder.bind(res).join();
      final json = jsonDecode(body) as Map<String, dynamic>;
      final name = (json['deviceName'] ?? 'TurboDrop Device').toString();
      final ready = json['readyToReceive'] == true;

      // Public /info only proves that a device exists. A supplied QR token must
      // also pass the protected authentication endpoint before this peer can be
      // used by the pairing flow.
      if (knownToken.isNotEmpty) {
        final authReq = await client.getUrl(
          Uri.parse('http://$ip:$port/api/turbodrop/auth'),
        );
        authReq.headers.set('X-Turbo-Pairing-Context', 'probe');
        authReq.headers.set('X-Turbo-Pairing-Proof', await _createPairingProof(
          knownToken,
          'TurboDrop/v1/pairing/GET/${authReq.uri.path}/probe',
        ));
        final authRes = await authReq.close().timeout(
          const Duration(seconds: 2),
        );
        final authBody = await utf8.decoder.bind(authRes).join();
        if (authRes.statusCode != HttpStatus.ok) return null;
        final authJson = jsonDecode(authBody) as Map<String, dynamic>;
        if (authJson['authenticated'] != true ||
            authJson['deviceName'] != name) {
          return null;
        }
      }

      // Retain the token only after protected verification has succeeded.
      final peerToken = knownToken;
      return PeerDevice(
        id: 'lan_$ip:$port',
        name: name,
        platform: _guessPlatform((json['platform'] ?? '').toString()),
        ip: ip,
        port: port,
        protocolLabel: ready
            ? (peerToken.isEmpty
                ? 'TurboDrop • امسح QR للربط الآمن'
                : 'TurboDrop • مستعد للاستقبال ✅')
            : 'TurboDrop LAN Connected',
        linkBand: ready ? 'LAN Ready to Receive' : 'LAN Direct',
        estimatedMbps: 0,
        sessionToken: peerToken,
        maxParallelStreams: max(
          1,
          min((json['maxParallelStreams'] as num?)?.toInt() ?? 8, 32),
        ),
      );
    } catch (_) {
      return null;
    } finally {
      client.close(force: true);
    }
  }

  @override
  Future<bool> notifySessionStart({
    required PeerDevice peer,
    required String sessionId,
    required String senderName,
    required List<SessionManifestFile> files,
  }) async {
    if (!LocalNetworkPolicy.isLocalTransferAddress(peer.ip) ||
        peer.sessionToken.isEmpty) {
      return false;
    }
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 6);
    try {
      final uri = Uri.parse(
        'http://${peer.ip}:${peer.port}/api/turbodrop/session-start',
      );
      final req = await client.postUrl(uri);
      req.headers.set('X-Turbo-Pairing-Context', sessionId);
      req.headers.set('X-Turbo-Pairing-Proof', await _createPairingProof(
        peer.sessionToken,
        'TurboDrop/v1/pairing/POST/${uri.path}/$sessionId',
      ));
      req.headers.contentType = ContentType.json;
      req.write(
        jsonEncode({
          'sessionId': sessionId,
          'senderName': senderName,
          'files': files
              .map(
                (f) => {
                  'name': f.fileName,
                  'sizeBytes': f.sizeBytes,
                  'category': f.category,
                },
              )
              .toList(),
        }),
      );
      final res = await req.close().timeout(const Duration(seconds: 6));
      final responseBody = await utf8.decoder.bind(res).join();
      if (res.statusCode != HttpStatus.ok) return false;
      final acknowledgement = jsonDecode(responseBody) as Map<String, dynamic>;
      return acknowledgement['ok'] == true &&
          acknowledgement['count'] == files.length;
    } catch (_) {
      return false;
    } finally {
      client.close(force: true);
    }
  }

  /// Sends file bytes over up to 20 independent HTTP lanes. Upload IDs are stable
  /// for an unchanged source/peer pair so interrupted transfers can resume.
  @override
  Future<RealSendResult> sendRealFileToPeer({
    required PeerDevice peer,
    required String filePath,
    required String fileName,
    required String senderName,
    required SpeedProfile speedProfile,
    int? maxParallelStreams,
    bool vaultToVault = false,
    void Function(RealTransferProgress progress)? onProgress,
    MultiRecipientChunkDispatcher? scheduleChunk,
    String? schedulerSessionId,
    String? transferIdOverride,
  }) async {
    if (!LocalNetworkPolicy.isLocalTransferAddress(peer.ip)) {
      return RealSendResult(
        success: false,
        errorMessage: 'TurboDrop local-only mode refused a non-local network address.',
      );
    }
    if (peer.sessionToken.isEmpty) {
      return RealSendResult(
        success: false,
        errorMessage: 'لا يوجد تصريح اقتران لهذا الجهاز. امسح رمز QR الذي يعرضه جهاز الاستقبال أولاً.',
      );
    }
    final file = File(filePath);
    if (!await file.exists()) {
      return RealSendResult(
        success: false,
        errorMessage: 'File not found: $filePath',
      );
    }

    final stat = await file.stat();
    final totalBytes = stat.size;
    final chunkSize = min(speedProfile.chunkSizeKb * 1024, _maxChunkBytes);
    final concurrency = min(
      maxParallelStreams ?? speedProfile.maxStreams,
      min(peer.maxParallelStreams, 20),
    ).clamp(1, 20).toInt();
    final totalChunks = max(1, (totalBytes / chunkSize).ceil());
    final identity = utf8.encode(
      '$senderName|${peer.name}|$fileName|$totalBytes|${stat.modified.microsecondsSinceEpoch}',
    );
    final transferDigest = await Sha256().hash(identity);
    final uploadId = transferIdOverride ??
        'tx_${transferDigest.bytes.take(16).map((b) => b.toRadixString(16).padLeft(2, '0')).join()}';
    if (!RegExp(r'^[A-Za-z0-9_-]{1,96}$').hasMatch(uploadId)) {
      return const RealSendResult(
        success: false,
        errorMessage: 'Invalid transfer identifier.',
      );
    }
    // Full-file checksum is streamed from disk (constant memory) and is checked
    // again by the receiver before the final atomic rename.
    final expectedFileCrc = await _streamFileCrc32(file);
    final sw = Stopwatch()..start();
    var sentBytes = 0;

    onProgress?.call(
      RealTransferProgress(
        transferId: uploadId,
        fileName: fileName,
        peerName: peer.name,
        peerId: peer.id,
        transferredBytes: 0,
        totalBytes: totalBytes,
        speedMBps: 0,
        activeStreams: 0,
        isOutgoing: true,
        completed: false,
      ),
    );

    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 12)
      ..maxConnectionsPerHost = max(32, concurrency * 2 + 2);
    // Dart's per-client pool can bottleneck parallel uploads on some runtimes.
    // Give each negotiated lane its own one-connection pool, then reuse that
    // lane connection for subsequent batches.
    final laneClients = List<HttpClient>.generate(
      concurrency,
      (_) => HttpClient()
        ..connectionTimeout = const Duration(seconds: 12)
        ..maxConnectionsPerHost = 1,
      growable: false,
    );

    var secureSessionEstablished = false;
    try {
      // Native transfers fail closed when X25519 session negotiation fails.
      final localEphemeral = await TurboDropPairingCrypto.createEphemeralKey();
      final clientNonce = List<int>.generate(32, (_) => _secureRng.nextInt(256));
      final clientPublicKeyB64 = base64Url.encode(localEphemeral.publicKey);
      final clientNonceB64 = base64Url.encode(clientNonce);
      final clientTranscript = 'TurboDrop/v1/handshake/client/$uploadId/$clientPublicKeyB64/$clientNonceB64';
      final clientProof = await _createPairingProof(peer.sessionToken, clientTranscript);
      final secureSessionRequest = await client.postUrl(Uri.parse(
        'http://${peer.ip}:${peer.port}/api/turbodrop/secure-session',
      ));
      secureSessionRequest.headers.contentType = ContentType.json;
      secureSessionRequest.write(jsonEncode({
        'uploadId': uploadId,
        'publicKey': clientPublicKeyB64,
        'clientNonce': clientNonceB64,
        'proof': clientProof,
      }));
      final secureSessionResponse = await secureSessionRequest.close().timeout(const Duration(seconds: 12));
      final secureSessionBody = await utf8.decoder.bind(secureSessionResponse).join();
      if (secureSessionResponse.statusCode != HttpStatus.ok) {
        throw HttpException('Secure transfer negotiation failed: HTTP ${secureSessionResponse.statusCode}');
      }
      final secureSessionJson = jsonDecode(secureSessionBody) as Map<String, dynamic>;
      if (secureSessionJson['version'] != 1) throw const FormatException('Unsupported secure transfer protocol version.');
      final serverPublicKeyB64 = (secureSessionJson['publicKey'] ?? '').toString();
      final saltB64 = (secureSessionJson['salt'] ?? '').toString();
      final serverTranscript = 'TurboDrop/v1/handshake/server/$uploadId/$clientPublicKeyB64/$serverPublicKeyB64/$saltB64/$clientNonceB64';
      final expectedServerProof = await _createPairingProof(peer.sessionToken, serverTranscript);
      if (!_constantTimeEquals(expectedServerProof, (secureSessionJson['serverProof'] ?? '').toString())) {
        throw const FormatException('Secure peer identity proof failed.');
      }
      final sessionKey = await localEphemeral.derivePeerSessionKey(
        remotePublicKey: base64Url.decode(serverPublicKeyB64),
        salt: base64Url.decode(saltB64),
        sessionContext: uploadId,
      );
      secureSessionEstablished = true;


      // Ask the receiver which chunks are already durably stored. This makes a
      // retry (including after an app restart on the sender) skip intact chunks.
      final statusUri = Uri.parse(
        'http://${peer.ip}:${peer.port}/api/turbodrop/upload-status'
        '?uploadId=$uploadId&totalBytes=$totalBytes&totalChunks=$totalChunks&chunkSize=$chunkSize',
      );
      final statusReq = await client.getUrl(statusUri);
      final statusDetail = '$totalBytes/$totalChunks/$chunkSize';
      statusReq.headers.set('X-Turbo-Secure-Version', '1');
      statusReq.headers.set('X-Turbo-Session-Proof', await _createSecureRequestProof(
        sessionKey, 'GET', statusUri.path, uploadId, statusDetail,
      ));
      final statusRes = await statusReq.close().timeout(const Duration(seconds: 12));
      final statusBody = await utf8.decoder.bind(statusRes).join();
      final receivedChecksums = <String, String>{};
      if (statusRes.statusCode == HttpStatus.ok) {
        final statusJson = jsonDecode(statusBody) as Map<String, dynamic>;
        if (statusJson['completed'] == true &&
            (statusJson['crc32'] ?? '').toString().toUpperCase() == expectedFileCrc) {
          onProgress?.call(RealTransferProgress(
            transferId: uploadId,
            fileName: fileName,
            peerName: peer.name,
        peerId: peer.id,
            transferredBytes: totalBytes,
            totalBytes: totalBytes,
            speedMBps: 0,
            activeStreams: 0,
            isOutgoing: true,
            isEncrypted: secureSessionEstablished,
            completed: true,
          ));
          return RealSendResult(
            success: true,
            bytesSent: totalBytes,
            crc32Hex: expectedFileCrc,
            avgSpeedMBps: 0,
          );
        }
        final rawChecksums = statusJson['chunks'];
        if (rawChecksums is Map) {
          for (final entry in rawChecksums.entries) {
            receivedChecksums[entry.key.toString()] = entry.value.toString().toUpperCase();
          }
        }
      } else if (statusRes.statusCode != HttpStatus.notFound) {
        throw HttpException('Could not resume upload: HTTP ${statusRes.statusCode}');
      }

      for (var baseIdx = 0; baseIdx < totalChunks; baseIdx += concurrency) {
        // Real Pause / Resume check between batches!
        await _waitWhilePaused(uploadId, () {
          onProgress?.call(
            RealTransferProgress(
              transferId: uploadId,
              fileName: fileName,
              peerName: peer.name,
        peerId: peer.id,
              transferredBytes: sentBytes,
              totalBytes: totalBytes,
              speedMBps: 0,
              activeStreams: 0,
              isOutgoing: true,
                isEncrypted: secureSessionEstablished,
              completed: false,
              paused: true,
            ),
          );
        });

        final batchCount = min(concurrency, totalChunks - baseIdx);
        final futures = <Future<void>>[];
        // Prepare each bounded batch before opening sockets so slow local AEAD
        // work cannot serialize network lanes one at a time.
        final sendBarrier = Completer<void>();

        for (var offsetIdx = 0; offsetIdx < batchCount; offsetIdx++) {
          final chunkIdx = baseIdx + offsetIdx;
          futures.add(() async {
            final start = chunkIdx * chunkSize;
            final len = min(chunkSize, totalBytes - start);
            final raf = await file.open();
            late final List<int> slice;
            try {
              await raf.setPosition(start);
              slice = len > 0 ? await raf.read(len) : <int>[];
            } finally {
              await raf.close();
            }

            final crc = Crc32.hex(slice);
            // Receiver already has this exact chunk; do not waste bandwidth.
            if (receivedChecksums['$chunkIdx'] == crc) {
              sentBytes += slice.length;
              return;
            }
            final encryptedChunk = await TurboDropPairingCrypto.encryptChunk(
              sessionKey: sessionKey,
              plaintext: slice,
              transferId: uploadId,
              chunkIndex: chunkIdx,
            );
            final wireBytes = Uint8List.fromList([
              ...encryptedChunk.nonce,
              ...encryptedChunk.mac,
              ...encryptedChunk.cipherText,
            ]);
            await sendBarrier.future;
            Future<void> executeChunk() async {
              var uploaded = false;
              Object? lastErr;

            for (var attempt = 1; attempt <= 15; attempt++) {
              try {
                final uri = Uri.parse(
                  'http://${peer.ip}:${peer.port}/api/turbodrop/upload-chunk'
                  '?uploadId=$uploadId&chunk=$chunkIdx&crc32=$crc',
                );
                final req = await laneClients[offsetIdx].postUrl(uri);
                req.headers.set('X-Turbo-Upload-Id', uploadId);
                req.headers.set('X-Turbo-Chunk-Index', '$chunkIdx');
                req.headers.set('X-Turbo-Total-Chunks', '$totalChunks');
                req.headers.set('X-Turbo-Total-Bytes', '$totalBytes');
                req.headers.set('X-Turbo-Parallel-Streams', '$concurrency');
                req.headers.set(
                  'X-Turbo-File-Name',
                  Uri.encodeComponent(fileName),
                );
                req.headers.set(
                  'X-Turbo-Sender-Name',
                  Uri.encodeComponent(senderName),
                );
                req.headers.set('X-Chunk-CRC32', crc);
                req.headers.set('X-Turbo-Secure-Version', '1');
                final chunkProofDetail = [
                  '$chunkIdx',
                  '$totalChunks',
                  '$totalBytes',
                  Uri.encodeComponent(fileName),
                  Uri.encodeComponent(senderName),
                  '$concurrency',
                  crc,
                ].join('|');
                req.headers.set('X-Turbo-Session-Proof', await _createSecureRequestProof(
                  sessionKey, 'POST', '/api/turbodrop/upload-chunk', uploadId, chunkProofDetail,
                ));
                req.headers.contentLength = wireBytes.length;
                req.add(wireBytes);

                final res = await req.close().timeout(
                  const Duration(seconds: 25),
                );
                final respText = await utf8.decoder.bind(res).join();
                if (res.statusCode == HttpStatus.ok) {
                  uploaded = true;
                  break;
                }
                lastErr = 'HTTP ${res.statusCode}: $respText';
              } catch (e) {
                lastErr = e;
              }
              final backoffMs = min(8000, 250 * (1 << min(attempt - 1, 5)));
              await Future<void>.delayed(Duration(milliseconds: backoffMs));
            }

            if (!uploaded) {
              throw HttpException(
                'Chunk $chunkIdx failed after retries: $lastErr',
              );
            }

            sentBytes += slice.length;
            final sec = max(sw.elapsedMilliseconds / 1000.0, 0.05);
            final mbps = (sentBytes / (1024 * 1024)) / sec;
            onProgress?.call(
              RealTransferProgress(
                transferId: uploadId,
                fileName: fileName,
                peerName: peer.name,
        peerId: peer.id,
                transferredBytes: min(sentBytes, totalBytes),
                totalBytes: totalBytes,
                speedMBps: mbps,
                activeStreams: batchCount,
                isOutgoing: true,
                isEncrypted: secureSessionEstablished,
                completed: false,
              ),
            );

            }
            if (scheduleChunk != null) {
              await scheduleChunk(
                RecipientChunkTask(
                  peerId: peer.id,
                  sessionId: schedulerSessionId ?? uploadId,
                  payloadId: uploadId,
                  chunkIndex: chunkIdx,
                ),
                executeChunk,
              );
            } else {
              await executeChunk();
            }
          }());
        }

        sendBarrier.complete();
        await Future.wait(futures);
      }

      final commitUri = Uri.parse(
        'http://${peer.ip}:${peer.port}/api/turbodrop/commit-upload',
      );
      final commitReq = await client.postUrl(commitUri);
      commitReq.headers.set('X-Turbo-Secure-Version', '1');
      commitReq.headers.set('X-Turbo-Upload-Id', uploadId);
      final commitContext = [
        fileName,
        senderName,
        '$totalChunks',
        '$totalBytes',
        expectedFileCrc,
        '$concurrency',
        vaultToVault ? '1' : '0',
      ].join('|');
      commitReq.headers.set('X-Turbo-Commit-Context', commitContext);
      commitReq.headers.set('X-Turbo-Session-Proof', await _createSecureRequestProof(
        sessionKey, 'POST', commitUri.path, uploadId, commitContext,
      ));
      commitReq.headers.contentType = ContentType.json;
      commitReq.write(
        jsonEncode({
          'uploadId': uploadId,
          'fileName': fileName,
          'senderName': senderName,
          'totalChunks': totalChunks,
          'totalBytes': totalBytes,
          'expectedCrc32': expectedFileCrc,
          'parallelStreams': concurrency,
          'vaultToVault': vaultToVault,
        }),
      );
      final commitRes = await commitReq.close().timeout(
        const Duration(seconds: 30),
      );
      final commitBody = await utf8.decoder.bind(commitRes).join();
      final decoded = jsonDecode(commitBody) as Map<String, dynamic>;

      if (commitRes.statusCode != HttpStatus.ok || decoded['ok'] != true) {
        final msg = (decoded['error'] ?? 'Commit failed').toString();
        onProgress?.call(
          RealTransferProgress(
            transferId: uploadId,
            fileName: fileName,
            peerName: peer.name,
        peerId: peer.id,
            transferredBytes: sentBytes,
            totalBytes: totalBytes,
            speedMBps: 0,
            activeStreams: 0,
            isOutgoing: true,
                isEncrypted: secureSessionEstablished,
            completed: false,
            failed: true,
            errorMessage: msg,
          ),
        );
        return RealSendResult(success: false, errorMessage: msg);
      }

      final sec = max(sw.elapsedMilliseconds / 1000.0, 0.05);
      final avgSpeed = (totalBytes / (1024 * 1024)) / sec;
      final crcHex = (decoded['crc32'] ?? '').toString();

      onProgress?.call(
        RealTransferProgress(
          transferId: uploadId,
          fileName: fileName,
          peerName: peer.name,
        peerId: peer.id,
          transferredBytes: totalBytes,
          totalBytes: totalBytes,
          speedMBps: avgSpeed,
          activeStreams: 0,
          isOutgoing: true,
                isEncrypted: secureSessionEstablished,
          completed: true,
        ),
      );

      return RealSendResult(
        success: true,
        bytesSent: totalBytes,
        crc32Hex: crcHex,
        avgSpeedMBps: avgSpeed,
      );
    } catch (e) {
      onProgress?.call(
        RealTransferProgress(
          transferId: uploadId,
          fileName: fileName,
          peerName: peer.name,
        peerId: peer.id,
          transferredBytes: sentBytes,
          totalBytes: totalBytes,
          speedMBps: 0,
          activeStreams: 0,
          isOutgoing: true,
                isEncrypted: secureSessionEstablished,
          completed: false,
          failed: true,
          errorMessage: e.toString(),
        ),
      );
      return RealSendResult(success: false, errorMessage: e.toString());
    } finally {
      _pausedTransfers.remove(uploadId);
      for (final laneClient in laneClients) {
        laneClient.close(force: true);
      }
      client.close(force: true);
    }
  }

  /// Pulls queued files with peer-negotiated parallel Range lanes and durable
  /// per-chunk checkpoints, CRC verification, and pause/resume support.
  @override
  Future<int> pullQueuedFilesFromPeer({
    required PeerDevice peer,
    required String destinationFolder,
    required SpeedProfile speedProfile,
    int? maxParallelStreams,
    bool vaultToVault = false,
    void Function(RealTransferProgress progress)? onProgress,
    void Function(List<SessionManifestFile> manifest)? onManifestLoaded,
  }) async {
    if (peer.sessionToken.isEmpty ||
        !LocalNetworkPolicy.isLocalTransferAddress(peer.ip)) {
      return 0;
    }
    final targetDir = Directory(
      destinationFolder.isEmpty ? _storageDir().path : destinationFolder,
    );
    if (!await targetDir.exists()) {
      await targetDir.create(recursive: true);
    }

    final concurrency = min(
      maxParallelStreams ?? speedProfile.maxStreams,
      min(peer.maxParallelStreams, 20),
    ).clamp(1, 20).toInt();
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 12)
      ..maxConnectionsPerHost = concurrency + 2;
    var pulledCount = 0;

    try {
      final listUri = Uri.parse(
        'http://${peer.ip}:${peer.port}/api/turbodrop/files?queuedOnly=1',
      );
      final listReq = await client.getUrl(listUri);
      listReq.headers.set('X-Turbo-Pairing-Context', 'files');
      listReq.headers.set('X-Turbo-Pairing-Proof', await _createPairingProof(
        peer.sessionToken,
        'TurboDrop/v1/pairing/GET/${listUri.path}/files',
      ));
      final listRes = await listReq.close().timeout(const Duration(seconds: 10));
      if (listRes.statusCode != HttpStatus.ok) {
        await listRes.drain<void>();
        return 0;
      }
      final body = await utf8.decoder.bind(listRes).join();
      final decoded = jsonDecode(body) as Map<String, dynamic>;
      final rawFiles = (decoded['files'] as List<dynamic>?) ?? const [];

      final manifest = rawFiles
          .whereType<Map<dynamic, dynamic>>()
          .map((entry) => SessionManifestFile(
                fileName: _sanitizeName((entry['name'] ?? '').toString()),
                sizeBytes: (entry['sizeBytes'] as num?)?.toInt() ?? 0,
                category: 'Incoming',
              ))
          .where((m) => m.fileName.isNotEmpty)
          .toList();
      if (manifest.isNotEmpty) onManifestLoaded?.call(manifest);

      final manager = ResilientDownloadManager(
        chunkSizeBytes: min(speedProfile.chunkSizeKb * 1024, _maxChunkBytes),
        maxRetriesPerChunk: 15,
        retryBaseDelay: const Duration(milliseconds: 350),
        maxParallelChunks: concurrency,
      );

      for (final entry in rawFiles.whereType<Map<dynamic, dynamic>>()) {
        final safeName = _sanitizeName((entry['name'] ?? '').toString());
        final totalBytes = (entry['sizeBytes'] as num?)?.toInt() ?? 0;
        final etag = (entry['etag'] ?? '').toString();
        final expectedCrc = (entry['crc32'] ?? '').toString();
        if (safeName.isEmpty || totalBytes < 0 || totalBytes > _maxUploadBytes) {
          continue;
        }

        final identity = utf8.encode(
          '${peer.name}:${peer.port}|$safeName|$totalBytes|$etag',
        );
        final digest = await Sha256().hash(identity);
        final transferId =
            'pull_${digest.bytes.take(16).map((b) => b.toRadixString(16).padLeft(2, '0')).join()}';
        final downloadChunkSize = min(speedProfile.chunkSizeKb * 1024, _maxChunkBytes);
        final localEphemeral = await TurboDropPairingCrypto.createEphemeralKey();
        final clientNonce = List<int>.generate(32, (_) => _secureRng.nextInt(256));
        final clientPublicKeyB64 = base64Url.encode(localEphemeral.publicKey);
        final clientNonceB64 = base64Url.encode(clientNonce);
        final clientTranscript = 'TurboDrop/v1/handshake/client/$transferId/$clientPublicKeyB64/$clientNonceB64';
        final clientProof = await _createPairingProof(peer.sessionToken, clientTranscript);
        final handshakeReq = await client.postUrl(Uri.parse(
          'http://${peer.ip}:${peer.port}/api/turbodrop/secure-session',
        ));
        handshakeReq.headers.contentType = ContentType.json;
        handshakeReq.write(jsonEncode({
          'uploadId': transferId,
          'publicKey': clientPublicKeyB64,
          'clientNonce': clientNonceB64,
          'proof': clientProof,
        }));
        final handshakeRes = await handshakeReq.close().timeout(const Duration(seconds: 12));
        final handshakeBody = await utf8.decoder.bind(handshakeRes).join();
        if (handshakeRes.statusCode != HttpStatus.ok) {
          throw HttpException('Secure download negotiation failed: HTTP ${handshakeRes.statusCode}');
        }
        final handshakeJson = jsonDecode(handshakeBody) as Map<String, dynamic>;
        if (handshakeJson['version'] != 1) throw const FormatException('Unsupported secure download protocol.');
        final serverPublicKeyB64 = (handshakeJson['publicKey'] ?? '').toString();
        final saltB64 = (handshakeJson['salt'] ?? '').toString();
        final serverTranscript = 'TurboDrop/v1/handshake/server/$transferId/$clientPublicKeyB64/$serverPublicKeyB64/$saltB64/$clientNonceB64';
        final expectedServerProof = await _createPairingProof(peer.sessionToken, serverTranscript);
        if (!_constantTimeEquals(expectedServerProof, (handshakeJson['serverProof'] ?? '').toString())) {
          throw const FormatException('Secure download peer proof failed.');
        }
        final downloadSessionKey = await localEphemeral.derivePeerSessionKey(
          remotePublicKey: base64Url.decode(serverPublicKeyB64),
          salt: base64Url.decode(saltB64),
          sessionContext: transferId,
        );
        final downloadUri = Uri.parse(
          'http://${peer.ip}:${peer.port}/api/turbodrop/download'
          '?name=${Uri.encodeQueryComponent(safeName)}',
        );

        void emitSnapshot(ResilientDownloadSnapshot snapshot) {
          final isCompleted = snapshot.state == DownloadState.completed;
          final isPaused = snapshot.state == DownloadState.paused;
          final isFailed = snapshot.state == DownloadState.failed;
          final progress = RealTransferProgress(
            transferId: transferId,
            fileName: safeName,
            peerName: peer.name,
        peerId: peer.id,
            transferredBytes: min(snapshot.downloadedBytes, totalBytes),
            totalBytes: totalBytes,
            speedMBps: snapshot.speedMBps,
            activeStreams: (isCompleted || isPaused || isFailed)
                ? 0
                : (snapshot.state == DownloadState.downloading
                    ? min(
                        concurrency,
                        max(1, (totalBytes / min(speedProfile.chunkSizeKb * 1024, _maxChunkBytes)).ceil()),
                      )
                    : 0),
            isOutgoing: false,
            isEncrypted: true,
            completed: isCompleted,
            paused: isPaused,
            failed: isFailed,
            errorMessage: snapshot.errorDetail,
          );
          onProgress?.call(progress);
          _incomingProgressController.add(progress);
        }

        _activeDownloadManagers[transferId] = manager;
        late final ResilientDownloadSnapshot snapshot;
        try {
          snapshot = await manager.download(
            id: transferId,
            url: downloadUri.toString(),
            destinationDir: targetDir.path,
            fileName: safeName,
            expectedShaOrCrc32: expectedCrc.isEmpty ? null : expectedCrc,
            requestHeaders: {
              'X-Turbo-Pairing-Context': safeName,
              'X-Turbo-Head-Proof': await _createPairingProof(
                peer.sessionToken,
                'TurboDrop/v1/pairing/HEAD/${downloadUri.path}/$safeName',
              ),
              'X-Turbo-Get-Proof': await _createPairingProof(
                peer.sessionToken,
                'TurboDrop/v1/pairing/GET/${downloadUri.path}/$safeName',
              ),
              'X-Turbo-Secure-Version': '1',
              'X-Turbo-Download-Id': transferId,
              'X-Turbo-Download-Chunk-Size': '$downloadChunkSize',
            },
            decryptChunk: (chunkIndex, wireBytes) async {
              if (wireBytes.length < 28) {
                throw const FormatException('Encrypted download chunk is truncated.');
              }
              return TurboDropPairingCrypto.decryptChunk(
                sessionKey: downloadSessionKey,
                encrypted: EncryptedTransferChunk(
                  nonce: wireBytes.sublist(0, 12),
                  mac: wireBytes.sublist(12, 28),
                  cipherText: wireBytes.sublist(28),
                ),
                transferId: transferId,
                chunkIndex: chunkIndex,
              );
            },
            onProgress: emitSnapshot,
          );
        } finally {
          try {
            final closeUri = Uri.parse(
              'http://${peer.ip}:${peer.port}/api/turbodrop/secure-session-close',
            );
            final closeReq = await client.postUrl(closeUri);
            closeReq.headers.set('X-Turbo-Secure-Version', '1');
            closeReq.headers.set('X-Turbo-Upload-Id', transferId);
            closeReq.headers.set('X-Turbo-Session-Proof', await _createSecureRequestProof(
              downloadSessionKey, 'POST', closeUri.path, transferId, 'close',
            ));
            final closeRes = await closeReq.close().timeout(const Duration(seconds: 8));
            await closeRes.drain<void>();
          } catch (_) {}
          _activeDownloadManagers.remove(transferId);
          _pausedTransfers.remove(transferId);
        }

        if (snapshot.state != DownloadState.completed) {
          // Keep verified chunk files and manifest. A later retry resumes only
          // missing or damaged ranges; never delete a user's partial progress.
          continue;
        }

        final savedFile = File(snapshot.finalPath);
        if (!await savedFile.exists()) continue;
        final finalLen = await savedFile.length();
        _receivedCount++;
        pulledCount++;
        final crcHex = snapshot.crc32Hex.isNotEmpty
            ? snapshot.crc32Hex
            : await _streamFileCrc32(savedFile);
        _fileController.add(
          IncomingWebFile(
            fileName: savedFile.uri.pathSegments.last,
            sizeBytes: finalLen,
            savedPath: savedFile.path,
            checksumHex: crcHex,
            senderName: peer.name,
            vaultToVault: vaultToVault,
          ),
        );
      }
      return pulledCount;
    } catch (_) {
      return pulledCount;
    } finally {
      client.close(force: true);
    }
  }

  Future<Map<String, dynamic>?> _readValidUploadReceipt(String uploadId) async {
    try {
      final receiptFile = File(
        '${_storageDir().path}${Platform.pathSeparator}.td_receipts'
        '${Platform.pathSeparator}$uploadId.json',
      );
      if (!await receiptFile.exists()) return null;
      final receipt = jsonDecode(await receiptFile.readAsString())
          as Map<String, dynamic>;
      final savedName = (receipt['savedName'] ?? '').toString();
      final sizeBytes = (receipt['sizeBytes'] as num?)?.toInt() ?? -1;
      final expectedCrc = (receipt['crc32'] ?? '').toString().toUpperCase();
      if (savedName.isEmpty ||
          savedName == '.' ||
          savedName == '..' ||
          savedName.contains('/') ||
          savedName.contains(String.fromCharCode(92)) ||
          sizeBytes < 0 ||
          expectedCrc.isEmpty) {
        return null;
      }
      final savedFile = File(
        '${_storageDir().path}${Platform.pathSeparator}$savedName',
      );
      if (!await savedFile.exists() || await savedFile.length() != sizeBytes) {
        return null;
      }
      if (await _streamFileCrc32(savedFile) != expectedCrc) return null;
      return receipt;
    } catch (_) {
      return null;
    }
  }

  Future<void> _writeUploadReceipt({
    required String uploadId,
    required String originalName,
    required String savedName,
    required int sizeBytes,
    required String crc32,
  }) async {
    final receiptDir = Directory(
      '${_storageDir().path}${Platform.pathSeparator}.td_receipts',
    );
    await receiptDir.create(recursive: true);
    final receiptFile = File(
      '${receiptDir.path}${Platform.pathSeparator}$uploadId.json',
    );
    final tempFile = File('${receiptFile.path}.tmp');
    if (await tempFile.exists()) await tempFile.delete();
    await tempFile.writeAsString(
      jsonEncode({
        'uploadId': uploadId,
        'originalName': originalName,
        'savedName': savedName,
        'sizeBytes': sizeBytes,
        'crc32': crc32,
        'completedAt': DateTime.now().toIso8601String(),
      }),
      flush: true,
    );
    if (await receiptFile.exists()) await receiptFile.delete();
    await tempFile.rename(receiptFile.path);
  }

  /// Computes full IEEE CRC32 in streaming 256KB blocks (zero OOM on multi-GB files!).
  Future<String> _cachedFileCrc32(File file, FileStat stat) async {
    final cacheKey = '${stat.size}:${stat.modified.microsecondsSinceEpoch}';
    if (_sharedFileCrcCacheKeys[file.path] == cacheKey) {
      final cached = _sharedFileCrcCache[file.path];
      if (cached != null) return cached;
    }
    final crc = await _streamFileCrc32(file);
    _sharedFileCrcCacheKeys[file.path] = cacheKey;
    _sharedFileCrcCache[file.path] = crc;
    return crc;
  }

  Future<String> _streamFileCrc32(File file) async {
    var crc = 0;
    await for (final chunk in file.openRead()) {
      crc = Crc32.compute(chunk, crc);
    }
    return crc.toRadixString(16).padLeft(8, '0').toUpperCase();
  }

  /// Keep interrupted transfers for up to 24 hours, including across app restarts.
  /// The newest staged chunk timestamp is used so resumed transfers are not
  /// discarded merely because the receiver process was restarted.
  Future<void> _cleanupStaleStageDirectories() async {
    final root = _storageDir();
    if (!await root.exists()) return;
    final cutoff = DateTime.now().subtract(_stagingRetention);
    await for (final entity in root.list(followLinks: false)) {
      if (entity is! Directory ||
          !entity.path.split(Platform.pathSeparator).last.startsWith('.td_stage_')) {
        continue;
      }
      var lastTouched = (await entity.stat()).modified;
      await for (final child in entity.list(followLinks: false)) {
        final modified = (await child.stat()).modified;
        if (modified.isAfter(lastTouched)) lastTouched = modified;
      }
      if (lastTouched.isBefore(cutoff)) {
        try {
          await entity.delete(recursive: true);
        } catch (_) {
          // A concurrent writer may still own the staging directory.
        }
      }
    }
  }

  Directory _storageDir() => Directory(
    _destinationFolder.isEmpty
        ? Directory.systemTemp.path
        : _destinationFolder,
  );

  String _sanitizeName(String raw) =>
      raw.replaceAll(RegExp(r'[^a-zA-Z0-9._\-\u0600-\u06FF ]'), '_')
          .replaceAll(RegExp(r'^\.+'), '')
          .trim();

  /// Avoid silently replacing a file that already exists at the destination.
  Future<File> _availableDestinationFile(Directory dir, String rawName) async {
    final safeName = _sanitizeName(rawName);
    final dot = safeName.lastIndexOf('.');
    final stem = dot > 0 ? safeName.substring(0, dot) : safeName;
    final ext = dot > 0 ? safeName.substring(dot) : '';
    var candidate = File('${dir.path}${Platform.pathSeparator}$safeName');
    var suffix = 1;
    while (await candidate.exists()) {
      candidate = File(
        '${dir.path}${Platform.pathSeparator}$stem (${suffix++})$ext',
      );
    }
    return candidate;
  }

  void _applyRestrictedCors(HttpRequest req) {
    final origin = req.headers.value('origin');
    if (origin != null &&
        (origin == 'http://$_localIp:$_port' ||
            origin == 'http://127.0.0.1:$_port' ||
            origin == 'http://localhost:$_port')) {
      req.response.headers.set('Access-Control-Allow-Origin', origin);
      req.response.headers.set('Vary', 'Origin');
    }
    req.response.headers.set(
      'Access-Control-Allow-Methods',
      'GET, HEAD, POST, OPTIONS',
    );
    req.response.headers.set(
      'Access-Control-Allow-Headers',
      'Content-Type, Range, If-Range, X-Turbo-Token, X-Turbo-Pairing-Proof, X-Turbo-Pairing-Context, X-Turbo-Head-Proof, X-Turbo-Get-Proof, X-Turbo-Session-Proof, X-Turbo-Secure-Version, X-Turbo-Commit-Context, X-Turbo-Download-Id, X-Turbo-Download-Chunk-Size, X-Turbo-File-Name, X-Turbo-Sender-Name, X-Turbo-Upload-Id, X-Turbo-Chunk-Index, X-Turbo-Total-Chunks, X-Turbo-Total-Bytes, X-Turbo-Parallel-Streams, X-Chunk-CRC32',
    );
    req.response.headers.set(
      'Access-Control-Expose-Headers',
      'Accept-Ranges, Content-Range, Content-Length, ETag, X-Chunk-CRC32, X-File-CRC32',
    );
  }

  Future<void> _sendUnauthorized(HttpRequest req) async {
    req.response.statusCode = HttpStatus.unauthorized;
    req.response.headers.contentType = ContentType.json;
    req.response.write(
      jsonEncode({
        'ok': false,
        'error': 'Unauthorized: valid TurboDrop session token required',
      }),
    );
    await req.response.close();
  }

  Future<void> _handleRequest(HttpRequest req) async {
    _applyRestrictedCors(req);

    if (req.method == 'OPTIONS') {
      req.response.statusCode = HttpStatus.noContent;
      await req.response.close();
      return;
    }

    final path = req.uri.path;

    // 1. Minimal Discovery Info Endpoint (NEVER leaks destinationFolder or file lists!)
    if (path == '/api/turbodrop/info') {
      req.response.headers.contentType = ContentType.json;
      req.response.write(
        jsonEncode({
          'app': 'TurboDrop',
          'version': '3.1.3',
          'deviceName': _deviceName,
          'platform': Platform.operatingSystem,
          'readyToReceive': _readyToReceive,
          'queuedFilesCount': _sharedSendFiles.length,
          'maxParallelStreams': 20,
          'iphoneBridgeReady': true,
        }),
      );
      await req.response.close();
      return;
    }

    if (path == '/api/localsend/v2/info') {
      req.response.headers.contentType = ContentType.json;
      req.response.write(
        jsonEncode({
          'alias': _deviceName,
          'version': '2.0',
          'deviceModel': 'TurboDrop (${Platform.operatingSystem})',
          'deviceType': Platform.isAndroid || Platform.isIOS
              ? 'mobile'
              : 'desktop',
          'fingerprint': 'turbodrop-${_deviceName.hashCode}',
          'download': true,
        }),
      );
      await req.response.close();
      return;
    }

    // Native bootstrap and native upload requests authenticate with transcript
    // proofs. The long-lived QR secret is never sent in an HTTP header.
    final isSecureBootstrap = path == '/api/turbodrop/secure-session' && req.method == 'POST';
    final isPairingProofRoute =
        (path == '/api/turbodrop/auth' && req.method == 'GET') ||
        (path == '/api/turbodrop/session-start' && req.method == 'POST') ||
        (path == '/api/turbodrop/files' && req.method == 'GET') ||
        (path == '/api/turbodrop/download' &&
            (req.method == 'GET' || req.method == 'HEAD'));
    final isSecureUploadRoute = req.headers.value('x-turbo-secure-version') == '1' &&
        ((path == '/api/turbodrop/upload-status' && req.method == 'GET') ||
         (path == '/api/turbodrop/upload-chunk' && req.method == 'POST') ||
         (path == '/api/turbodrop/commit-upload' && req.method == 'POST') ||
         (path == '/api/turbodrop/secure-session-close' && req.method == 'POST'));
    if (isPairingProofRoute) {
      // Download HEAD/GET use method-specific proof headers; recognize them as
      // pairing proofs instead of falling back to the legacy bearer-token path.
      final hasPairingProof =
          req.headers.value('x-turbo-pairing-proof') != null ||
          (path == '/api/turbodrop/download' &&
              (req.headers.value('x-turbo-head-proof') != null ||
                  req.headers.value('x-turbo-get-proof') != null));
      if (hasPairingProof) {
        if (!await _verifyPairingProof(req)) {
          await _sendUnauthorized(req);
          return;
        }
      } else if (!_isAuthorized(req)) {
        // Backward-compatible Safari portal path: browser requests cannot
        // attach custom pairing-proof headers and use the short-lived portal token.
        await _sendUnauthorized(req);
        return;
      }
    } else if (isSecureUploadRoute) {
      final uploadId = path == '/api/turbodrop/upload-status'
          ? (req.uri.queryParameters['uploadId'] ?? '')
          : (req.headers.value('x-turbo-upload-id') ?? '');
      final detail = path == '/api/turbodrop/upload-status'
          ? '${req.uri.queryParameters['totalBytes']}/${req.uri.queryParameters['totalChunks']}/${req.uri.queryParameters['chunkSize']}'
          : path == '/api/turbodrop/upload-chunk'
              ? [
                  req.headers.value('x-turbo-chunk-index') ?? '',
                  req.headers.value('x-turbo-total-chunks') ?? '',
                  req.headers.value('x-turbo-total-bytes') ?? '',
                  req.headers.value('x-turbo-file-name') ?? '',
                  req.headers.value('x-turbo-sender-name') ?? '',
                  req.headers.value('x-turbo-parallel-streams') ?? '',
                  req.headers.value('x-chunk-crc32') ?? '',
                ].join('|')
              : path == '/api/turbodrop/commit-upload'
                  ? (req.headers.value('x-turbo-commit-context') ?? '')
                  : 'close';
      if (!await _verifySecureUploadProof(req, uploadId, detail)) {
        await _sendUnauthorized(req);
        return;
      }
    } else if (!isSecureBootstrap && !_isAuthorized(req)) {
      await _sendUnauthorized(req);
      return;
    }

    // Bound authenticated write bursts per remote peer without throttling
    // ordinary discovery, reads, or the 20-lane download path.
    final isWriteBurstRoute = req.method == 'POST' &&
        (path == '/api/turbodrop/session-start' ||
         path == '/api/turbodrop/secure-session' ||
         path == '/api/turbodrop/secure-session-close' ||
         path == '/api/turbodrop/upload-chunk' ||
         path == '/api/turbodrop/commit-upload');
    if (isWriteBurstRoute) {
      final remoteKey = req.connectionInfo?.remoteAddress.address ?? 'unknown';
      if (!_requestRateLimiter.allow(remoteKey)) {
        req.response.statusCode = HttpStatus.tooManyRequests;
        req.response.headers.set(HttpHeaders.retryAfterHeader, '10');
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode({
          'ok': false,
          'error': 'Too many transfer write requests; retry shortly.',
        }));
        await req.response.close();
        return;
      }
    }

    // Per-upload ephemeral X25519 bootstrap for native transfer peers.
    if (path == '/api/turbodrop/secure-session' && req.method == 'POST') {
      try {
        if (req.contentLength > 4096) {
          req.response.statusCode = HttpStatus.requestEntityTooLarge;
          await req.response.close();
          return;
        }
        final bodyBuffer = BytesBuilder(copy: false);
        var bodyLength = 0;
        await for (final part in req) {
          bodyLength += part.length;
          if (bodyLength > 4096) {
            req.response.statusCode = HttpStatus.requestEntityTooLarge;
            await req.response.close();
            return;
          }
          bodyBuffer.add(part);
        }
        if (bodyLength < 2) {
          req.response.statusCode = HttpStatus.badRequest;
          await req.response.close();
          return;
        }
        final body = utf8.decode(bodyBuffer.takeBytes());
        final decoded = jsonDecode(body) as Map<String, dynamic>;
        final uploadId = (decoded['uploadId'] ?? '').toString();
        final remotePublicKey = base64Url.decode((decoded['publicKey'] ?? '').toString());
        final clientNonce = base64Url.decode((decoded['clientNonce'] ?? '').toString());
        final clientPublicKeyB64 = base64Url.encode(remotePublicKey);
        final clientNonceB64 = base64Url.encode(clientNonce);
        final clientTranscript = 'TurboDrop/v1/handshake/client/$uploadId/$clientPublicKeyB64/$clientNonceB64';
        final expectedClientProof = await _createPairingProof(_sessionToken, clientTranscript);
        if (!_constantTimeEquals(expectedClientProof, (decoded['proof'] ?? '').toString())) {
          req.response.statusCode = HttpStatus.unauthorized;
          await req.response.close();
          return;
        }
        if (clientNonce.length != 32 || uploadId.isEmpty || uploadId.length > 96 ||
            !uploadId.codeUnits.every((unit) =>
                (unit >= 48 && unit <= 57) || (unit >= 65 && unit <= 90) ||
                (unit >= 97 && unit <= 122) || unit == 45 || unit == 95) ||
            remotePublicKey.length != 32) {
          req.response.statusCode = HttpStatus.badRequest;
          await req.response.close();
          return;
        }
        final serverEphemeral = await TurboDropPairingCrypto.createEphemeralKey();
        final salt = List<int>.generate(32, (_) => _secureRng.nextInt(256));
        final sessionKey = await serverEphemeral.derivePeerSessionKey(
          remotePublicKey: remotePublicKey,
          salt: salt,
          sessionContext: uploadId,
        );
        final now = DateTime.now();
        _incomingSecureSessions.removeWhere((_, value) => !now.isBefore(value.expiresAt));
        if (!_incomingSecureSessions.containsKey(uploadId) &&
            _incomingSecureSessions.length >= 32) {
          req.response.statusCode = HttpStatus.tooManyRequests;
          await req.response.close();
          return;
        }
        _incomingSecureSessions[uploadId] = (
          key: sessionKey,
          expiresAt: DateTime.now().add(const Duration(hours: 2)),
          nonceChunks: <String, int>{},
        );
        final serverPublicKeyB64 = base64Url.encode(serverEphemeral.publicKey);
        final saltB64 = base64Url.encode(salt);
        final serverTranscript = 'TurboDrop/v1/handshake/server/$uploadId/$clientPublicKeyB64/$serverPublicKeyB64/$saltB64/$clientNonceB64';
        final serverProof = await _createPairingProof(_sessionToken, serverTranscript);
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode({
          'version': 1,
          'publicKey': serverPublicKeyB64,
          'salt': saltB64,
          'serverProof': serverProof,
        }));
      } catch (_) {
        req.response.statusCode = HttpStatus.badRequest;
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode({'ok': false, 'error': 'Invalid secure-session request'}));
      }
      await req.response.close();
      return;
    }

    if (path == '/api/turbodrop/secure-session-close' && req.method == 'POST') {
      final uploadId = req.headers.value('x-turbo-upload-id') ?? '';
      _incomingSecureSessions.remove(uploadId);
      req.response.headers.contentType = ContentType.json;
      req.response.write(jsonEncode({'ok': true}));
      await req.response.close();
      return;
    }

    if (path == '/api/turbodrop/download-ticket' && req.method == 'POST') {
      try {
        final body = await utf8.decoder.bind(req).join();
        final decoded = jsonDecode(body) as Map<String, dynamic>;
        final fileName = _sanitizeName((decoded['name'] ?? '').toString());
        if (fileName.isEmpty || !_sharedSendFiles.containsKey(fileName)) {
          req.response.statusCode = HttpStatus.notFound;
          req.response.write(jsonEncode({'ok': false, 'error': 'Shared file not found'}));
          await req.response.close();
          return;
        }
        final now = DateTime.now();
        _downloadTickets.removeWhere((_, grant) => !now.isBefore(grant.expiresAt));
        final ticket = _generateSecureToken();
        _downloadTickets[ticket] = (
          fileName: fileName,
          expiresAt: now.add(const Duration(seconds: 60)),
        );
        req.response.statusCode = HttpStatus.created;
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode({
          'ok': true,
          'url': '/api/turbodrop/download?ticket=$ticket',
          'expiresInSeconds': 60,
        }));
      } catch (_) {
        req.response.statusCode = HttpStatus.badRequest;
        req.response.write(jsonEncode({'ok': false, 'error': 'Invalid download ticket request'}));
      }
      await req.response.close();
      return;
    }

    if (path == '/api/turbodrop/auth' && req.method == 'GET') {
      req.response.headers.contentType = ContentType.json;
      req.response.write(jsonEncode({
        'authenticated': true,
        'deviceName': _deviceName,
        'protocol': 'TurboDrop',
      }));
      await req.response.close();
      return;
    }

    // 2. Apple-Grade Bidirectional Android ↔ iPhone Safari Bridge (/ios, /, /web-drop)
    if (path == '/' || path == '/ios' || path == '/web-drop') {
      req.response.headers.contentType = ContentType.html;
      req.response.headers.set('Referrer-Policy', 'no-referrer');
      req.response.headers.set(HttpHeaders.cacheControlHeader, 'no-store');
      req.response.write(
        _buildIphoneAndWebDropPortalHtml(_deviceName, _sessionToken),
      );
      await req.response.close();
      return;
    }

    // 3. Batch Transfer Manifest Handshake -> opens SHAREit-style Live Transfer Screen!
    if (path == '/api/turbodrop/session-start' && req.method == 'POST') {
      try {
        final body = await utf8.decoder.bind(req).join();
        final decoded = jsonDecode(body) as Map<String, dynamic>;
        final proofContext = req.headers.value('x-turbo-pairing-context') ?? '';
        final sessionId =
            (decoded['sessionId'] ??
                    'sess_${DateTime.now().millisecondsSinceEpoch}')
                .toString();
        if (req.headers.value('x-turbo-pairing-proof') != null &&
            sessionId != proofContext) {
          req.response.statusCode = HttpStatus.badRequest;
          await req.response.close();
          return;
        }
        final senderName = (decoded['senderName'] ?? 'Nearby Device')
            .toString();
        final rawList = (decoded['files'] as List<dynamic>?) ?? const [];
        final files = rawList
            .whereType<Map<dynamic, dynamic>>()
            .map(
              (f) => SessionManifestFile(
                fileName: _sanitizeName((f['name'] ?? '').toString()),
                sizeBytes: (f['sizeBytes'] as num?)?.toInt() ?? 0,
                category: (f['category'] ?? 'File').toString(),
              ),
            )
            .where((f) => f.fileName.isNotEmpty)
            .toList();
        _sessionController.add(
          IncomingTransferSession(
            sessionId: sessionId,
            peerName: senderName,
            files: files,
          ),
        );
        req.response.statusCode = HttpStatus.ok;
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode({'ok': true, 'count': files.length}));
      } catch (e) {
        req.response.statusCode = HttpStatus.badRequest;
        req.response.write(jsonEncode({'ok': false, 'error': e.toString()}));
      }
      await req.response.close();
      return;
    }

    // 4. Strictly serve ONLY explicitly shared files (NEVER expose destinationFolder!)
    if (path == '/api/turbodrop/files' && req.method == 'GET') {
      final list = <Map<String, dynamic>>[];
      for (final entry in _sharedSendFiles.entries) {
        final f = File(entry.value);
        if (await f.exists()) {
          final stat = await f.stat();
          list.add({
            'name': entry.key,
            'sizeBytes': stat.size,
            'etag': '"td-${stat.size}-${stat.modified.millisecondsSinceEpoch}"',
            'crc32': await _cachedFileCrc32(f, stat),
          });
        }
      }
      req.response.headers.contentType = ContentType.json;
      req.response.write(jsonEncode({'files': list}));
      await req.response.close();
      return;
    }

    // 5. True Streaming Download (Range + Full Stream, ZERO full-file RAM buffering!)
    if (path == '/api/turbodrop/download' &&
        (req.method == 'GET' || req.method == 'HEAD')) {
      final ticket = (req.uri.queryParameters['ticket'] ?? '').trim();
      final grant = ticket.isEmpty
          ? null
          : (req.method == 'HEAD'
                ? _downloadTickets[ticket]
                : _downloadTickets.remove(ticket));
      if (ticket.isNotEmpty &&
          (grant == null || !DateTime.now().isBefore(grant.expiresAt))) {
        await _sendUnauthorized(req);
        return;
      }
      final rawName = grant?.fileName ?? (req.uri.queryParameters['name'] ?? '');
      final safeName = _sanitizeName(rawName);
      final queuedPath = _sharedSendFiles[safeName];
      if (safeName.isEmpty || queuedPath == null) {
        req.response.statusCode = HttpStatus.notFound;
        req.response.write('File not shared');
        await req.response.close();
        return;
      }
      final file = File(queuedPath);
      if (!await file.exists()) {
        req.response.statusCode = HttpStatus.notFound;
        req.response.write('File not found');
        await req.response.close();
        return;
      }

      final stat = await file.stat();
      final totalLen = stat.size;
      final etag = '"td-$totalLen-${stat.modified.millisecondsSinceEpoch}"';

      req.response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
      req.response.headers.set(HttpHeaders.etagHeader, etag);
      req.response.headers.set(
        'Content-Disposition',
        'attachment; filename="$safeName"',
      );

      final secureDownload = req.headers.value('x-turbo-secure-version') == '1';
      final secureDownloadId = req.headers.value('x-turbo-download-id') ?? '';
      final secureDownloadSession = secureDownload
          ? _incomingSecureSessions[secureDownloadId]
          : null;
      if (secureDownload &&
          (secureDownloadSession == null ||
           !DateTime.now().isBefore(secureDownloadSession.expiresAt))) {
        _incomingSecureSessions.remove(secureDownloadId);
        req.response.statusCode = HttpStatus.preconditionFailed;
        await req.response.close();
        return;
      }
      if (req.method == 'HEAD') {
        if (secureDownload) req.response.headers.set('X-Turbo-Secure-Version', '1');
        req.response.headers.contentLength = totalLen;
        req.response.statusCode = HttpStatus.ok;
        await req.response.close();
        return;
      }

      final rangeHeader = req.headers.value(HttpHeaders.rangeHeader);
      final ifRange = req.headers.value('if-range');
      final allowRange =
          rangeHeader != null &&
          rangeHeader.startsWith('bytes=') &&
          (ifRange == null || ifRange == etag);

      if (allowRange) {
        final spec = rangeHeader.substring(6).split('-');
        final start = int.tryParse(spec[0]) ?? 0;
        final end = (spec.length > 1 && spec[1].isNotEmpty)
            ? min(int.tryParse(spec[1]) ?? (totalLen - 1), totalLen - 1)
            : min(start + _maxChunkBytes - 1, totalLen - 1);

        if (start < 0 ||
            start >= totalLen ||
            end < start ||
            (end - start + 1) > _maxChunkBytes) {
          req.response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
          req.response.headers.set('Content-Range', 'bytes */$totalLen');
          await req.response.close();
          return;
        }

        final len = end - start + 1;
        final downloadChunkSize = int.tryParse(
          req.headers.value('x-turbo-download-chunk-size') ?? '',
        ) ?? 0;
        if (secureDownload &&
            (downloadChunkSize < 1 || downloadChunkSize > _maxChunkBytes ||
             start % downloadChunkSize != 0 || len > downloadChunkSize)) {
          req.response.statusCode = HttpStatus.badRequest;
          await req.response.close();
          return;
        }
        final raf = await file.open();
        try {
          await raf.setPosition(start);
          final chunkBytes = await raf.read(len);
          req.response.statusCode = HttpStatus.partialContent;
          req.response.headers.set(
            'Content-Range',
            'bytes $start-$end/$totalLen',
          );
          req.response.headers.set('X-Chunk-CRC32', Crc32.hex(chunkBytes));
          if (secureDownload) {
            final encrypted = await TurboDropPairingCrypto.encryptChunk(
              sessionKey: secureDownloadSession!.key,
              plaintext: chunkBytes,
              transferId: secureDownloadId,
              chunkIndex: start ~/ downloadChunkSize,
            );
            final wireBytes = Uint8List.fromList([
              ...encrypted.nonce,
              ...encrypted.mac,
              ...encrypted.cipherText,
            ]);
            req.response.headers.set('X-Turbo-Secure-Version', '1');
            req.response.headers.contentLength = wireBytes.length;
            req.response.add(wireBytes);
          } else {
            req.response.headers.contentLength = chunkBytes.length;
            req.response.add(chunkBytes);
          }
          await req.response.close();
          return;
        } finally {
          await raf.close();
        }
      }

      if (secureDownload) {
        req.response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
        await req.response.close();
        return;
      }

      // Full download (e.g. iPhone Safari 1-tap download) — pure disk-to-socket stream!
      req.response.statusCode = HttpStatus.ok;
      req.response.headers.contentLength = totalLen;
      await req.response.addStream(file.openRead());
      await req.response.close();
      return;
    }

    // Resume handshake: return only chunk digests that are fully present on disk.
    if (path == '/api/turbodrop/upload-status' && req.method == 'GET') {
      final uploadId = req.uri.queryParameters['uploadId'] ?? '';
      final totalBytes = int.tryParse(req.uri.queryParameters['totalBytes'] ?? '') ?? -1;
      final totalChunks = int.tryParse(req.uri.queryParameters['totalChunks'] ?? '') ?? 0;
      final chunkSize = int.tryParse(req.uri.queryParameters['chunkSize'] ?? '') ?? 0;
      final validId = uploadId.isNotEmpty &&
          uploadId.length <= 96 &&
          uploadId.codeUnits.every((unit) =>
              (unit >= 48 && unit <= 57) ||
              (unit >= 65 && unit <= 90) ||
              (unit >= 97 && unit <= 122) ||
              unit == 45 ||
              unit == 95);
      if (!validId || totalBytes < 0 || totalBytes > _maxUploadBytes ||
          totalChunks < 1 || totalChunks > _maxUploadChunks ||
          chunkSize < 1 || chunkSize > _maxChunkBytes ||
          totalChunks != max(1, (totalBytes / chunkSize).ceil())) {
        req.response.statusCode = HttpStatus.badRequest;
        req.response.write(jsonEncode({'ok': false, 'error': 'Invalid resume metadata'}));
        await req.response.close();
        return;
      }
      final receipt = await _readValidUploadReceipt(uploadId);
      if (receipt != null) {
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode({
          'ok': true,
          'completed': true,
          'fileName': receipt['originalName'],
          'savedName': receipt['savedName'],
          'sizeBytes': receipt['sizeBytes'],
          'crc32': receipt['crc32'],
        }));
        await req.response.close();
        return;
      }
      final stageDir = Directory(
        '${_storageDir().path}${Platform.pathSeparator}.td_stage_$uploadId',
      );
      final checksums = <String, String>{};
      if (await stageDir.exists()) {
        for (var i = 0; i < totalChunks; i++) {
          final chunkFile = File(
            '${stageDir.path}${Platform.pathSeparator}chunk_${i.toString().padLeft(6, '0')}.part',
          );
          if (!await chunkFile.exists()) continue;
          final expectedLength = totalBytes == 0
              ? 0
              : min(chunkSize, totalBytes - i * chunkSize);
          if (await chunkFile.length() != expectedLength) continue;
          checksums['$i'] = await _streamFileCrc32(chunkFile);
        }
      }
      req.response.headers.contentType = ContentType.json;
      req.response.write(jsonEncode({'ok': true, 'chunks': checksums}));
      await req.response.close();
      return;
    }

    // 6. Authenticated chunk receiver with a strict 4 MiB per-chunk cap.
    if (path == '/api/turbodrop/upload-chunk' && req.method == 'POST') {
      final uploadId = _sanitizeName(
        req.headers.value('x-turbo-upload-id') ??
            req.uri.queryParameters['uploadId'] ??
            '',
      );
      final totalChunksHeader = int.tryParse(
        req.headers.value('x-turbo-total-chunks') ?? '',
      ) ?? 0;
      if (uploadId.isEmpty || uploadId.length > 96 ||
          !RegExp(r'^[a-zA-Z0-9_-]+$').hasMatch(uploadId) ||
          totalChunksHeader < 1 || totalChunksHeader > _maxUploadChunks) {
        req.response.statusCode = HttpStatus.badRequest;
        req.response.write(jsonEncode({'ok': false, 'error': 'Invalid upload metadata'}));
        await req.response.close();
        return;
      }
      final chunkIdx =
          int.tryParse(
            req.headers.value('x-turbo-chunk-index') ??
                req.uri.queryParameters['chunk'] ??
                '0',
          ) ??
          0;
      final totalBytes =
          int.tryParse(req.headers.value('x-turbo-total-bytes') ?? '0') ?? 0;
      if (totalBytes < 0 || totalBytes > _maxUploadBytes ||
          chunkIdx < 0 || chunkIdx >= totalChunksHeader) {
        req.response.statusCode = HttpStatus.requestEntityTooLarge;
        req.response.write(jsonEncode({'ok': false, 'error': 'Upload size or chunk index is outside the allowed limit'}));
        await req.response.close();
        return;
      }
      final now = DateTime.now();
      final expiredUploads = _incomingUploadTouchedAt.entries
          .where((entry) => now.difference(entry.value) > _stagingRetention)
          .map((entry) => entry.key)
          .toList();
      for (final expiredId in expiredUploads) {
        _activeIncomingUploads.remove(expiredId);
        _incomingUploadTouchedAt.remove(expiredId);
        _incomingBytesByUpload.remove(expiredId);
        _incomingWatchByUpload.remove(expiredId);
        _incomingChunkLengths.remove(expiredId);
        final expiredDir = Directory(
          '${_storageDir().path}${Platform.pathSeparator}.td_stage_$expiredId',
        );
        if (await expiredDir.exists()) {
          try { await expiredDir.delete(recursive: true); } catch (_) {}
        }
      }
      if (req.contentLength > _maxChunkBytes + 28) {
        req.response.statusCode = HttpStatus.requestEntityTooLarge;
        await req.response.close();
        return;
      }
      if (!_activeIncomingUploads.contains(uploadId) &&
          _activeIncomingUploads.length >= _maxConcurrentUploads) {
        req.response.statusCode = HttpStatus.tooManyRequests;
        req.response.write(jsonEncode({'ok': false, 'error': 'Too many active uploads'}));
        await req.response.close();
        return;
      }
      _activeIncomingUploads.add(uploadId);
      _incomingUploadTouchedAt[uploadId] = now;
      final fileNameHeader = req.headers.value('x-turbo-file-name');
      final fileName = _sanitizeName(
        fileNameHeader != null
            ? Uri.decodeComponent(fileNameHeader)
            : 'Incoming_File',
      );
      if (fileName.isEmpty || fileName.length > 240) {
        req.response.statusCode = HttpStatus.badRequest;
        req.response.write(jsonEncode({'ok': false, 'error': 'Invalid filename'}));
        await req.response.close();
        return;
      }
      final senderHeader = req.headers.value('x-turbo-sender-name');
      final senderName = senderHeader != null
          ? Uri.decodeComponent(senderHeader)
          : 'Nearby Device';
      final expectedCrc =
          (req.headers.value('x-chunk-crc32') ??
                  req.uri.queryParameters['crc32'] ??
                  '')
              .toUpperCase();

      final chunks = BytesBuilder(copy: false);
      var byteCount = 0;
      var exceeded = false;
      await for (final data in req) {
        byteCount += data.length;
        if (byteCount > _maxChunkBytes + 28) {
          exceeded = true;
          break;
        }
        chunks.add(data);
      }

      if (exceeded) {
        req.response.statusCode = HttpStatus.requestEntityTooLarge;
        req.response.headers.contentType = ContentType.json;
        req.response.write(
          jsonEncode({'ok': false, 'error': 'Chunk exceeds 4 MB safety limit'}),
        );
        await req.response.close();
        return;
      }

      final wireBytes = chunks.takeBytes();
      List<int> bytes = wireBytes;
      if (req.headers.value('x-turbo-secure-version') == '1') {
        final secureSession = _incomingSecureSessions[uploadId];
        if (secureSession == null || !DateTime.now().isBefore(secureSession.expiresAt)) {
          _incomingSecureSessions.remove(uploadId);
          req.response.statusCode = HttpStatus.preconditionFailed;
          req.response.headers.contentType = ContentType.json;
          req.response.write(jsonEncode({'ok': false, 'error': 'Secure session expired; renegotiate before retry.'}));
          await req.response.close();
          return;
        }
        if (wireBytes.length < 28) {
          req.response.statusCode = HttpStatus.badRequest;
          await req.response.close();
          return;
        }
        final nonceKey = wireBytes.take(12).map((value) => value.toRadixString(16).padLeft(2, '0')).join();
        final nonceOwner = secureSession.nonceChunks[nonceKey];
        if (nonceOwner != null && nonceOwner != chunkIdx) {
          req.response.statusCode = HttpStatus.conflict;
          req.response.headers.contentType = ContentType.json;
          req.response.write(jsonEncode({'ok': false, 'error': 'AEAD nonce reuse across chunk indices rejected.'}));
          await req.response.close();
          return;
        }
        try {
          bytes = await TurboDropPairingCrypto.decryptChunk(
            sessionKey: secureSession.key,
            encrypted: EncryptedTransferChunk(
              nonce: wireBytes.sublist(0, 12),
              mac: wireBytes.sublist(12, 28),
              cipherText: wireBytes.sublist(28),
            ),
            transferId: uploadId,
            chunkIndex: chunkIdx,
          );
          secureSession.nonceChunks[nonceKey] = chunkIdx;
        } catch (_) {
          req.response.statusCode = HttpStatus.badRequest;
          req.response.headers.contentType = ContentType.json;
          req.response.write(jsonEncode({'ok': false, 'error': 'Encrypted chunk authentication failed.'}));
          await req.response.close();
          return;
        }
      }
      if (bytes.length > _maxChunkBytes) {
        req.response.statusCode = HttpStatus.requestEntityTooLarge;
        await req.response.close();
        return;
      }
      final actualCrc = Crc32.hex(bytes);
      if (expectedCrc.isNotEmpty && expectedCrc != actualCrc) {
        req.response.statusCode = HttpStatus.conflict;
        req.response.headers.contentType = ContentType.json;
        req.response.write(
          jsonEncode({
            'ok': false,
            'error': 'CRC32 mismatch on chunk $chunkIdx',
          }),
        );
        await req.response.close();
        return;
      }

      final dir = _storageDir();
      if (!await dir.exists()) {
        await dir.create(recursive: true);
      }
      final stageDir = Directory(
        '${dir.path}${Platform.pathSeparator}.td_stage_$uploadId',
      );
      if (!await stageDir.exists() ||
          !_activeIncomingUploads.contains(uploadId)) {
        await stageDir.create(recursive: true);
      }
      final chunkFile = File(
        '${stageDir.path}${Platform.pathSeparator}chunk_${chunkIdx.toString().padLeft(6, '0')}.part',
      );
      // Serialize per-upload accounting and disk writes. Parallel HTTP lanes
      // must not race while replacing chunk lengths or updating aggregate bytes.
      final chunkProgress = await _withIncomingUploadLock(uploadId, () async {
        final previousLength = await chunkFile.exists()
            ? await chunkFile.length()
            : 0;
        final chunkLengths =
            _incomingChunkLengths.putIfAbsent(uploadId, () => {});
        final knownPreviousLength = chunkLengths[chunkIdx] ?? previousLength;
        final receivedNow = (_incomingBytesByUpload[uploadId] ?? 0) -
            knownPreviousLength + bytes.length;
        if (receivedNow > _maxUploadBytes ||
            (totalBytes > 0 && receivedNow > totalBytes)) {
          return null;
        }
        await chunkFile.writeAsBytes(bytes, flush: true);
        chunkLengths[chunkIdx] = bytes.length;
        _incomingUploadTouchedAt[uploadId] = DateTime.now();
        _incomingBytesByUpload[uploadId] = receivedNow;
        final watch = _incomingWatchByUpload.putIfAbsent(
          uploadId,
          () => Stopwatch()..start(),
        );
        final sec = max(watch.elapsedMilliseconds / 1000.0, 0.05);
        final speed = (receivedNow / (1024 * 1024)) / sec;
        return (receivedNow: receivedNow, speed: speed);
      });
      if (chunkProgress == null) {
        req.response.statusCode = HttpStatus.requestEntityTooLarge;
        req.response.write(jsonEncode({'ok': false, 'error': 'Upload exceeds declared size limit'}));
        await req.response.close();
        return;
      }
      final receivedNow = chunkProgress.receivedNow;
      final speed = chunkProgress.speed;

      _incomingProgressController.add(
        RealTransferProgress(
          transferId: uploadId,
          fileName: _sanitizeName(fileName),
          peerName: senderName,
          transferredBytes: totalBytes > 0
              ? min(receivedNow, totalBytes)
              : receivedNow,
          totalBytes: totalBytes > 0 ? totalBytes : receivedNow,
          speedMBps: speed,
          activeStreams: min(totalChunksHeader, min(int.tryParse(req.headers.value('x-turbo-parallel-streams') ?? '') ?? 20, 20)),
          isOutgoing: false,
          isEncrypted: req.headers.value('x-turbo-secure-version') == '1',
          completed: false,
        ),
      );

      req.response.statusCode = HttpStatus.ok;
      req.response.headers.contentType = ContentType.json;
      req.response.write(
        jsonEncode({'ok': true, 'chunk': chunkIdx, 'crc32': actualCrc}),
      );
      await req.response.close();
      return;
    }

    // 7. Streaming Atomic Commit (assembles chunks via stream -> zero OOM!)
    if (path == '/api/turbodrop/commit-upload' && req.method == 'POST') {
      final body = await utf8.decoder.bind(req).join();
      final decoded = jsonDecode(body) as Map<String, dynamic>;
      final uploadId = _sanitizeName((decoded['uploadId'] ?? '').toString());
      final rawFileName = (decoded['fileName'] ?? '').toString();
      final fileName = _sanitizeName(rawFileName);
      if (req.headers.value('x-turbo-secure-version') == '1' &&
          req.headers.value('x-turbo-upload-id') != uploadId) {
        req.response.statusCode = HttpStatus.badRequest;
        await req.response.close();
        return;
      }
      if (uploadId.isEmpty || uploadId.length > 96 ||
          !RegExp(r'^[a-zA-Z0-9_-]+$').hasMatch(uploadId) ||
          fileName.isEmpty || fileName.length > 240) {
        req.response.statusCode = HttpStatus.badRequest;
        req.response.write(jsonEncode({'ok': false, 'error': 'Invalid upload ID or filename'}));
        await req.response.close();
        return;
      }
      final senderName = (decoded['senderName'] ?? 'Nearby Device').toString();
      final vaultToVault = decoded['vaultToVault'] == true;
      final totalChunks = (decoded['totalChunks'] as num?)?.toInt() ?? 0;
      final expectedTotalBytes = (decoded['totalBytes'] as num?)?.toInt();
      final commitContext = [
        rawFileName,
        senderName,
        '$totalChunks',
        '${expectedTotalBytes ?? ''}',
        (decoded['expectedCrc32'] ?? '').toString().toUpperCase(),
        '${(decoded['parallelStreams'] as num?)?.toInt() ?? 0}',
        vaultToVault ? '1' : '0',
      ].join('|');
      if (req.headers.value('x-turbo-secure-version') == '1' &&
          req.headers.value('x-turbo-commit-context') != commitContext) {
        req.response.statusCode = HttpStatus.badRequest;
        await req.response.close();
        return;
      }
      if (totalChunks < 1 || totalChunks > _maxUploadChunks ||
          (expectedTotalBytes != null &&
              (expectedTotalBytes < 0 || expectedTotalBytes > _maxUploadBytes))) {
        req.response.statusCode = HttpStatus.badRequest;
        req.response.write(jsonEncode({'ok': false, 'error': 'Invalid commit size metadata'}));
        await req.response.close();
        return;
      }

      final dir = _storageDir();
      final receipt = await _readValidUploadReceipt(uploadId);
      final requestedCrc = (decoded['expectedCrc32'] ?? '').toString().toUpperCase();
      if (receipt != null &&
          receipt['originalName'] == fileName &&
          (expectedTotalBytes == null || receipt['sizeBytes'] == expectedTotalBytes) &&
          (requestedCrc.isEmpty || receipt['crc32'] == requestedCrc)) {
        final receiptSavedName = receipt['savedName'].toString();
        final receiptSavedPath =
            '${dir.path}${Platform.pathSeparator}$receiptSavedName';
        req.response.statusCode = HttpStatus.ok;
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode({
          'ok': true,
          'savedPath': receiptSavedPath,
          'fileName': receiptSavedName,
          'sizeBytes': receipt['sizeBytes'],
          'crc32': receipt['crc32'],
          'alreadyCommitted': true,
        }));
        await req.response.close();
        return;
      }
      final stageDir = Directory(
        '${dir.path}${Platform.pathSeparator}.td_stage_$uploadId',
      );
      if (!await stageDir.exists()) {
        req.response.statusCode = HttpStatus.badRequest;
        req.response.write(
          jsonEncode({'ok': false, 'error': 'Missing staged chunks'}),
        );
        await req.response.close();
        return;
      }

      final partFile = File(
        '${dir.path}${Platform.pathSeparator}.$uploadId.tdpart',
      );
      final sink = partFile.openWrite(mode: FileMode.write);
      var totalLen = 0;
      var crcState = 0;
      try {
        for (var i = 0; i < totalChunks; i++) {
          final cf = File(
            '${stageDir.path}${Platform.pathSeparator}chunk_${i.toString().padLeft(6, '0')}.part',
          );
          if (!await cf.exists()) {
            await sink.close();
            await partFile.delete();
            req.response.statusCode = HttpStatus.conflict;
            req.response.write(
              jsonEncode({'ok': false, 'error': 'Missing chunk $i'}),
            );
            await req.response.close();
            return;
          }
          await for (final buf in cf.openRead()) {
            crcState = Crc32.compute(buf, crcState);
            totalLen += buf.length;
            sink.add(buf);
          }
        }
        await sink.flush();
      } finally {
        await sink.close();
      }

      if (totalLen > _maxUploadBytes ||
          (expectedTotalBytes != null && totalLen != expectedTotalBytes)) {
        await partFile.delete();
        req.response.statusCode = HttpStatus.requestEntityTooLarge;
        req.response.write(jsonEncode({'ok': false, 'error': 'Upload exceeds 10 GiB limit'}));
        await req.response.close();
        return;
      }

      final fullCrc = crcState
          .toRadixString(16)
          .padLeft(8, '0')
          .toUpperCase();
      final expectedCrc = (decoded['expectedCrc32'] ?? '').toString().toUpperCase();
      if (expectedCrc.isNotEmpty && expectedCrc != fullCrc) {
        await partFile.delete();
        req.response.statusCode = HttpStatus.conflict;
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode({
          'ok': false,
          'error': 'Full-file CRC32 mismatch; staged chunks are retained for retry',
          'expectedCrc32': expectedCrc,
          'actualCrc32': fullCrc,
        }));
        await req.response.close();
        return;
      }

      final archiveValid = await ArchiveIntegrityValidator.verifyFileIntegrity(
        partFile,
        expectedSize: totalLen,
      );
      if (!archiveValid) {
        await partFile.delete();
        req.response.statusCode = HttpStatus.unprocessableEntity;
        req.response.write(
          jsonEncode({
            'ok': false,
            'error': 'Archive ZIP/APK structural integrity check failed',
          }),
        );
        await req.response.close();
        return;
      }

      final finalFile = await _availableDestinationFile(dir, fileName);
      // Commit the payload before publishing its durable success receipt. If
      // receipt persistence fails, roll the payload back and retain staged
      // chunks so the sender can safely retry without a false-success record.
      await partFile.rename(finalFile.path);
      try {
        await _writeUploadReceipt(
          uploadId: uploadId,
          originalName: fileName,
          savedName: finalFile.uri.pathSegments.last,
          sizeBytes: totalLen,
          crc32: fullCrc,
        );
      } catch (_) {
        try {
          if (await finalFile.exists()) await finalFile.delete();
        } catch (_) {}
        rethrow;
      }
      try {
        await stageDir.delete(recursive: true);
      } catch (_) {}

      _receivedCount++;

      final watch = _incomingWatchByUpload.remove(uploadId);
      _incomingBytesByUpload.remove(uploadId);
      _incomingChunkLengths.remove(uploadId);
      _incomingUploadLocks.remove(uploadId);
      _activeIncomingUploads.remove(uploadId);
      _incomingUploadTouchedAt.remove(uploadId);
      final wasEncrypted = _incomingSecureSessions.containsKey(uploadId);
      _incomingSecureSessions.remove(uploadId);
      final sec = max((watch?.elapsedMilliseconds ?? 100) / 1000.0, 0.05);
      final avgSpeed = (totalLen / (1024 * 1024)) / sec;

      _incomingProgressController.add(
        RealTransferProgress(
          transferId: uploadId,
          fileName: fileName,
          peerName: senderName,
          transferredBytes: totalLen,
          totalBytes: totalLen,
          speedMBps: avgSpeed,
          activeStreams: 0,
          isOutgoing: false,
          completed: true,
          isEncrypted: wasEncrypted,
        ),
      );

      _fileController.add(
        IncomingWebFile(
          fileName: finalFile.uri.pathSegments.last,
          sizeBytes: totalLen,
          savedPath: finalFile.path,
          checksumHex: fullCrc,
          senderName: senderName,
          vaultToVault: vaultToVault,
        ),
      );

      req.response.statusCode = HttpStatus.ok;
      req.response.headers.contentType = ContentType.json;
      req.response.write(
        jsonEncode({
          'ok': true,
          'savedPath': finalFile.path,
          'fileName': finalFile.uri.pathSegments.last,
          'sizeBytes': totalLen,
          'crc32': fullCrc,
        }),
      );
      await req.response.close();
      return;
    }

    req.response.statusCode = HttpStatus.notFound;
    await req.response.close();
  }

  /// Apple-style Mobile-First Bidirectional iPhone Safari & Web Bridge Portal:
  /// - Works directly inside iPhone Safari (ZERO App Store install, 0 MB 4G data!)
  /// - Authenticated by per-session cryptographic token (`TOKEN`)
  /// - Supports sending multiple iPhone Photos, 4K Videos, Audio & Files -> Android
  ///   (triggers Android's SHAREit-style Live Transfer Screen via `/session-start`!)
  /// - Supports downloading Android's shared files directly to iPhone Photos/Files!
  String _buildIphoneAndWebDropPortalHtml(String deviceName, String token) {
    final safeName = htmlEscape.convert(deviceName);
    final safeToken = htmlEscape.convert(token);
    return '''<!DOCTYPE html>
<html lang="ar" dir="rtl">
<head>
<meta charset="utf-8"/>
<meta name="viewport" content="width=device-width,initial-scale=1,maximum-scale=1,user-scalable=no"/>
<title>TurboDrop 🍎 iPhone ↔ Android</title>
<style>
  *{box-sizing:border-box;-webkit-tap-highlight-color:transparent}
  body{font-family:-apple-system,BlinkMacSystemFont,'Segoe UI',system-ui,sans-serif;background:#070B16;color:#F8FAFC;margin:0;padding:18px 14px 40px}
  .wrap{max-width:560px;margin:0 auto}
  .hero{background:linear-gradient(135deg,#0EA5E9 0%,#6366F1 55%,#A855F7 100%);border-radius:24px;padding:20px;margin-bottom:16px;box-shadow:0 12px 32px rgba(14,165,233,.28)}
  .hero h1{margin:0 0 6px;font-size:21px;font-weight:900}
  .hero p{margin:0;font-size:13px;opacity:.92;line-height:1.5}
  .badge{display:inline-block;background:rgba(255,255,255,.2);padding:4px 10px;border-radius:999px;font-size:11px;font-weight:800;margin-top:10px}
  .card{background:#11182C;border:1px solid #223055;border-radius:22px;padding:18px;margin-bottom:14px}
  .card h2{margin:0 0 8px;font-size:16px;font-weight:800;color:#38BDF8}
  .hint{margin:0 0 12px;font-size:12px;color:#94A3B8;line-height:1.5}
  .pick-btn{display:flex;align-items:center;justify-content:center;gap:8px;width:100%;padding:16px;border-radius:16px;border:none;background:linear-gradient(135deg,#00F0FF,#3B82F6);color:#040814;font-size:15px;font-weight:900;cursor:pointer}
  .sub-btn{width:100%;margin-top:10px;padding:12px;border-radius:14px;border:1px solid #38BDF8;background:rgba(56,189,248,.12);color:#38BDF8;font-size:13px;font-weight:800;cursor:pointer}
  input[type=file]{display:none}
  .bar-bg{height:10px;background:#070B16;border-radius:99px;overflow:hidden;margin:12px 0 6px}
  .bar{height:100%;width:0;background:linear-gradient(90deg,#00F0FF,#22C55E);transition:width .15s}
  .status{font-size:12.5px;font-weight:700;color:#38BDF8;min-height:18px}
  .file-row{display:flex;align-items:center;justify-content:space-between;gap:10px;padding:12px;background:#0B1222;border:1px solid #1E293B;border-radius:14px;margin-top:8px}
  .fname{font-size:13px;font-weight:800;word-break:break-all}
  .fmeta{font-size:11px;color:#94A3B8;margin-top:2px}
  .dl-btn{background:#22C55E;color:#04110A;border:none;border-radius:12px;padding:9px 14px;font-weight:900;font-size:12px;text-decoration:none;white-space:nowrap}
</style>
</head>
<body>
<div class="wrap">
  <div class="hero">
    <h1>⚡ TurboDrop • بوابة الآيفون 🍎</h1>
    <p>متصل محلياً بجهاز: <b>$safeName</b><br>نقل فائق السرعة بين iPhone و Android بدون إنترنت وبدون استهلاك باقة.</p>
    <span class="badge">🔒 جلسة مؤمّنة برمز مصادقة خاص • 0 MB Data</span>
  </div>

  <div class="card">
    <h2>📤 إرسال من الآيفون إلى الأندرويد</h2>
    <p class="hint">اختر صوراً، فيديوهات 4K، أو ملفات من مكتبة الصور أو تطبيق «الملفات» — ستظهر فوراً على شاشة النقل في الأندرويد!</p>
    <input type="file" id="iphonePicker" multiple accept="*/*" onchange="sendFromIphone(this.files)"/>
    <button class="pick-btn" onclick="document.getElementById('iphonePicker').click()">📷 اختر صور أو فيديوهات أو ملفات للإرسال</button>
    <div class="bar-bg"><div id="upBar" class="bar"></div></div>
    <div id="upStatus" class="status">جاهز لاستقبال ملفاتك من الآيفون...</div>
    <div id="upQueue"></div>
  </div>

  <div class="card">
    <h2>📥 استقبال ملفات من الأندرويد</h2>
    <p class="hint">أي ملفات حدّدها جهاز الأندرويد تظهر هنا تلقائياً — اضغط «حفظ» لتنزيلها مباشرة على الآيفون.</p>
    <div id="fileList">جاري تحميل القائمة...</div>
    <button class="sub-btn" onclick="loadFiles()">🔄 تحديث قائمة ملفات الأندرويد</button>
  </div>
</div>

<script>
const TOKEN = '$safeToken';
try{history.replaceState(null,'',location.pathname);}catch(_){}
const CHUNK_SIZE = 1024 * 1024;
const MAX_STREAMS = 20;
const CRC_TABLE = (()=>{const t=new Uint32Array(256);for(let i=0;i<256;i++){let c=i;for(let k=0;k<8;k++)c=(c&1)?(0xEDB88320^(c>>>1)):(c>>>1);t[i]=c>>>0;}return t;})();
function crc32Hex(u8){let c=0xFFFFFFFF;for(let i=0;i<u8.length;i++)c=CRC_TABLE[(c^u8[i])&0xFF]^(c>>>8);return((c^0xFFFFFFFF)>>>0).toString(16).padStart(8,'0').toUpperCase();}
async function fileCrc32(file){
  let c=0xFFFFFFFF;
  for(let offset=0;offset<file.size;offset+=CHUNK_SIZE){
    const bytes=new Uint8Array(await file.slice(offset,Math.min(file.size,offset+CHUNK_SIZE)).arrayBuffer());
    for(let i=0;i<bytes.length;i++)c=CRC_TABLE[(c^bytes[i])&0xFF]^(c>>>8);
  }
  return ((c^0xFFFFFFFF)>>>0).toString(16).padStart(8,'0').toUpperCase();
}
function safeFileName(v){return String(v).replace(/[^a-zA-Z0-9._\u0600-\u06FF -]/g,'_').replace(/^[.]+/,'').trim();}
function fmt(b){if(b<1024)return b+' B';if(b<1048576)return (b/1024).toFixed(1)+' KB';return (b/1048576).toFixed(2)+' MB';}
function escapeHtml(v){return String(v).replace(/[&<>"']/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));}
function updateUploadProgress(fi,files,totalBatchBytes,sentBatchBytes){
  const pct=totalBatchBytes>0?Math.min(100,Math.round((sentBatchBytes/totalBatchBytes)*100)):100;
  document.getElementById('upBar').style.width=pct+'%';
  document.getElementById('upStatus').textContent='⚡ '+MAX_STREAMS+' مسار نقل متوازي: '+(fi+1)+'/'+files.length+' • '+pct+'%';
}
async function sendFromIphone(fileList){
  const files=Array.from(fileList||[]);
  if(!files.length)return;
  let sessionId='';
  try{sessionId=sessionStorage.getItem('td_ios_session')||'';}catch(_){}
  if(!sessionId){sessionId='ios_'+Date.now();try{sessionStorage.setItem('td_ios_session',sessionId);}catch(_){}}
  const totalBatchBytes=files.reduce((sum,f)=>sum+f.size,0);
  let sentBatchBytes=0;
  let anyFileFailed=false;

  try{
    await fetch('/api/turbodrop/session-start',{
      method:'POST',
      headers:{'Content-Type':'application/json','X-Turbo-Token':TOKEN},
      body:JSON.stringify({sessionId:sessionId,senderName:'🍎 iPhone Safari',files:files.map(f=>({name:f.name,sizeBytes:f.size,category:'iPhone'}))})
    });
  }catch(_){}

  const qEl=document.getElementById('upQueue');
  qEl.innerHTML=files.map((f,idx)=>'<div class="file-row"><div><div class="fname">'+escapeHtml(f.name)+'</div><div class="fmeta" id="st_'+idx+'">⏳ '+fmt(f.size)+'</div></div></div>').join('');

  for(let fi=0;fi<files.length;fi++){
    const file=files[fi];
    const totalChunks=Math.max(1,Math.ceil(file.size/CHUNK_SIZE));
    const uploadId='ios_'+sessionId.replace(/[^a-zA-Z0-9_-]/g,'_')+'_'+fi;
    const statusEl=document.getElementById('st_'+fi);
    statusEl.textContent='🔎 فحص الملف واستعادة الشرائح المحفوظة...';
    try{
      const expectedCrc32=await fileCrc32(file);
      const statusUrl='/api/turbodrop/upload-status?'+new URLSearchParams({
        uploadId:uploadId,totalBytes:String(file.size),totalChunks:String(totalChunks),chunkSize:String(CHUNK_SIZE)
      }).toString();
      const sr=await fetch(statusUrl,{headers:{'X-Turbo-Token':TOKEN}});
      if(!sr.ok)throw new Error('تعذر استعادة حالة النقل ('+sr.status+')');
      const statusJson=await sr.json();
      if(statusJson.completed===true && statusJson.fileName===safeFileName(file.name) &&
         Number(statusJson.sizeBytes)===file.size &&
         String(statusJson.crc32||'').toUpperCase()===expectedCrc32){
        statusEl.textContent='✅ الملف مكتمل بالفعل وتم التحقق منه ('+fmt(file.size)+')';
        continue;
      }
      const received=statusJson.chunks||{};
      statusEl.textContent='⚡ إرسال '+totalChunks+' شريحة عبر '+MAX_STREAMS+' مساراً...';

      for(let base=0;base<totalChunks;base+=MAX_STREAMS){
        const jobs=[];
        const count=Math.min(MAX_STREAMS,totalChunks-base);
        for(let k=0;k<count;k++){
          const ci=base+k;
          jobs.push((async()=>{
            const slice=new Uint8Array(await file.slice(ci*CHUNK_SIZE,Math.min(file.size,(ci+1)*CHUNK_SIZE)).arrayBuffer());
            const crc=crc32Hex(slice);
            if(String(received[String(ci)]||'').toUpperCase()===crc){
              sentBatchBytes+=slice.length;
              updateUploadProgress(fi,files,totalBatchBytes,sentBatchBytes);
              return;
            }
            let ok=false;
            let lastError='';
            for(let attempt=1;attempt<=15;attempt++){
              try{
                const r=await fetch('/api/turbodrop/upload-chunk?uploadId='+encodeURIComponent(uploadId)+'&chunk='+ci+'&crc32='+crc,{
                  method:'POST',
                  headers:{
                    'X-Turbo-Token':TOKEN,
                    'X-Turbo-Upload-Id':uploadId,
                    'X-Turbo-Chunk-Index':String(ci),
                    'X-Turbo-Total-Chunks':String(totalChunks),
                    'X-Turbo-Total-Bytes':String(file.size),
                    'X-Turbo-Parallel-Streams':String(MAX_STREAMS),
                    'X-Turbo-File-Name':encodeURIComponent(file.name),
                    'X-Turbo-Sender-Name':encodeURIComponent('🍎 iPhone'),
                    'X-Chunk-CRC32':crc
                  },
                  body:slice
                });
                if(r.ok){ok=true;break;}
                lastError='HTTP '+r.status;
              }catch(e){lastError=String(e);}
              await new Promise(res=>setTimeout(res,Math.min(8000,250*Math.pow(2,Math.min(attempt-1,5)))));
            }
            if(!ok)throw new Error('فشل إرسال الشريحة '+(ci+1)+': '+lastError);
            sentBatchBytes+=slice.length;
            updateUploadProgress(fi,files,totalBatchBytes,sentBatchBytes);
          })());
        }
        const results=await Promise.allSettled(jobs);
        const failed=results.find(x=>x.status==='rejected');
        if(failed)throw failed.reason||new Error('فشل جزء من النقل');
      }

      const cr=await fetch('/api/turbodrop/commit-upload',{
        method:'POST',
        headers:{'Content-Type':'application/json','X-Turbo-Token':TOKEN},
        body:JSON.stringify({
          uploadId:uploadId,fileName:file.name,senderName:'🍎 iPhone',
          totalChunks:totalChunks,totalBytes:file.size,
          expectedCrc32:expectedCrc32,parallelStreams:MAX_STREAMS
        })
      });
      const cj=await cr.json();
      if(!cr.ok||cj.ok!==true)throw new Error(cj.error||'فشل التحقق النهائي من الملف');
      statusEl.textContent='✅ تم النقل والتحقق من الملف ('+fmt(file.size)+')';
    }catch(e){
      anyFileFailed=true;
      statusEl.textContent='⏸️ '+escapeHtml(e&&e.message?e.message:String(e))+' — الشرائح السليمة محفوظة لإعادة المحاولة';
    }
  }
  document.getElementById('upStatus').textContent=anyFileFailed
    ?'⚠️ توجد ملفات غير مكتملة. أعد اختيار الملفات في نفس تبويب Safari لاستكمال الشرائح المحفوظة.'
    :'✅ اكتمل نقل جميع الملفات مع التحقق من سلامتها.';
}

async function downloadSharedFile(name){
  const grantResponse=await fetch('/api/turbodrop/download-ticket',{
    method:'POST',
    headers:{'Content-Type':'application/json','X-Turbo-Token':TOKEN},
    body:JSON.stringify({name:name})
  });
  if(!grantResponse.ok)throw new Error('تعذر إنشاء رابط تنزيل آمن');
  const grant=await grantResponse.json();
  if(!grant.url)throw new Error('رابط التنزيل غير صالح');
  const anchor=document.createElement('a');
  anchor.href=grant.url;
  anchor.download=name;
  document.body.appendChild(anchor);
  anchor.click();
  anchor.remove();
}
async function loadFiles(){
  const el = document.getElementById('fileList');
  try{
    const r = await fetch('/api/turbodrop/files',{headers:{'X-Turbo-Token':TOKEN}});
    const d = await r.json();
    if(!d.files || !d.files.length){
      el.innerHTML = '<p class="hint">لا توجد ملفات محددة للإرسال من الأندرويد حالياً — اختر ملفات من الأندرويد ثم اضغط تحديث.</p>';
      return;
    }
    el.innerHTML = d.files.map(f=>'<div class="file-row"><div><div class="fname">'+escapeHtml(f.name)+'</div><div class="fmeta">'+fmt(f.sizeBytes)+'</div></div><button class="dl-btn" type="button" data-download-name="'+escapeHtml(f.name)+'">حفظ ⬇️</button></div>').join('');
    el.querySelectorAll('[data-download-name]').forEach(button=>{
      button.addEventListener('click',async()=>{
        button.disabled=true;
        try{await downloadSharedFile(button.getAttribute('data-download-name')||'');}
        catch(_){button.textContent='فشل التنزيل';}
        finally{button.disabled=false;}
      });
    });
  }catch(e){
    el.innerHTML = '<p class="hint">⚠️ تعذّر الاتصال — تأكد من اتصالك بنفس الهوتسبوت أو الواي فاي.</p>';
  }
}
loadFiles();
setInterval(loadFiles, 5000);
</script>
</body>
</html>''';
  }

  @override
  Future<void> dispose() async {
    _beaconTimer?.cancel();
    if (Platform.isAndroid) {
      await NativePlatformBridge.setTransferForegroundService(enabled: false);
    }
    await _server?.close(force: true);
    _udpSocket?.close();
    await _peerController.close();
    await _fileController.close();
    await _incomingProgressController.close();
    await _sessionController.close();
  }
}
