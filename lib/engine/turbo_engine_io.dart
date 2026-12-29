import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

import '../core/models.dart';
import '../core/pairing_address.dart';
import 'resilient_download_manager.dart';
import 'request_rate_limiter.dart';
import 'multi_recipient_scheduler.dart';
import 'pairing_crypto.dart';
import 'pairing_ticket.dart';
import 'local_network_policy.dart';
import 'receiver_transfer_policy.dart';
import 'small_file_batch.dart';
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
  final PairingTicketAuthority _pairingTicketAuthority =
      PairingTicketAuthority();
  final SlidingWindowRateLimiter _requestRateLimiter = SlidingWindowRateLimiter(
    maxRequests: 1200,
    window: Duration(seconds: 10),
  );
  // TD-008: unauthenticated surfaces get their own tight per-peer limits
  // so discovery/redeem cannot be used for LAN flooding or ticket guessing.
  final SlidingWindowRateLimiter _discoveryRateLimiter =
      SlidingWindowRateLimiter(maxRequests: 60, window: Duration(seconds: 10));
  // Headroom for idempotent claim retries while hotspot routing settles
  // (plus the confirm call); still far too tight for ticket guessing
  // against a 256-bit ticket.
  final SlidingWindowRateLimiter _redeemRateLimiter = SlidingWindowRateLimiter(
    maxRequests: 30,
    window: Duration(minutes: 1),
  );
  // TD-008: UDP discovery is unauthenticated, so announcements and QoS
  // replies are bounded per sender to limit LAN flooding/reflection.
  final SlidingWindowRateLimiter _udpRateLimiter = SlidingWindowRateLimiter(
    maxRequests: 60,
    window: Duration(seconds: 10),
  );
  final Set<String> _pausedTransfers = {};
  final Set<String> _cancelledTransfers = {};
  // Sender-side pull progress: unique chunks served per download id, so
  // the sender panel shows real per-file progress while the receiver
  // pulls (previously the sender saw nothing at all in this direction).
  final Map<String, Set<int>> _servedDownloadChunks = {};
  final Map<String, int> _servedDownloadBytes = {};
  final Map<String, Stopwatch> _servedDownloadWatch = {};
  final Map<String, double> _servedDownloadSpeed = {};
  final Map<String, int> _servedDownloadLastBytes = {};
  final Map<String, int> _servedDownloadLastMs = {};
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
  String _localIp = '';
  List<String> _allLocalIps = [];
  int _receivedCount = 0;
  bool _readyToReceive = false;
  late String _sessionToken = _generateSecureToken();

  final Map<String, String> _sharedSendFiles = {};
  final Map<String, int> _incomingBytesByUpload = {};
  final Map<String, Stopwatch> _incomingWatchByUpload = {};
  final Map<String, Map<int, int>> _incomingChunkLengths = {};
  final Set<String> _activeIncomingUploads = {};
  final Map<String, DateTime> _incomingUploadTouchedAt = {};
  final Map<String, Future<void>> _incomingUploadLocks = {};
  // TD-001 (browser path): per-server-start secret embedded only in the
  // authenticated portal HTML. The browser uses it as the HMAC key that
  // authenticates the X25519 handshake transcript (mirroring how native
  // peers use the session token, which the browser never sees). It is
  // never sent back; only HMAC proofs are. Rotated with the session token.
  List<int> _webCryptoSecret = const [];
  // Serializes destination-name claim + rename across different uploads so
  // two same-named files can never pick the same path and overwrite (TD-015).
  final Map<String, Future<void>> _destinationCommitLocks = {};
  final Map<
    String,
    ({
      SecretKey key,
      TurboChunkCipher cipher,
      DateTime expiresAt,
      Map<String, int> nonceChunks,
    })
  >
  _incomingSecureSessions = {};
  // T4: parallel batch requests of one session share one active-upload
  // slot; refcounted so the slot frees only after the last batch lands.
  final Map<String, int> _activeBatchUploadRefs = {};
  final Map<String, int> _requestCountsByPath = {};
  // No download-ticket map: TD-001 removed the ticket bearer path, so
  // there is no grant state to keep (see _isAuthorized).

  /// Acquires a keyed async mutex and returns its release callback. The
  /// queue entry is only removed by its owner, so a finishing holder can
  /// never detach waiters that already chained onto its future.
  Future<void Function()> _acquireKeyedLock(
    Map<String, Future<void>> locks,
    String key,
  ) async {
    final previous = locks[key] ?? Future<void>.value();
    final release = Completer<void>();
    final queued = previous.then((_) => release.future);
    locks[key] = queued;
    await previous;
    var released = false;
    return () {
      if (released) return;
      released = true;
      release.complete();
      if (identical(locks[key], queued)) {
        locks.remove(key);
      }
    };
  }

  Future<T> _withKeyedLock<T>(
    Map<String, Future<void>> locks,
    String key,
    Future<T> Function() action,
  ) async {
    final release = await _acquireKeyedLock(locks, key);
    try {
      return await action();
    } finally {
      release();
    }
  }

  Future<T> _withIncomingUploadLock<T>(
    String uploadId,
    Future<T> Function() action,
  ) => _withKeyedLock(_incomingUploadLocks, uploadId, action);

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

  void _rotateWebCryptoSecret() {
    _webCryptoSecret = List<int>.generate(32, (_) => _secureRng.nextInt(256));
  }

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

    // Safari redeems a one-use QR ticket and receives an HttpOnly same-origin
    // cookie. The ticket is removed from the address bar by the portal script.
    if (req.uri.path == '/ios' && req.method == 'GET') {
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
    // No download-ticket bearer path: browser downloads are encrypted
    // chunk fetches authorized by the portal cookie (TD-001 fail-closed).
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
  Map<String, int> get debugRequestCounts =>
      Map<String, int>.unmodifiable(_requestCountsByPath);

  int _webLaneLimit = 20;

  @override
  void setWebLaneLimit(int lanes) {
    _webLaneLimit = lanes.clamp(1, 20);
  }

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

  @override
  void cancelTransfer(String transferId) {
    _cancelledTransfers.add(transferId);
    _pausedTransfers.remove(transferId);
    _activeDownloadManagers[transferId]?.cancel(transferId);
  }

  Future<void> _waitWhilePaused(
    String transferId,
    void Function() onPausedTick,
  ) async {
    var notified = false;
    while (_pausedTransfers.contains(transferId) &&
        !_cancelledTransfers.contains(transferId)) {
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
    setWebLaneLimit(speedProfile.maxStreams);
    await _cleanupStaleStageDirectories();
    await _refreshLocalIps();

    // Listen on all IPv4 interfaces so every advertised LAN/hotspot
    // candidate can actually reach this server (binding only the first
    // candidate made the fallback candidates dead addresses). Incoming
    // requests are source-filtered to RFC1918 peers (plus loopback for
    // local tests) in _handleRequestInner, so a cellular/public source
    // cannot redeem a ticket or reach transfer routes.
    final bindAddress = InternetAddress.anyIPv4;
    if (_server == null) {
      _sessionToken = _generateSecureToken();
      _rotateWebCryptoSecret();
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

    final pairingTicket = _pairingTicketAuthority.issueBootstrap();
    return WebDropStatus(
      isRunning: true,
      url: _localIp.isEmpty
          ? ''
          : 'http://$_localIp:$_port/ios?ticket=${Uri.encodeQueryComponent(pairingTicket)}',
      localIp: _localIp,
      localIps: List.unmodifiable(_allLocalIps),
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
          if (PairingAddress.isAdvertisablePeerAddress(addr.address)) {
            found.add(addr.address);
          }
        }
      }
    } catch (_) {}
    // Only RFC1918 LAN/hotspot addresses may be advertised to another
    // device. If none exists yet (Wi-Fi/hotspot still coming up), advertise
    // nothing instead of falling back to 127.0.0.1: on the scanning phone
    // loopback is itself, so a QR carrying it can never authenticate.
    final advertisable = PairingAddress.rankedCandidates(
      found,
      hotspot: found.any(PairingAddress.hotspotGateways.contains),
      maxCandidates: 4,
    );
    // A non-gateway address inside a SoftAP subnet means this device is a
    // hotspot client; keep it as a later candidate, never ahead of a real
    // LAN address or the gateway itself.
    bool isHotspotClient(String ip) =>
        (ip.startsWith('192.168.43.') ||
            ip.startsWith('192.168.49.') ||
            ip.startsWith('192.168.137.')) &&
        !PairingAddress.hotspotGateways.contains(ip);
    advertisable.sort((a, b) {
      final clientOrder = (isHotspotClient(a) ? 1 : 0).compareTo(
        isHotspotClient(b) ? 1 : 0,
      );
      return clientOrder;
    });
    _allLocalIps = advertisable;
    _localIp = advertisable.isEmpty ? '' : advertisable.first;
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
      _udpSocket!.listen(
        (event) {
          if (event == RawSocketEvent.read) {
            final dg = _udpSocket?.receive();
            if (dg == null) return;
            final senderIp = dg.address.address;
            // TD-008: bound unauthenticated datagrams before parsing, and
            // rate-limit per sender so spoofed sources cannot turn discovery
            // or QoS replies into an unbounded LAN reflector.
            if (dg.data.length > 2048 || !_udpRateLimiter.allow(senderIp)) {
              return;
            }
            try {
              final decoded = jsonDecode(utf8.decode(dg.data));
              if (decoded is Map<String, dynamic>) {
                final qosNonce = decoded['qosProbe'];
                if (qosNonce is String &&
                    qosNonce.isNotEmpty &&
                    qosNonce.length <= 96) {
                  _udpSocket?.send(
                    utf8.encode(jsonEncode({'qosProbeReply': qosNonce})),
                    dg.address,
                    dg.port,
                  );
                  return;
                }
                if (!PairingAddress.isAdvertisablePeerAddress(senderIp) ||
                    _allLocalIps.contains(senderIp) ||
                    senderIp == _localIp) {
                  return;
                }
                final rawAlias =
                    (decoded['alias'] ??
                            decoded['deviceName'] ??
                            'TurboDrop Peer')
                        .toString();
                final alias = rawAlias.length > 128
                    ? rawAlias.substring(0, 128)
                    : rawAlias;
                final ready = decoded['readyToReceive'] == true;
                final protocol = ready
                    ? 'TurboDrop • مستعد للاستقبال ✅'
                    : (decoded['protocol']?.toString() ??
                          (decoded.containsKey('fingerprint')
                              ? 'LocalSend v2'
                              : 'TurboDrop LAN'));
                final announcedPort = decoded['port'];
                final port =
                    announcedPort is int &&
                        announcedPort >= 1 &&
                        announcedPort <= 65535
                    ? announcedPort
                    : 53318;
                _peerController.add(
                  PeerDevice(
                    id: 'lan_$senderIp:$port',
                    name: alias,
                    platform: _guessPlatform(
                      (decoded['deviceModel']?.toString() ?? '').length > 128
                          ? decoded['deviceModel'].toString().substring(0, 128)
                          : decoded['deviceModel']?.toString() ?? '',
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
        },
        onError: (_) {
          // Discovery is best-effort: restricted networks can reject UDP
          // broadcast sends asynchronously; that must never crash the
          // HTTP transfer server that shares this engine.
        },
      );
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
      'maxStreams': _webLaneLimit,
      'maxParallelStreams': _webLaneLimit,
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
    final localIps = <String>{..._allLocalIps, _localIp};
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

  String _generateClaimId() => List.generate(
    16,
    (_) => _secureRng.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ).join();

  @override
  Future<String?> redeemPairingTicket(
    String ip, {
    int port = 53318,
    required String ticket,
    String claimId = '',
  }) async {
    final result = await redeemPairingTicketDetailed(
      ip,
      port: port,
      ticket: ticket,
      claimId: claimId.isEmpty ? _generateClaimId() : claimId,
    );
    return result.sessionToken;
  }

  @override
  Future<PairingRedeemResult> redeemPairingTicketDetailed(
    String ip, {
    int port = 53318,
    required String ticket,
    required String claimId,
  }) async {
    final cleanIp = ip.trim();
    if (!LocalNetworkPolicy.isLocalTransferAddress(cleanIp) ||
        ticket.length < 32 ||
        ticket.length > 128 ||
        !RegExp(r'^[A-Za-z0-9_-]{16,128}$').hasMatch(claimId)) {
      return const PairingRedeemResult(failure: PairingRedeemFailure.invalid);
    }
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 3);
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
          .timeout(const Duration(seconds: 4));
      request.headers.contentType = ContentType.json;
      request.write(jsonEncode({'ticket': ticket, 'claim': claimId}));
      final response = await request.close().timeout(
        const Duration(seconds: 4),
      );
      final body = await utf8.decoder.bind(response).join();
      if (response.statusCode == HttpStatus.gone) {
        // The peer answered definitively: expired, claimed by another
        // device, or already confirmed. Retrying this ticket is futile.
        return const PairingRedeemResult(
          failure: PairingRedeemFailure.ticketRejected,
        );
      }
      if (response.statusCode == HttpStatus.tooManyRequests) {
        return const PairingRedeemResult(
          failure: PairingRedeemFailure.rateLimited,
        );
      }
      if (response.statusCode != HttpStatus.ok || body.length > 2048) {
        return const PairingRedeemResult(
          failure: PairingRedeemFailure.unreachable,
        );
      }
      final decoded = jsonDecode(body);
      if (decoded is! Map<String, dynamic> || decoded['ok'] != true) {
        return const PairingRedeemResult(
          failure: PairingRedeemFailure.unreachable,
        );
      }
      final token = (decoded['sessionToken'] ?? '').toString();
      if (!RegExp(r'^[a-fA-F0-9]{32,}$').hasMatch(token)) {
        return const PairingRedeemResult(
          failure: PairingRedeemFailure.unreachable,
        );
      }
      return PairingRedeemResult(sessionToken: token);
    } catch (_) {
      // Connection refused/timeout/lost response while hotspot routing
      // settles. The ticket was claimed at most by this same claim id,
      // so the caller may retry idempotently.
      return const PairingRedeemResult(
        failure: PairingRedeemFailure.unreachable,
      );
    } finally {
      client.close(force: true);
    }
  }

  @override
  Future<bool> confirmPairingTicket(
    String ip, {
    int port = 53318,
    required String ticket,
    required String claimId,
  }) async {
    final cleanIp = ip.trim();
    if (!LocalNetworkPolicy.isLocalTransferAddress(cleanIp) ||
        ticket.length < 32 ||
        ticket.length > 128 ||
        !RegExp(r'^[A-Za-z0-9_-]{16,128}$').hasMatch(claimId)) {
      return false;
    }
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 3);
    try {
      final request = await client
          .postUrl(
            Uri(
              scheme: 'http',
              host: cleanIp,
              port: port,
              path: '/api/turbodrop/pairing/confirm',
            ),
          )
          .timeout(const Duration(seconds: 4));
      request.headers.contentType = ContentType.json;
      request.write(jsonEncode({'ticket': ticket, 'claim': claimId}));
      final response = await request.close().timeout(
        const Duration(seconds: 4),
      );
      final body = await utf8.decoder.bind(response).join();
      if (response.statusCode != HttpStatus.ok || body.length > 2048) {
        return false;
      }
      final decoded = jsonDecode(body);
      return decoded is Map<String, dynamic> && decoded['ok'] == true;
    } catch (_) {
      return false;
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

    final client = HttpClient()..connectionTimeout = const Duration(seconds: 2);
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
        authReq.headers.set(
          'X-Turbo-Pairing-Proof',
          await _createPairingProof(
            knownToken,
            'TurboDrop/v1/pairing/GET/${authReq.uri.path}/probe',
          ),
        );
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
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 6);
    try {
      final uri = Uri.parse(
        'http://${peer.ip}:${peer.port}/api/turbodrop/session-start',
      );
      final req = await client.postUrl(uri);
      req.headers.set('X-Turbo-Pairing-Context', sessionId);
      req.headers.set(
        'X-Turbo-Pairing-Proof',
        await _createPairingProof(
          peer.sessionToken,
          'TurboDrop/v1/pairing/POST/${uri.path}/$sessionId',
        ),
      );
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

  /// X25519 ephemeral session negotiation shared by the legacy per-file
  /// sender and the T4 batch sender. [sessionId] is the uploadId for a
  /// single file or the batchId for a whole small-file session; the
  /// receiver keys the derived session key by the same id. Throws on any
  /// negotiation or peer-proof failure (fail closed, never plaintext).
  Future<({SecretKey key, TurboChunkCipher cipher})> _establishSecureSession({
    required HttpClient client,
    required PeerDevice peer,
    required String sessionId,
  }) async {
    // v3 offers ChaCha20-Poly1305 first (several times faster than the
    // pure-Dart AES-GCM path on phones) and AES-256-GCM second. The offer
    // and the server's selection are both inside the HMAC-authenticated
    // transcripts, so neither can be altered in transit. An older peer
    // rejects the v3 proof; only then do we retry the exact v1 AES
    // handshake. Both ciphers are AEAD with the same key/nonce/tag sizes,
    // so the fallback can cost speed but never confidentiality/integrity,
    // and plaintext is never an option.
    for (final offerFastCipher in const [true, false]) {
      final localEphemeral = await TurboDropPairingCrypto.createEphemeralKey();
      final clientNonce = List<int>.generate(
        32,
        (_) => _secureRng.nextInt(256),
      );
      final clientPublicKeyB64 = base64Url.encode(localEphemeral.publicKey);
      final clientNonceB64 = base64Url.encode(clientNonce);
      const offers = 'chacha20-poly1305,aes-256-gcm';
      final clientTranscript = offerFastCipher
          ? 'TurboDrop/v3/handshake/client/$sessionId/$clientPublicKeyB64/$clientNonceB64/$offers'
          : 'TurboDrop/v1/handshake/client/$sessionId/$clientPublicKeyB64/$clientNonceB64';
      final clientProof = await _createPairingProof(
        peer.sessionToken,
        clientTranscript,
      );
      final request = await client.postUrl(
        Uri.parse(
          'http://${peer.ip}:${peer.port}/api/turbodrop/secure-session',
        ),
      );
      request.headers.contentType = ContentType.json;
      request.write(
        jsonEncode({
          'uploadId': sessionId,
          'publicKey': clientPublicKeyB64,
          'clientNonce': clientNonceB64,
          'proof': clientProof,
          if (offerFastCipher) 'cipherOffers': offers.split(','),
        }),
      );
      final response = await request.close().timeout(
        const Duration(seconds: 12),
      );
      final body = await utf8.decoder.bind(response).join();
      if (response.statusCode != HttpStatus.ok) {
        if (offerFastCipher &&
            (response.statusCode == HttpStatus.badRequest ||
                response.statusCode == HttpStatus.unauthorized ||
                response.statusCode == HttpStatus.upgradeRequired)) {
          continue;
        }
        throw HttpException(
          'Secure transfer negotiation failed: HTTP ${response.statusCode}',
        );
      }
      final decoded = jsonDecode(body) as Map<String, dynamic>;
      final expectedVersion = offerFastCipher ? 3 : 1;
      if (decoded['version'] != expectedVersion) {
        throw const FormatException(
          'Unsupported secure transfer protocol version.',
        );
      }
      final cipher = offerFastCipher
          ? TurboChunkCipher.fromWireName((decoded['cipher'] ?? '').toString())
          : TurboChunkCipher.aes256Gcm;
      if (cipher == null) {
        throw const FormatException('Peer selected an unknown chunk cipher.');
      }
      final serverPublicKeyB64 = (decoded['publicKey'] ?? '').toString();
      final saltB64 = (decoded['salt'] ?? '').toString();
      final serverTranscript = offerFastCipher
          ? 'TurboDrop/v3/handshake/server/$sessionId/$clientPublicKeyB64/$serverPublicKeyB64/$saltB64/$clientNonceB64/$offers/${cipher.wireName}'
          : 'TurboDrop/v1/handshake/server/$sessionId/$clientPublicKeyB64/$serverPublicKeyB64/$saltB64/$clientNonceB64';
      final expectedServerProof = await _createPairingProof(
        peer.sessionToken,
        serverTranscript,
      );
      if (!_constantTimeEquals(
        expectedServerProof,
        (decoded['serverProof'] ?? '').toString(),
      )) {
        throw const FormatException('Secure peer identity proof failed.');
      }
      final key = await localEphemeral.derivePeerSessionKey(
        remotePublicKey: base64Url.decode(serverPublicKeyB64),
        salt: base64Url.decode(saltB64),
        sessionContext: sessionId,
      );
      return (key: key, cipher: cipher);
    }
    throw const HttpException('Secure transfer negotiation failed.');
  }

  /// Sends file bytes over up to 20 concurrent application-level HTTP
  /// requests ("lanes" — not independent Wi-Fi radio channels). Upload IDs are stable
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
        errorMessage:
            'TurboDrop local-only mode refused a non-local network address.',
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
    final uploadId =
        transferIdOverride ??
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
      final secureSession = await _establishSecureSession(
        client: client,
        peer: peer,
        sessionId: uploadId,
      );
      final sessionKey = secureSession.key;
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
      statusReq.headers.set(
        'X-Turbo-Session-Proof',
        await _createSecureRequestProof(
          sessionKey,
          'GET',
          statusUri.path,
          uploadId,
          statusDetail,
        ),
      );
      final statusRes = await statusReq.close().timeout(
        const Duration(seconds: 12),
      );
      final statusBody = await utf8.decoder.bind(statusRes).join();
      final receivedChecksums = <String, String>{};
      if (statusRes.statusCode == HttpStatus.ok) {
        final statusJson = jsonDecode(statusBody) as Map<String, dynamic>;
        if (statusJson['completed'] == true &&
            (statusJson['crc32'] ?? '').toString().toUpperCase() ==
                expectedFileCrc) {
          onProgress?.call(
            RealTransferProgress(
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
            ),
          );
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
            receivedChecksums[entry.key.toString()] = entry.value
                .toString()
                .toUpperCase();
          }
        }
      } else if (statusRes.statusCode != HttpStatus.notFound) {
        throw HttpException(
          'Could not resume upload: HTTP ${statusRes.statusCode}',
        );
      }

      // Work-stealing lanes: each worker pulls the next chunk as soon as
      // it finishes, instead of waiting at a batch barrier for the
      // slowest chunk. On a lossy hotspot one slow lane no longer idles
      // every other lane, and pause/cancel are honoured per chunk.
      var nextChunkIndex = 0;
      var activeWorkers = 0;
      var lastProgressBytes = 0;
      var lastProgressMs = sw.elapsedMilliseconds;
      var rollingSpeedMBps = 0.0;

      void emitChunkProgress() {
        final nowMs = sw.elapsedMilliseconds;
        final deltaBytes = sentBytes - lastProgressBytes;
        final deltaMs = nowMs - lastProgressMs;
        if (deltaBytes > 0 && deltaMs >= 120) {
          final instant = (deltaBytes / (1024 * 1024)) / (deltaMs / 1000.0);
          rollingSpeedMBps = rollingSpeedMBps <= 0
              ? instant
              : rollingSpeedMBps * 0.55 + instant * 0.45;
          lastProgressBytes = sentBytes;
          lastProgressMs = nowMs;
        }
        onProgress?.call(
          RealTransferProgress(
            transferId: uploadId,
            fileName: fileName,
            peerName: peer.name,
            peerId: peer.id,
            transferredBytes: min(sentBytes, totalBytes),
            totalBytes: totalBytes,
            speedMBps: rollingSpeedMBps,
            activeStreams: activeWorkers,
            isOutgoing: true,
            isEncrypted: secureSessionEstablished,
            completed: false,
          ),
        );
      }

      Future<void> laneWorker(int laneIndex) async {
        while (true) {
          if (_cancelledTransfers.contains(uploadId)) {
            throw const HttpException('Transfer cancelled by user.');
          }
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
          if (_cancelledTransfers.contains(uploadId)) {
            throw const HttpException('Transfer cancelled by user.');
          }
          final chunkIdx = nextChunkIndex++;
          if (chunkIdx >= totalChunks) return;
          activeWorkers++;
          try {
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
              emitChunkProgress();
              continue;
            }
            final encryptedChunk = await TurboDropPairingCrypto.encryptChunk(
              sessionKey: sessionKey,
              plaintext: slice,
              transferId: uploadId,
              chunkIndex: chunkIdx,
              cipher: secureSession.cipher,
            );
            final wireBytes = Uint8List.fromList([
              ...encryptedChunk.nonce,
              ...encryptedChunk.mac,
              ...encryptedChunk.cipherText,
            ]);

            Future<void> executeChunk() async {
              var uploaded = false;
              Object? lastErr;

              for (var attempt = 1; attempt <= 15; attempt++) {
                if (_cancelledTransfers.contains(uploadId)) {
                  throw const HttpException('Transfer cancelled by user.');
                }
                try {
                  final uri = Uri.parse(
                    'http://${peer.ip}:${peer.port}/api/turbodrop/upload-chunk'
                    '?uploadId=$uploadId&chunk=$chunkIdx&crc32=$crc',
                  );
                  final req = await laneClients[laneIndex].postUrl(uri);
                  req.headers.set('X-Turbo-Upload-Id', uploadId);
                  req.headers.set('X-Turbo-Chunk-Index', '$chunkIdx');
                  req.headers.set('X-Turbo-Total-Chunks', '$totalChunks');
                  req.headers.set('X-Turbo-Total-Bytes', '$totalBytes');
                  req.headers.set('X-Turbo-Chunk-Size', '$chunkSize');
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
                  req.headers.set(
                    'X-Turbo-Session-Proof',
                    await _createSecureRequestProof(
                      sessionKey,
                      'POST',
                      '/api/turbodrop/upload-chunk',
                      uploadId,
                      chunkProofDetail,
                    ),
                  );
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
                  if (_cancelledTransfers.contains(uploadId)) rethrow;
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
              emitChunkProgress();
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
          } finally {
            activeWorkers--;
          }
        }
      }

      await Future.wait(
        List.generate(min(concurrency, totalChunks), laneWorker),
      );
      if (_cancelledTransfers.contains(uploadId)) {
        throw const HttpException('Transfer cancelled by user.');
      }

      final commitUri = Uri.parse(
        'http://${peer.ip}:${peer.port}/api/turbodrop/commit-upload',
      );
      final commitReq = await client.postUrl(commitUri);
      commitReq.headers.set('X-Turbo-Secure-Version', '1');
      commitReq.headers.set('X-Turbo-Upload-Id', uploadId);
      // Components are percent-encoded so Arabic/emoji file or sender
      // names survive HTTP header transport (fetch rejects non-Latin-1
      // header values); the receiver rebuilds the identical string.
      final commitContext = [
        Uri.encodeComponent(fileName),
        Uri.encodeComponent(senderName),
        '$totalChunks',
        '$totalBytes',
        expectedFileCrc,
        '$concurrency',
        vaultToVault ? '1' : '0',
      ].join('|');
      commitReq.headers.set('X-Turbo-Commit-Context', commitContext);
      commitReq.headers.set(
        'X-Turbo-Session-Proof',
        await _createSecureRequestProof(
          sessionKey,
          'POST',
          commitUri.path,
          uploadId,
          commitContext,
        ),
      );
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
      _cancelledTransfers.remove(uploadId);
      for (final laneClient in laneClients) {
        laneClient.close(force: true);
      }
      client.close(force: true);
    }
  }

  /// T4: sends many small files in a few batched requests instead of the
  /// legacy ~4 requests per file (secure-session + upload-status +
  /// upload-chunk + commit-upload). One secure session and one
  /// batch-status resume check cover up to 8192 files; bodies then travel
  /// in batches of at most 64 files / 4 MiB plaintext, each body AEAD
  /// sealed per file. UploadIds use the exact legacy identity formula, so
  /// receipts and staged chunks from interrupted legacy transfers resume
  /// here (committed files are skipped, staged files commit body-less),
  /// and vice versa. Receivers predating batching (batch-status 404)
  /// fall back to the legacy per-file sender.
  @override
  Future<SmallFileBatchResult> sendSmallFilesBatchToPeer({
    required PeerDevice peer,
    required List<SmallFileBatchInput> files,
    required String senderName,
    required SpeedProfile speedProfile,
    int? maxParallelStreams,
    bool vaultToVault = false,
    void Function(SmallFileBatchInput file, RealTransferProgress progress)?
    onFileProgress,
  }) async {
    final results = <int, SmallFileBatchFileResult>{};
    var requestsUsed = 0;
    var batchesUsed = 0;
    var resumedCount = 0;
    var usedLegacyFallback = false;
    final stopwatch = Stopwatch()..start();
    var completedBytes = 0;

    void emitProgress(
      SmallFileBatchInput input,
      String uploadId,
      int sizeBytes, {
      required bool completed,
      bool failed = false,
      String? errorMessage,
    }) {
      final seconds = max(stopwatch.elapsedMilliseconds / 1000.0, 0.05);
      onFileProgress?.call(
        input,
        RealTransferProgress(
          transferId: uploadId,
          fileName: input.fileName,
          peerName: peer.name,
          peerId: peer.id,
          transferredBytes: completed ? sizeBytes : 0,
          totalBytes: sizeBytes,
          speedMBps: completed ? (completedBytes / (1024 * 1024)) / seconds : 0,
          activeStreams: completed || failed ? 0 : 1,
          isOutgoing: true,
          isEncrypted: true,
          completed: completed,
          failed: failed,
          errorMessage: errorMessage,
        ),
      );
    }

    void failFile(int index, String message, {String uploadId = ''}) {
      if (results.containsKey(index)) return;
      results[index] = SmallFileBatchFileResult(
        input: files[index],
        success: false,
        uploadId: uploadId,
        errorMessage: message,
      );
      emitProgress(
        files[index],
        uploadId,
        0,
        completed: false,
        failed: true,
        errorMessage: message,
      );
    }

    SmallFileBatchResult finish() => SmallFileBatchResult(
      results: [
        for (var i = 0; i < files.length; i++)
          results[i] ??
              SmallFileBatchFileResult(
                input: files[i],
                success: false,
                errorMessage: 'Batch send did not resolve this file.',
              ),
      ],
      requestsUsed: requestsUsed,
      batchesUsed: batchesUsed,
      resumedCount: resumedCount,
      usedLegacyFallback: usedLegacyFallback,
    );

    if (files.isEmpty) return finish();
    if (!LocalNetworkPolicy.isLocalTransferAddress(peer.ip)) {
      for (var i = 0; i < files.length; i++) {
        failFile(
          i,
          'TurboDrop local-only mode refused a non-local network address.',
        );
      }
      return finish();
    }
    if (peer.sessionToken.isEmpty) {
      for (var i = 0; i < files.length; i++) {
        failFile(
          i,
          'لا يوجد تصريح اقتران لهذا الجهاز. امسح رمز QR الذي يعرضه جهاز الاستقبال أولاً.',
        );
      }
      return finish();
    }

    // Prepare: stat + CRC + legacy-stable uploadId per file, bounded
    // parallelism so 5000 small files do not serialize on disk reads.
    final eligible =
        <
          ({
            int index,
            SmallFileBatchInput input,
            String uploadId,
            int sizeBytes,
            String crc32Hex,
          })
        >[];
    final duplicateOf = <int, int>{};
    final firstIndexByUploadId = <String, int>{};
    for (var base = 0; base < files.length; base += 32) {
      final slice = files.sublist(base, min(base + 32, files.length));
      final prepared = await Future.wait(
        slice.asMap().entries.map((entry) async {
          final index = base + entry.key;
          final input = entry.value;
          final file = File(input.filePath);
          if (!await file.exists()) {
            return (
              index: index,
              error: 'File not found: ${input.filePath}',
              uploadId: null,
              sizeBytes: null,
              crc32Hex: null,
            );
          }
          final stat = await file.stat();
          if (!SmallFileBatchLimits.isSmallFile(stat.size)) {
            return (
              index: index,
              error:
                  'File is ${stat.size} bytes, above the ${SmallFileBatchLimits.smallFileMaxBytes}-byte batch limit; use sendRealFileToPeer.',
              uploadId: null,
              sizeBytes: null,
              crc32Hex: null,
            );
          }
          final identity = utf8.encode(
            '$senderName|${peer.name}|${input.fileName}|${stat.size}|${stat.modified.microsecondsSinceEpoch}',
          );
          final digest = await Sha256().hash(identity);
          final uploadId =
              'tx_${digest.bytes.take(16).map((b) => b.toRadixString(16).padLeft(2, '0')).join()}';
          final crc32Hex = await _streamFileCrc32(file);
          return (
            index: index,
            error: null,
            uploadId: uploadId,
            sizeBytes: stat.size,
            crc32Hex: crc32Hex,
          );
        }),
      );
      for (final item in prepared) {
        if (item.error != null) {
          failFile(item.index, item.error!);
          continue;
        }
        final uploadId = item.uploadId!;
        final first = firstIndexByUploadId[uploadId];
        if (first != null) {
          // Same identity as an earlier entry: one verified copy on the
          // receiver satisfies both, exactly like a legacy retry.
          duplicateOf[item.index] = first;
          continue;
        }
        firstIndexByUploadId[uploadId] = item.index;
        eligible.add((
          index: item.index,
          input: files[item.index],
          uploadId: uploadId,
          sizeBytes: item.sizeBytes!,
          crc32Hex: item.crc32Hex!,
        ));
        emitProgress(
          files[item.index],
          uploadId,
          item.sizeBytes!,
          completed: false,
        );
      }
    }

    Future<void> sendLegacy(int index) async {
      final input = files[index];
      final result = await sendRealFileToPeer(
        peer: peer,
        filePath: input.filePath,
        fileName: input.fileName,
        senderName: senderName,
        speedProfile: speedProfile,
        maxParallelStreams: maxParallelStreams,
        vaultToVault: vaultToVault,
        onProgress: (progress) => onFileProgress?.call(input, progress),
      );
      // Legacy sequence is session + status + chunk(s) + commit.
      requestsUsed += 4;
      results[index] = SmallFileBatchFileResult(
        input: input,
        success: result.success,
        bytesSent: result.bytesSent,
        crc32Hex: result.crc32Hex,
        errorMessage: result.errorMessage,
      );
    }

    // Sessions of at most maxFilesPerSession: one secure-session and one
    // batch-status request per session group.
    for (
      var groupBase = 0;
      groupBase < eligible.length;
      groupBase += SmallFileBatchLimits.maxFilesPerSession
    ) {
      final group = eligible.sublist(
        groupBase,
        min(
          groupBase + SmallFileBatchLimits.maxFilesPerSession,
          eligible.length,
        ),
      );
      if (usedLegacyFallback) {
        for (final item in group) {
          await sendLegacy(item.index);
        }
        continue;
      }
      final batchId =
          'batch_${List.generate(16, (_) => _secureRng.nextInt(256).toRadixString(16).padLeft(2, '0')).join()}';
      final client = HttpClient()
        ..connectionTimeout = const Duration(seconds: 12)
        ..maxConnectionsPerHost = 8;
      try {
        final secureSession = await _establishSecureSession(
          client: client,
          peer: peer,
          sessionId: batchId,
        );
        final sessionKey = secureSession.key;
        requestsUsed++;

        // One resume check for the whole group: which files are already
        // committed (skip body) or staged (commit without body)?
        final statusBody = utf8.encode(
          jsonEncode({
            'batchId': batchId,
            'files': [
              for (final item in group)
                {
                  'id': item.uploadId,
                  'name': item.input.fileName,
                  'size': item.sizeBytes,
                  'crc': item.crc32Hex,
                },
            ],
          }),
        );
        final statusSha = (await Sha256().hash(statusBody)).bytes
            .map((b) => b.toRadixString(16).padLeft(2, '0'))
            .join();
        final statusUri = Uri.parse(
          'http://${peer.ip}:${peer.port}/api/turbodrop/batch-status',
        );
        final statusReq = await client.postUrl(statusUri);
        statusReq.headers.set('X-Turbo-Secure-Version', '1');
        statusReq.headers.set('X-Turbo-Upload-Id', batchId);
        statusReq.headers.set('X-Turbo-Batch-Sha256', statusSha);
        statusReq.headers.set(
          'X-Turbo-Session-Proof',
          await _createSecureRequestProof(
            sessionKey,
            'POST',
            statusUri.path,
            batchId,
            statusSha,
          ),
        );
        statusReq.headers.contentType = ContentType.json;
        statusReq.headers.contentLength = statusBody.length;
        statusReq.add(statusBody);
        final statusRes = await statusReq.close().timeout(
          const Duration(seconds: 30),
        );
        final statusText = await utf8.decoder.bind(statusRes).join();
        requestsUsed++;
        if (statusRes.statusCode == HttpStatus.notFound) {
          // Receiver predates batching: legacy per-file path, same
          // uploadIds, so nothing already transferred is lost.
          usedLegacyFallback = true;
          for (final item in group) {
            await sendLegacy(item.index);
          }
          continue;
        }
        if (statusRes.statusCode != HttpStatus.ok) {
          throw HttpException(
            'Batch status failed: HTTP ${statusRes.statusCode}: $statusText',
          );
        }
        final statusJson = jsonDecode(statusText) as Map<String, dynamic>;
        final committed = ((statusJson['committed'] as List?) ?? const [])
            .map((e) => e.toString())
            .toSet();
        final staged = ((statusJson['staged'] as List?) ?? const [])
            .map((e) => e.toString())
            .toSet();

        final pending =
            <
              ({
                int sessionIndex,
                int index,
                SmallFileBatchInput input,
                String uploadId,
                int sizeBytes,
                String crc32Hex,
                bool staged,
              })
            >[];
        for (var i = 0; i < group.length; i++) {
          final item = group[i];
          if (committed.contains(item.uploadId)) {
            resumedCount++;
            completedBytes += item.sizeBytes;
            results[item.index] = SmallFileBatchFileResult(
              input: item.input,
              success: true,
              uploadId: item.uploadId,
              bytesSent: item.sizeBytes,
              crc32Hex: item.crc32Hex,
              alreadyCommitted: true,
            );
            emitProgress(
              item.input,
              item.uploadId,
              item.sizeBytes,
              completed: true,
            );
          } else {
            pending.add((
              sessionIndex: i,
              index: item.index,
              input: item.input,
              uploadId: item.uploadId,
              sizeBytes: item.sizeBytes,
              crc32Hex: item.crc32Hex,
              staged: staged.contains(item.uploadId),
            ));
          }
        }

        final batchPlans = planSmallFileBatches(
          pending.map((item) => item.sizeBytes).toList(),
        );
        batchesUsed += batchPlans.length;
        var nextBatch = 0;

        Future<void> sendBatch(List<int> plan) async {
          final batchItems = plan.map((i) => pending[i]).toList();
          Object? lastError;
          for (var attempt = 1; attempt <= 5; attempt++) {
            try {
              // Build the frame fresh per attempt: AEAD nonces must never
              // repeat under one session key, even across retries.
              final entries = <SmallBatchManifestEntry>[];
              final bodies = <List<int>>[];
              for (final item in batchItems) {
                if (results.containsKey(item.index)) continue;
                if (item.staged) {
                  entries.add(
                    SmallBatchManifestEntry(
                      index: item.sessionIndex,
                      uploadId: item.uploadId,
                      fileName: item.input.fileName,
                      sizeBytes: item.sizeBytes,
                      crc32Hex: item.crc32Hex,
                      wireBytes: 0,
                      staged: true,
                    ),
                  );
                  bodies.add(const <int>[]);
                  continue;
                }
                final bytes = await File(item.input.filePath).readAsBytes();
                if (bytes.length != item.sizeBytes ||
                    Crc32.hex(bytes) != item.crc32Hex) {
                  failFile(
                    item.index,
                    'File changed on disk during batch send; retry the file.',
                    uploadId: item.uploadId,
                  );
                  continue;
                }
                final sealedChunk = await TurboDropPairingCrypto.encryptChunk(
                  sessionKey: sessionKey,
                  plaintext: bytes,
                  transferId: item.uploadId,
                  chunkIndex: item.sessionIndex,
                  cipher: secureSession.cipher,
                );
                entries.add(
                  SmallBatchManifestEntry(
                    index: item.sessionIndex,
                    uploadId: item.uploadId,
                    fileName: item.input.fileName,
                    sizeBytes: item.sizeBytes,
                    crc32Hex: item.crc32Hex,
                    wireBytes:
                        item.sizeBytes +
                        SmallFileBatchLimits.sealedOverheadBytes,
                  ),
                );
                bodies.add(
                  Uint8List.fromList([
                    ...sealedChunk.nonce,
                    ...sealedChunk.mac,
                    ...sealedChunk.cipherText,
                  ]),
                );
              }
              if (entries.isEmpty) return;
              final manifestBytes = encodeSmallBatchManifest(
                batchId: batchId,
                senderName: senderName,
                vaultToVault: vaultToVault,
                sealed: true,
                entries: entries,
              );
              final frame = encodeSmallBatchFrame(manifestBytes, bodies);
              final manifestSha = (await Sha256().hash(manifestBytes)).bytes
                  .map((b) => b.toRadixString(16).padLeft(2, '0'))
                  .join();
              final uri = Uri.parse(
                'http://${peer.ip}:${peer.port}/api/turbodrop/batch-upload',
              );
              final req = await client.postUrl(uri);
              req.headers.set('X-Turbo-Secure-Version', '1');
              req.headers.set('X-Turbo-Upload-Id', batchId);
              req.headers.set('X-Turbo-Batch-Sha256', manifestSha);
              req.headers.set(
                'X-Turbo-Session-Proof',
                await _createSecureRequestProof(
                  sessionKey,
                  'POST',
                  uri.path,
                  batchId,
                  manifestSha,
                ),
              );
              req.headers.contentType = ContentType.binary;
              req.headers.contentLength = frame.length;
              req.add(frame);
              final res = await req.close().timeout(
                const Duration(seconds: 60),
              );
              final resText = await utf8.decoder.bind(res).join();
              requestsUsed++;
              if (res.statusCode == HttpStatus.ok) {
                final decoded = jsonDecode(resText) as Map<String, dynamic>;
                final byUploadId = <String, Map<String, dynamic>>{};
                for (final raw in (decoded['results'] as List?) ?? const []) {
                  if (raw is Map<String, dynamic>) {
                    byUploadId[(raw['id'] ?? '').toString()] = raw;
                  }
                }
                for (final item in batchItems) {
                  if (results.containsKey(item.index)) continue;
                  final outcome = byUploadId[item.uploadId];
                  if (outcome == null) {
                    failFile(
                      item.index,
                      'Receiver returned no result for this file.',
                      uploadId: item.uploadId,
                    );
                  } else if (outcome['ok'] == true) {
                    completedBytes += item.sizeBytes;
                    results[item.index] = SmallFileBatchFileResult(
                      input: item.input,
                      success: true,
                      uploadId: item.uploadId,
                      bytesSent: item.sizeBytes,
                      crc32Hex: (outcome['crc'] ?? item.crc32Hex).toString(),
                      alreadyCommitted: outcome['already'] == true,
                    );
                    emitProgress(
                      item.input,
                      item.uploadId,
                      item.sizeBytes,
                      completed: true,
                    );
                  } else {
                    failFile(
                      item.index,
                      (outcome['error'] ?? 'Receiver rejected this file.')
                          .toString(),
                      uploadId: item.uploadId,
                    );
                  }
                }
                return;
              }
              lastError = 'HTTP ${res.statusCode}: $resText';
              if (res.statusCode != HttpStatus.tooManyRequests &&
                  res.statusCode < 500) {
                break;
              }
              final retryAfter = int.tryParse(
                res.headers.value('retry-after') ?? '',
              );
              await Future<void>.delayed(
                Duration(
                  milliseconds: retryAfter != null
                      ? min(60000, max(1000, retryAfter * 1000))
                      : min(8000, 250 * (1 << min(attempt - 1, 5))),
                ),
              );
            } catch (e) {
              lastError = e;
              requestsUsed++;
              await Future<void>.delayed(
                Duration(
                  milliseconds: min(8000, 250 * (1 << min(attempt - 1, 5))),
                ),
              );
            }
          }
          for (final item in batchItems) {
            failFile(
              item.index,
              'Batch upload failed: $lastError',
              uploadId: item.uploadId,
            );
          }
        }

        // Bounded parallel batch lanes; the receiver caps concurrent
        // upload slots, and one session occupies exactly one slot.
        final lanes = min(
          maxParallelStreams ?? min(3, speedProfile.maxStreams),
          min(peer.maxParallelStreams, 3),
        ).clamp(1, 3).toInt();
        await Future.wait(
          List.generate(lanes, (_) async {
            while (nextBatch < batchPlans.length) {
              final plan = batchPlans[nextBatch++];
              await _waitWhilePaused(batchId, () {});
              await sendBatch(plan);
            }
          }),
        );

        // Release the receiver session key promptly (best effort).
        try {
          final closeUri = Uri.parse(
            'http://${peer.ip}:${peer.port}/api/turbodrop/secure-session-close',
          );
          final closeReq = await client.postUrl(closeUri);
          closeReq.headers.set('X-Turbo-Secure-Version', '1');
          closeReq.headers.set('X-Turbo-Upload-Id', batchId);
          closeReq.headers.set(
            'X-Turbo-Session-Proof',
            await _createSecureRequestProof(
              sessionKey,
              'POST',
              closeUri.path,
              batchId,
              'close',
            ),
          );
          final closeRes = await closeReq.close().timeout(
            const Duration(seconds: 6),
          );
          await utf8.decoder.bind(closeRes).join();
          requestsUsed++;
        } catch (_) {
          // Session expires on the receiver within two hours regardless.
        }
      } catch (e) {
        for (final item in group) {
          failFile(
            item.index,
            'Batch send failed: $e',
            uploadId: item.uploadId,
          );
        }
      } finally {
        client.close(force: true);
      }
    }

    for (final entry in duplicateOf.entries) {
      final first = results[entry.value];
      results[entry.key] = SmallFileBatchFileResult(
        input: files[entry.key],
        success: first?.success ?? false,
        uploadId: first?.uploadId ?? '',
        bytesSent: first?.bytesSent ?? 0,
        crc32Hex: first?.crc32Hex ?? '',
        alreadyCommitted: first?.success ?? false,
        errorMessage: first?.errorMessage,
      );
    }
    return finish();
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
    final downloadChunkSize = min(
      speedProfile.chunkSizeKb * 1024,
      _maxChunkBytes,
    );
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 12)
      ..maxConnectionsPerHost = concurrency + 2;
    var pulledCount = 0;

    void emit(RealTransferProgress progress) {
      onProgress?.call(progress);
      _incomingProgressController.add(progress);
    }

    try {
      // Manifest fetch with bounded retries: a single slow/failed list
      // request must not silently turn a five-file batch into zero files.
      List<dynamic> rawFiles = const [];
      Object? manifestError;
      for (var attempt = 0; attempt < 3; attempt++) {
        try {
          final listUri = Uri.parse(
            'http://${peer.ip}:${peer.port}/api/turbodrop/files?queuedOnly=1',
          );
          final listReq = await client.getUrl(listUri);
          listReq.headers.set('X-Turbo-Pairing-Context', 'files');
          listReq.headers.set(
            'X-Turbo-Pairing-Proof',
            await _createPairingProof(
              peer.sessionToken,
              'TurboDrop/v1/pairing/GET/${listUri.path}/files',
            ),
          );
          final listRes = await listReq.close().timeout(
            const Duration(seconds: 15),
          );
          final body = await utf8.decoder
              .bind(listRes)
              .join()
              .timeout(const Duration(seconds: 15));
          if (listRes.statusCode != HttpStatus.ok) {
            throw HttpException(
              'File list request failed: HTTP ${listRes.statusCode}',
            );
          }
          final decoded = jsonDecode(body) as Map<String, dynamic>;
          rawFiles = (decoded['files'] as List<dynamic>?) ?? const [];
          manifestError = null;
          break;
        } catch (error) {
          manifestError = error;
          if (attempt < 2) {
            await Future<void>.delayed(
              Duration(milliseconds: 400 * (attempt + 1)),
            );
          }
        }
      }
      if (manifestError != null) {
        emit(
          RealTransferProgress(
            transferId: 'pull_manifest_${peer.id}',
            fileName: 'قائمة الملفات',
            peerName: peer.name,
            peerId: peer.id,
            transferredBytes: 0,
            totalBytes: 0,
            speedMBps: 0,
            activeStreams: 0,
            isOutgoing: false,
            isEncrypted: true,
            completed: false,
            failed: true,
            errorMessage:
                'تعذّر جلب قائمة الملفات بعد 3 محاولات: $manifestError',
          ),
        );
        return 0;
      }

      final manifest = rawFiles
          .whereType<Map<dynamic, dynamic>>()
          .map(
            (entry) => SessionManifestFile(
              fileName: _sanitizeName((entry['name'] ?? '').toString()),
              sizeBytes: (entry['sizeBytes'] as num?)?.toInt() ?? 0,
              category: 'Incoming',
            ),
          )
          .where((m) => m.fileName.isNotEmpty)
          .toList();
      if (manifest.isNotEmpty) onManifestLoaded?.call(manifest);

      final manager = ResilientDownloadManager(
        chunkSizeBytes: downloadChunkSize,
        maxRetriesPerChunk: 15,
        retryBaseDelay: const Duration(milliseconds: 350),
        maxParallelChunks: concurrency,
      );

      for (final entry in rawFiles.whereType<Map<dynamic, dynamic>>()) {
        final safeName = _sanitizeName((entry['name'] ?? '').toString());
        final totalBytes = (entry['sizeBytes'] as num?)?.toInt() ?? 0;
        final etag = (entry['etag'] ?? '').toString();
        final expectedCrc = (entry['crc32'] ?? '').toString();
        if (safeName.isEmpty ||
            totalBytes < 0 ||
            totalBytes > _maxUploadBytes) {
          continue;
        }

        final identity = utf8.encode(
          '${peer.name}:${peer.port}|$safeName|$totalBytes|$etag',
        );
        final digest = await Sha256().hash(identity);
        final transferId =
            'pull_${digest.bytes.take(16).map((b) => b.toRadixString(16).padLeft(2, '0')).join()}';
        final downloadUri = Uri.parse(
          'http://${peer.ip}:${peer.port}/api/turbodrop/download'
          '?name=${Uri.encodeQueryComponent(safeName)}',
        );

        void emitSnapshot(ResilientDownloadSnapshot snapshot) {
          final isCompleted = snapshot.state == DownloadState.completed;
          final isPaused = snapshot.state == DownloadState.paused;
          final isFailed = snapshot.state == DownloadState.failed;
          emit(
            RealTransferProgress(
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
                            max(1, (totalBytes / downloadChunkSize).ceil()),
                          )
                        : 0),
              isOutgoing: false,
              isEncrypted: true,
              completed: isCompleted,
              paused: isPaused,
              failed: isFailed,
              errorMessage: snapshot.errorDetail,
            ),
          );
        }

        // One file gets a fresh-session retry, and its failure never
        // aborts the rest of the batch: five files must not become zero
        // because the first handshake or chunk lane hiccuped. Verified
        // chunks stay checkpointed, so the retry resumes missing ranges.
        ResilientDownloadSnapshot? snapshot;
        Object? fileError;
        for (var attempt = 0; attempt < 2; attempt++) {
          ({SecretKey key, TurboChunkCipher cipher})? secureSession;
          try {
            secureSession = await _establishSecureSession(
              client: client,
              peer: peer,
              sessionId: transferId,
            );
            final session = secureSession;
            _activeDownloadManagers[transferId] = manager;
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
                  throw const FormatException(
                    'Encrypted download chunk is truncated.',
                  );
                }
                return TurboDropPairingCrypto.decryptChunk(
                  sessionKey: session.key,
                  encrypted: EncryptedTransferChunk(
                    nonce: wireBytes.sublist(0, 12),
                    mac: wireBytes.sublist(12, 28),
                    cipherText: wireBytes.sublist(28),
                  ),
                  transferId: transferId,
                  chunkIndex: chunkIndex,
                  cipher: session.cipher,
                );
              },
              onProgress: emitSnapshot,
            );
            fileError = null;
            if (snapshot.state == DownloadState.completed) break;
            fileError = snapshot.errorDetail ?? 'Download did not complete.';
          } catch (error) {
            fileError = error;
          } finally {
            if (secureSession != null) {
              try {
                final closeUri = Uri.parse(
                  'http://${peer.ip}:${peer.port}/api/turbodrop/secure-session-close',
                );
                final closeReq = await client.postUrl(closeUri);
                closeReq.headers.set('X-Turbo-Secure-Version', '1');
                closeReq.headers.set('X-Turbo-Upload-Id', transferId);
                closeReq.headers.set(
                  'X-Turbo-Session-Proof',
                  await _createSecureRequestProof(
                    secureSession.key,
                    'POST',
                    closeUri.path,
                    transferId,
                    'close',
                  ),
                );
                final closeRes = await closeReq.close().timeout(
                  const Duration(seconds: 8),
                );
                await closeRes.drain<void>();
              } catch (_) {}
            }
            _activeDownloadManagers.remove(transferId);
            _pausedTransfers.remove(transferId);
          }
          if (attempt == 0) {
            await Future<void>.delayed(const Duration(milliseconds: 600));
          }
        }

        if (snapshot == null || snapshot.state != DownloadState.completed) {
          emit(
            RealTransferProgress(
              transferId: transferId,
              fileName: safeName,
              peerName: peer.name,
              peerId: peer.id,
              transferredBytes: min(snapshot?.downloadedBytes ?? 0, totalBytes),
              totalBytes: totalBytes,
              speedMBps: 0,
              activeStreams: 0,
              isOutgoing: false,
              isEncrypted: true,
              completed: false,
              failed: true,
              errorMessage: 'فشل استقبال الملف بعد محاولتين: $fileError',
            ),
          );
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
      final receipt =
          jsonDecode(await receiptFile.readAsString()) as Map<String, dynamic>;
      final savedName = (receipt['savedName'] ?? '').toString();
      final sizeBytes = (receipt['sizeBytes'] as num?)?.toInt() ?? -1;
      final expectedCrc = (receipt['crc32'] ?? '').toString().toUpperCase();
      if (receipt['uploadId']?.toString() != uploadId ||
          savedName.isEmpty ||
          savedName.length > 240 ||
          savedName == '.' ||
          savedName == '..' ||
          savedName.contains('/') ||
          savedName.contains(String.fromCharCode(92)) ||
          sizeBytes < 0 ||
          sizeBytes > _maxUploadBytes ||
          !RegExp(r'^[0-9A-F]{8}$').hasMatch(expectedCrc)) {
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
    try {
      // POSIX rename atomically replaces the previous receipt; only fall
      // back to delete-then-rename where the platform refuses replacement.
      await tempFile.rename(receiptFile.path);
    } on FileSystemException {
      if (await receiptFile.exists()) await receiptFile.delete();
      await tempFile.rename(receiptFile.path);
    }
  }

  /// Computes full IEEE CRC32 in streaming 256KB blocks (zero OOM on multi-GB files!).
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
          !entity.path
              .split(Platform.pathSeparator)
              .last
              .startsWith('.td_stage_')) {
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
    _destinationFolder.isEmpty ? Directory.systemTemp.path : _destinationFolder,
  );

  String _sanitizeName(String raw) => raw
      .replaceAll(RegExp(r'[^a-zA-Z0-9._\-\u0600-\u06FF ]'), '_')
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
    // Any existing entity (file, directory, or even a broken symlink)
    // reserves the name; rename must never replace it.
    while (await FileSystemEntity.type(candidate.path, followLinks: false) !=
        FileSystemEntityType.notFound) {
      candidate = File(
        '${dir.path}${Platform.pathSeparator}$stem (${suffix++})$ext',
      );
    }
    return candidate;
  }

  bool _isAllowedBrowserOrigin(String? origin) =>
      origin == null ||
      (_localIp.isNotEmpty && origin == 'http://$_localIp:$_port') ||
      origin == 'http://127.0.0.1:$_port' ||
      origin == 'http://localhost:$_port';

  void _applyRestrictedCors(HttpRequest req) {
    final origin = req.headers.value('origin');
    // TD-008: foreign browser origins receive no CORS grant at all.
    if (!_isAllowedBrowserOrigin(origin)) return;
    if (origin != null) {
      req.response.headers.set('Access-Control-Allow-Origin', origin);
      req.response.headers.set('Vary', 'Origin');
    }
    req.response.headers.set(
      'Access-Control-Allow-Methods',
      'GET, HEAD, POST, OPTIONS',
    );
    req.response.headers.set(
      'Access-Control-Allow-Headers',
      'Content-Type, Range, If-Range, X-Turbo-Token, X-Turbo-Pairing-Proof, X-Turbo-Pairing-Context, X-Turbo-Head-Proof, X-Turbo-Get-Proof, X-Turbo-Session-Proof, X-Turbo-Secure-Version, X-Turbo-Commit-Context, X-Turbo-Download-Id, X-Turbo-Download-Chunk-Size, X-Turbo-File-Name, X-Turbo-Sender-Name, X-Turbo-Upload-Id, X-Turbo-Chunk-Index, X-Turbo-Total-Chunks, X-Turbo-Total-Bytes, X-Turbo-Chunk-Size, X-Turbo-Parallel-Streams, X-Chunk-CRC32, X-Turbo-Batch-Sha256',
    );
    req.response.headers.set(
      'Access-Control-Expose-Headers',
      'Accept-Ranges, Content-Range, Content-Length, ETag, X-Chunk-CRC32, X-File-CRC32',
    );
  }

  /// Reads a request body with a hard byte cap; returns null when the cap
  /// is exceeded so JSON control routes cannot be used for memory DoS.
  Future<String?> _readBoundedBody(HttpRequest req, int maxBytes) async {
    if (req.contentLength > maxBytes) return null;
    final builder = BytesBuilder(copy: false);
    var total = 0;
    await for (final part in req) {
      total += part.length;
      if (total > maxBytes) return null;
      builder.add(part);
    }
    return utf8.decode(builder.takeBytes());
  }

  Future<void> _sendJsonError(
    HttpRequest req,
    int statusCode,
    String error,
  ) async {
    req.response.statusCode = statusCode;
    req.response.headers.contentType = ContentType.json;
    req.response.write(jsonEncode({'ok': false, 'error': error}));
    await req.response.close();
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
    _requestCountsByPath.update(req.uri.path, (n) => n + 1, ifAbsent: () => 1);
    try {
      await _handleRequestInner(req);
    } catch (_) {
      // Never leak exception text (paths, credentials) to LAN peers and
      // never leave a request hanging after a handler failure such as a
      // receipt-write rollback.
      try {
        await _sendJsonError(
          req,
          HttpStatus.internalServerError,
          'internal_error',
        );
      } catch (_) {
        try {
          await req.response.close();
        } catch (_) {}
      }
    }
  }

  Future<void> _handleRequestInner(HttpRequest req) async {
    final remoteAddress = req.connectionInfo?.remoteAddress;
    final remoteIp = remoteAddress?.address ?? '';
    if (remoteAddress == null ||
        !(remoteAddress.isLoopback ||
            PairingAddress.isAdvertisablePeerAddress(remoteIp))) {
      await _sendJsonError(req, HttpStatus.forbidden, 'non_local_peer');
      return;
    }
    _applyRestrictedCors(req);

    if (req.method == 'OPTIONS') {
      if (!_isAllowedBrowserOrigin(req.headers.value('origin'))) {
        await _sendJsonError(req, HttpStatus.forbidden, 'origin_not_allowed');
        return;
      }
      req.response.statusCode = HttpStatus.noContent;
      await req.response.close();
      return;
    }

    // CSRF defense in depth for cookie-authenticated browser writes:
    // SameSite=Strict already withholds the cookie cross-site, and any
    // state-changing request that does carry a foreign Origin is refused.
    if ((req.method == 'POST' ||
            req.method == 'PUT' ||
            req.method == 'PATCH' ||
            req.method == 'DELETE') &&
        !_isAllowedBrowserOrigin(req.headers.value('origin'))) {
      await _sendJsonError(req, HttpStatus.forbidden, 'origin_not_allowed');
      return;
    }

    final path = req.uri.path;
    final remoteKey = req.connectionInfo?.remoteAddress.address ?? 'unknown';
    final unauthenticatedLimiter =
        (path == '/api/turbodrop/pairing/redeem' ||
            path == '/api/turbodrop/pairing/confirm')
        ? _redeemRateLimiter
        : (path == '/api/turbodrop/info' || path == '/api/localsend/v2/info')
        ? _discoveryRateLimiter
        : null;
    if (unauthenticatedLimiter != null &&
        !unauthenticatedLimiter.allow(remoteKey)) {
      req.response.statusCode = HttpStatus.tooManyRequests;
      req.response.headers.set(HttpHeaders.retryAfterHeader, '10');
      req.response.headers.contentType = ContentType.json;
      req.response.write(jsonEncode({'ok': false, 'error': 'rate_limited'}));
      await req.response.close();
      return;
    }

    // TD-008 route matrix: unauthenticated routes accept exactly one
    // method shape; anything else is refused before authorization logic.
    final isDiscoveryPath =
        path == '/api/turbodrop/info' || path == '/api/localsend/v2/info';
    if ((isDiscoveryPath && req.method != 'GET' && req.method != 'HEAD') ||
        ((path == '/api/turbodrop/pairing/redeem' ||
                path == '/api/turbodrop/pairing/confirm') &&
            req.method != 'POST')) {
      req.response.headers.set(
        HttpHeaders.allowHeader,
        isDiscoveryPath ? 'GET, HEAD' : 'POST',
      );
      await _sendJsonError(
        req,
        HttpStatus.methodNotAllowed,
        'method_not_allowed',
      );
      return;
    }

    // A short-lived, one-use QR bootstrap exchanges for the internal
    // session secret. This is a bearer credential over HTTP, not peer
    // identity proof. Native clients claim the ticket with a stable
    // claim id first, so a lost response or hotspot routing hiccup can
    // be retried idempotently instead of killing the ticket before the
    // handshake completes; /pairing/confirm then consumes it finally
    // once the authenticated probe has succeeded. Clients that send no
    // claim (older app versions) keep the original one-shot consume.
    if ((path == '/api/turbodrop/pairing/redeem' ||
            path == '/api/turbodrop/pairing/confirm') &&
        req.method == 'POST') {
      try {
        final body = await _readBoundedBody(req, 1024);
        if (body == null) {
          req.response.statusCode = HttpStatus.requestEntityTooLarge;
        } else {
          final decoded = jsonDecode(body);
          final ticket = decoded is Map<String, dynamic>
              ? (decoded['ticket'] ?? '').toString()
              : '';
          final claim = decoded is Map<String, dynamic>
              ? (decoded['claim'] ?? '').toString()
              : '';
          final accepted = path == '/api/turbodrop/pairing/confirm'
              ? _pairingTicketAuthority.confirmBootstrap(ticket, claim)
              : claim.isEmpty
              ? _pairingTicketAuthority.consumeBootstrap(ticket)
              : _pairingTicketAuthority.claimBootstrap(ticket, claim);
          if (!accepted) {
            req.response.statusCode = HttpStatus.gone;
            req.response.headers.contentType = ContentType.json;
            req.response.write(
              jsonEncode({'ok': false, 'error': 'ticket_expired_or_used'}),
            );
          } else {
            req.response.statusCode = HttpStatus.ok;
            req.response.headers.contentType = ContentType.json;
            req.response.write(
              jsonEncode(
                path == '/api/turbodrop/pairing/confirm'
                    ? {'ok': true}
                    : {'ok': true, 'sessionToken': _sessionToken},
              ),
            );
          }
        }
      } catch (_) {
        req.response.statusCode = HttpStatus.badRequest;
        req.response.write(
          jsonEncode({'ok': false, 'error': 'invalid_ticket_request'}),
        );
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
          'maxParallelStreams': _webLaneLimit,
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
    final isSecureBootstrap =
        path == '/api/turbodrop/secure-session' && req.method == 'POST';
    final isPairingProofRoute =
        (path == '/api/turbodrop/auth' && req.method == 'GET') ||
        (path == '/api/turbodrop/session-start' && req.method == 'POST') ||
        (path == '/api/turbodrop/files' && req.method == 'GET') ||
        (path == '/api/turbodrop/download' &&
            (req.method == 'GET' || req.method == 'HEAD'));
    final isUploadPayloadRoute =
        (path == '/api/turbodrop/upload-status' && req.method == 'GET') ||
        (path == '/api/turbodrop/upload-chunk' && req.method == 'POST') ||
        (path == '/api/turbodrop/commit-upload' && req.method == 'POST') ||
        (path == '/api/turbodrop/batch-status' && req.method == 'POST') ||
        (path == '/api/turbodrop/batch-upload' && req.method == 'POST') ||
        (path == '/api/turbodrop/secure-session-close' && req.method == 'POST');
    final isSecureUploadRoute =
        req.headers.value('x-turbo-secure-version') == '1' &&
        isUploadPayloadRoute;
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
        // Safari portal path: browser requests authorize with the HttpOnly
        // portal cookie; payload routes below additionally require the
        // encrypted-session proof, so the cookie alone never moves bytes.
        await _sendUnauthorized(req);
        return;
      }
    } else if (isUploadPayloadRoute && !isSecureUploadRoute) {
      // TD-001 fail-closed: no plaintext/downgrade upload path exists for
      // any client (browser cookie, bearer token, or otherwise). Payload
      // routes require an X25519 session + AES-GCM chunks + proof header.
      if (!_isAuthorized(req)) {
        await _sendUnauthorized(req);
      } else {
        req.response.statusCode = HttpStatus.upgradeRequired;
        req.response.headers.contentType = ContentType.json;
        req.response.write(
          jsonEncode({'ok': false, 'error': 'encrypted_session_required'}),
        );
        await req.response.close();
      }
      return;
    } else if (isSecureUploadRoute) {
      final uploadId = path == '/api/turbodrop/upload-status'
          ? (req.uri.queryParameters['uploadId'] ?? '')
          : (req.headers.value('x-turbo-upload-id') ?? '');
      final detail =
          (path == '/api/turbodrop/batch-status' ||
              path == '/api/turbodrop/batch-upload')
          ? (req.headers.value('x-turbo-batch-sha256') ?? '')
          : path == '/api/turbodrop/upload-status'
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
    // T4: authenticated chunk/commit traffic is the transfer itself —
    // thousands of small files must not trip the burst limiter. The
    // limiter still guards session setup routes, and clients honor
    // 429 + Retry-After there (see the Safari uploader).
    final isWriteBurstRoute =
        req.method == 'POST' &&
        (path == '/api/turbodrop/session-start' ||
            path == '/api/turbodrop/secure-session' ||
            path == '/api/turbodrop/web-secure-session' ||
            path == '/api/turbodrop/secure-session-close');
    if (isWriteBurstRoute) {
      if (!_requestRateLimiter.allow(remoteKey)) {
        req.response.statusCode = HttpStatus.tooManyRequests;
        req.response.headers.set(HttpHeaders.retryAfterHeader, '10');
        req.response.headers.contentType = ContentType.json;
        req.response.write(
          jsonEncode({
            'ok': false,
            'error': 'Too many transfer write requests; retry shortly.',
          }),
        );
        await req.response.close();
        return;
      }
    }

    // Per-transfer ephemeral X25519 bootstrap. Native peers authenticate
    // the transcript with the session token (v1); the browser portal
    // authenticates with the per-start portal secret embedded in its
    // authenticated HTML (v2, cookie-authorized above). Both derive the
    // same HKDF session key and AES-GCM chunk format, so upload/download
    // payload handling below is shared. Fail closed on any proof mismatch.
    final isWebBootstrap =
        path == '/api/turbodrop/web-secure-session' && req.method == 'POST';
    if ((path == '/api/turbodrop/secure-session' && req.method == 'POST') ||
        isWebBootstrap) {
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
        final uploadId = (decoded['uploadId'] ?? decoded['transferId'] ?? '')
            .toString();
        final remotePublicKey = base64Url.decode(
          (decoded['publicKey'] ?? '').toString(),
        );
        final clientNonce = base64Url.decode(
          (decoded['clientNonce'] ?? '').toString(),
        );
        final clientPublicKeyB64 = base64Url.encode(remotePublicKey);
        final clientNonceB64 = base64Url.encode(clientNonce);
        if (isWebBootstrap && _webCryptoSecret.length != 32) {
          req.response.statusCode = HttpStatus.serviceUnavailable;
          await req.response.close();
          return;
        }
        // Native v3: cipher offers are authenticated in the client
        // transcript and the selection in the server transcript. The
        // browser portal stays on WebCrypto AES-GCM (v2), and native
        // peers without offers keep the exact v1 AES handshake.
        final rawCipherOffers = decoded['cipherOffers'];
        final cipherOffers = <String>[
          if (!isWebBootstrap && rawCipherOffers is List)
            for (final offer in rawCipherOffers)
              if (TurboChunkCipher.fromWireName(offer.toString()) != null)
                offer.toString(),
        ];
        final offersFastCipher = cipherOffers.isNotEmpty;
        final selectedCipher =
            cipherOffers.contains(TurboChunkCipher.chacha20Poly1305.wireName)
            ? TurboChunkCipher.chacha20Poly1305
            : TurboChunkCipher.aes256Gcm;
        final offersWire = cipherOffers.join(',');
        final transcriptVersion = isWebBootstrap
            ? 'v2/web-handshake'
            : offersFastCipher
            ? 'v3/handshake'
            : 'v1/handshake';
        final clientTranscript = offersFastCipher
            ? 'TurboDrop/$transcriptVersion/client/$uploadId/$clientPublicKeyB64/$clientNonceB64/$offersWire'
            : 'TurboDrop/$transcriptVersion/client/$uploadId/$clientPublicKeyB64/$clientNonceB64';
        final expectedClientProof = isWebBootstrap
            ? await TurboDropPairingCrypto.createTranscriptProof(
                secretKey: SecretKey(_webCryptoSecret),
                transcript: clientTranscript,
              )
            : await _createPairingProof(_sessionToken, clientTranscript);
        if (!_constantTimeEquals(
          expectedClientProof,
          (decoded['proof'] ?? '').toString(),
        )) {
          req.response.statusCode = HttpStatus.unauthorized;
          await req.response.close();
          return;
        }
        if (clientNonce.length != 32 ||
            uploadId.isEmpty ||
            uploadId.length > 96 ||
            !uploadId.codeUnits.every(
              (unit) =>
                  (unit >= 48 && unit <= 57) ||
                  (unit >= 65 && unit <= 90) ||
                  (unit >= 97 && unit <= 122) ||
                  unit == 45 ||
                  unit == 95,
            ) ||
            remotePublicKey.length != 32) {
          req.response.statusCode = HttpStatus.badRequest;
          await req.response.close();
          return;
        }
        final serverEphemeral =
            await TurboDropPairingCrypto.createEphemeralKey();
        final salt = List<int>.generate(32, (_) => _secureRng.nextInt(256));
        final sessionKey = await serverEphemeral.derivePeerSessionKey(
          remotePublicKey: remotePublicKey,
          salt: salt,
          sessionContext: uploadId,
        );
        final now = DateTime.now();
        _incomingSecureSessions.removeWhere(
          (_, value) => !now.isBefore(value.expiresAt),
        );
        if (!_incomingSecureSessions.containsKey(uploadId) &&
            _incomingSecureSessions.length >= 32) {
          req.response.statusCode = HttpStatus.tooManyRequests;
          await req.response.close();
          return;
        }
        _incomingSecureSessions[uploadId] = (
          key: sessionKey,
          cipher: selectedCipher,
          expiresAt: DateTime.now().add(const Duration(hours: 2)),
          nonceChunks: <String, int>{},
        );
        final serverPublicKeyB64 = base64Url.encode(serverEphemeral.publicKey);
        final saltB64 = base64Url.encode(salt);
        final serverTranscript = offersFastCipher
            ? 'TurboDrop/$transcriptVersion/server/$uploadId/$clientPublicKeyB64/$serverPublicKeyB64/$saltB64/$clientNonceB64/$offersWire/${selectedCipher.wireName}'
            : 'TurboDrop/$transcriptVersion/server/$uploadId/$clientPublicKeyB64/$serverPublicKeyB64/$saltB64/$clientNonceB64';
        final serverProof = isWebBootstrap
            ? await TurboDropPairingCrypto.createTranscriptProof(
                secretKey: SecretKey(_webCryptoSecret),
                transcript: serverTranscript,
              )
            : await _createPairingProof(_sessionToken, serverTranscript);
        req.response.headers.contentType = ContentType.json;
        req.response.write(
          jsonEncode({
            'version': isWebBootstrap ? 2 : (offersFastCipher ? 3 : 1),
            if (offersFastCipher) 'cipher': selectedCipher.wireName,
            'publicKey': serverPublicKeyB64,
            'salt': saltB64,
            'serverProof': serverProof,
          }),
        );
      } catch (_) {
        req.response.statusCode = HttpStatus.badRequest;
        req.response.headers.contentType = ContentType.json;
        req.response.write(
          jsonEncode({'ok': false, 'error': 'Invalid secure-session request'}),
        );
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

    // No download-ticket route (TD-001 fail-closed): browser downloads
    // are encrypted chunk fetches under web-secure-session; issuing a
    // ticket bearer here would reopen a plaintext download path.
    if (path == '/api/turbodrop/auth' && req.method == 'GET') {
      req.response.headers.contentType = ContentType.json;
      req.response.write(
        jsonEncode({
          'authenticated': true,
          'deviceName': _deviceName,
          'protocol': 'TurboDrop',
        }),
      );
      await req.response.close();
      return;
    }

    // 2. Apple-Grade Bidirectional Android ↔ iPhone Safari Bridge (/ios, /, /web-drop)
    if (path == '/' || path == '/ios' || path == '/web-drop') {
      if (req.method != 'GET' && req.method != 'HEAD') {
        req.response.headers.set(HttpHeaders.allowHeader, 'GET, HEAD');
        await _sendJsonError(
          req,
          HttpStatus.methodNotAllowed,
          'method_not_allowed',
        );
        return;
      }
      req.response.headers.contentType = ContentType.html;
      req.response.headers.set('Referrer-Policy', 'no-referrer');
      req.response.headers.set(HttpHeaders.cacheControlHeader, 'no-store');
      if (req.method == 'GET') {
        req.response.write(_buildIphoneAndWebDropPortalHtml(_deviceName));
      }
      await req.response.close();
      return;
    }

    // 3. Batch Transfer Manifest Handshake -> opens SHAREit-style Live Transfer Screen!
    if (path == '/api/turbodrop/session-start' && req.method == 'POST') {
      try {
        final body = await _readBoundedBody(req, 1024 * 1024);
        if (body == null) {
          await _sendJsonError(
            req,
            HttpStatus.requestEntityTooLarge,
            'request_too_large',
          );
          return;
        }
        final decodedRaw = jsonDecode(body);
        if (decodedRaw is! Map<String, dynamic>) {
          throw const FormatException('Invalid session manifest');
        }
        final decoded = decodedRaw;
        final proofContext = req.headers.value('x-turbo-pairing-context') ?? '';
        final sessionId =
            (decoded['sessionId'] ??
                    'sess_${DateTime.now().millisecondsSinceEpoch}')
                .toString();
        if (sessionId.isEmpty ||
            sessionId.length > 128 ||
            (req.headers.value('x-turbo-pairing-proof') != null &&
                sessionId != proofContext)) {
          req.response.statusCode = HttpStatus.badRequest;
          await req.response.close();
          return;
        }
        final rawSenderName = (decoded['senderName'] ?? 'Nearby Device')
            .toString();
        final senderName = rawSenderName.length > 128
            ? rawSenderName.substring(0, 128)
            : rawSenderName;
        final rawFiles = decoded['files'];
        if (rawFiles != null && rawFiles is! List<dynamic>) {
          throw const FormatException('Invalid session manifest');
        }
        final rawList = (rawFiles as List<dynamic>?) ?? const [];
        if (rawList.length > 10000) {
          await _sendJsonError(
            req,
            HttpStatus.requestEntityTooLarge,
            'request_too_large',
          );
          return;
        }
        final files = rawList
            .whereType<Map<dynamic, dynamic>>()
            .map(
              (f) => SessionManifestFile(
                fileName: _sanitizeName((f['name'] ?? '').toString()),
                sizeBytes: (f['sizeBytes'] as num?)?.toInt() ?? 0,
                category: (f['category'] ?? 'File').toString().length > 64
                    ? (f['category'] ?? 'File').toString().substring(0, 64)
                    : (f['category'] ?? 'File').toString(),
              ),
            )
            .where(
              (f) =>
                  f.fileName.isNotEmpty &&
                  f.fileName.length <= 240 &&
                  f.sizeBytes >= 0 &&
                  f.sizeBytes <= _maxUploadBytes,
            )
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
      } catch (_) {
        req.response.statusCode = HttpStatus.badRequest;
        req.response.write(
          jsonEncode({'ok': false, 'error': 'invalid_session_manifest'}),
        );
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
            // No crc32 here on purpose: hashing the whole queue before
            // replying delayed (and with a client timeout could kill)
            // multi-file pulls before the first byte. Integrity comes
            // from per-chunk AEAD + chunk CRC + assembly CRC.
          });
        }
      }
      req.response.headers.contentType = ContentType.json;
      req.response.write(jsonEncode({'files': list}));
      await req.response.close();
      return;
    }

    // 5. Encrypted chunk download only (TD-001 fail-closed): every GET is
    // one AES-GCM chunk (nonce||tag||ciphertext) under an X25519 session,
    // for native peers and the browser portal alike. There is no
    // plaintext full-file or ticket download path.
    if (path == '/api/turbodrop/download' &&
        (req.method == 'GET' || req.method == 'HEAD')) {
      if (req.headers.value('x-turbo-secure-version') != '1') {
        req.response.statusCode = HttpStatus.upgradeRequired;
        req.response.headers.contentType = ContentType.json;
        req.response.write(
          jsonEncode({'ok': false, 'error': 'encrypted_session_required'}),
        );
        await req.response.close();
        return;
      }
      final rawName = req.uri.queryParameters['name'] ?? '';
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

      final secureDownloadId = req.headers.value('x-turbo-download-id') ?? '';
      final secureDownloadSession = _incomingSecureSessions[secureDownloadId];
      if (secureDownloadSession == null ||
          !DateTime.now().isBefore(secureDownloadSession.expiresAt)) {
        _incomingSecureSessions.remove(secureDownloadId);
        req.response.statusCode = HttpStatus.preconditionFailed;
        await req.response.close();
        return;
      }
      if (req.method == 'HEAD') {
        req.response.headers.set('X-Turbo-Secure-Version', '1');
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
        final parsedStart = spec.length == 2 ? int.tryParse(spec[0]) : null;
        final parsedEnd = spec.length == 2 && spec[1].isNotEmpty
            ? int.tryParse(spec[1])
            : null;
        final start = parsedStart ?? -1;
        final end = parsedEnd == null
            ? min(start + _maxChunkBytes - 1, totalLen - 1)
            : min(parsedEnd, totalLen - 1);

        if (parsedStart == null ||
            (spec[1].isNotEmpty && parsedEnd == null) ||
            start < 0 ||
            start >= totalLen ||
            end < start ||
            (end - start + 1) > _maxChunkBytes) {
          req.response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
          req.response.headers.set('Content-Range', 'bytes */$totalLen');
          await req.response.close();
          return;
        }

        final len = end - start + 1;
        final downloadChunkSize =
            int.tryParse(
              req.headers.value('x-turbo-download-chunk-size') ?? '',
            ) ??
            0;
        if (downloadChunkSize < 1 ||
            downloadChunkSize > _maxChunkBytes ||
            start % downloadChunkSize != 0 ||
            len > downloadChunkSize) {
          req.response.statusCode = HttpStatus.badRequest;
          await req.response.close();
          return;
        }
        if (_cancelledTransfers.contains(secureDownloadId)) {
          req.response.statusCode = HttpStatus.gone;
          req.response.headers.set('X-Turbo-Cancelled', '1');
          await req.response.close();
          return;
        }
        // Sender pause: hold the chunk briefly; the receiver retries
        // with backoff, so a longer pause surfaces as reconnecting
        // there instead of a silent hang.
        var pauseWaitedMs = 0;
        while (_pausedTransfers.contains(secureDownloadId) &&
            pauseWaitedMs < 8000 &&
            !_cancelledTransfers.contains(secureDownloadId)) {
          await Future<void>.delayed(const Duration(milliseconds: 250));
          pauseWaitedMs += 250;
        }
        if (_cancelledTransfers.contains(secureDownloadId)) {
          req.response.statusCode = HttpStatus.gone;
          req.response.headers.set('X-Turbo-Cancelled', '1');
          await req.response.close();
          return;
        }
        if (_pausedTransfers.contains(secureDownloadId)) {
          req.response.statusCode = HttpStatus.locked;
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
          final encrypted = await TurboDropPairingCrypto.encryptChunk(
            sessionKey: secureDownloadSession.key,
            plaintext: chunkBytes,
            transferId: secureDownloadId,
            chunkIndex: start ~/ downloadChunkSize,
            cipher: secureDownloadSession.cipher,
          );
          final wireBytes = Uint8List.fromList([
            ...encrypted.nonce,
            ...encrypted.mac,
            ...encrypted.cipherText,
          ]);
          req.response.headers.set('X-Turbo-Secure-Version', '1');
          req.response.headers.contentLength = wireBytes.length;
          req.response.add(wireBytes);
          await req.response.close();
          // Sender panel progress (unique chunks only; retries of the
          // same chunk do not inflate transferred bytes or speed).
          final chunkIndex = start ~/ downloadChunkSize;
          final servedChunks = _servedDownloadChunks.putIfAbsent(
            secureDownloadId,
            () => <int>{},
          );
          final watch = _servedDownloadWatch.putIfAbsent(
            secureDownloadId,
            () => Stopwatch()..start(),
          );
          if (servedChunks.add(chunkIndex)) {
            final servedBytes =
                (_servedDownloadBytes[secureDownloadId] ?? 0) + len;
            _servedDownloadBytes[secureDownloadId] = servedBytes;
            final nowMs = watch.elapsedMilliseconds;
            final lastBytes = _servedDownloadLastBytes[secureDownloadId] ?? 0;
            final lastMs = _servedDownloadLastMs[secureDownloadId] ?? 0;
            var speed = _servedDownloadSpeed[secureDownloadId] ?? 0;
            if (servedBytes > lastBytes && nowMs - lastMs >= 120) {
              final instant =
                  ((servedBytes - lastBytes) / (1024 * 1024)) /
                  ((nowMs - lastMs) / 1000.0);
              speed = speed <= 0 ? instant : speed * 0.55 + instant * 0.45;
              _servedDownloadSpeed[secureDownloadId] = speed;
              _servedDownloadLastBytes[secureDownloadId] = servedBytes;
              _servedDownloadLastMs[secureDownloadId] = nowMs;
            }
            final complete = servedBytes >= totalLen;
            _incomingProgressController.add(
              RealTransferProgress(
                transferId: secureDownloadId,
                fileName: safeName,
                peerName: 'الجهاز المستقبل',
                peerId: '',
                transferredBytes: min(servedBytes, totalLen),
                totalBytes: totalLen,
                speedMBps: complete
                    ? (totalLen / (1024 * 1024)) /
                          max(watch.elapsedMilliseconds / 1000.0, 0.05)
                    : speed,
                activeStreams: complete ? 0 : 1,
                isOutgoing: true,
                isEncrypted: true,
                completed: complete,
              ),
            );
            if (complete) {
              _servedDownloadChunks.remove(secureDownloadId);
              _servedDownloadBytes.remove(secureDownloadId);
              _servedDownloadWatch.remove(secureDownloadId);
              _servedDownloadSpeed.remove(secureDownloadId);
              _servedDownloadLastBytes.remove(secureDownloadId);
              _servedDownloadLastMs.remove(secureDownloadId);
            }
          }
          return;
        } finally {
          await raf.close();
        }
      }

      // No Range header = no chunk addressing = reject (fail closed).
      req.response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
      await req.response.close();
      return;
    }

    // Resume handshake: return only chunk digests that are fully present on disk.
    if (path == '/api/turbodrop/upload-status' && req.method == 'GET') {
      final uploadId = req.uri.queryParameters['uploadId'] ?? '';
      final totalBytes =
          int.tryParse(req.uri.queryParameters['totalBytes'] ?? '') ?? -1;
      final totalChunks =
          int.tryParse(req.uri.queryParameters['totalChunks'] ?? '') ?? 0;
      final chunkSize =
          int.tryParse(req.uri.queryParameters['chunkSize'] ?? '') ?? 0;
      final validId =
          uploadId.isNotEmpty &&
          uploadId.length <= 96 &&
          uploadId.codeUnits.every(
            (unit) =>
                (unit >= 48 && unit <= 57) ||
                (unit >= 65 && unit <= 90) ||
                (unit >= 97 && unit <= 122) ||
                unit == 45 ||
                unit == 95,
          );
      if (!validId ||
          totalBytes < 0 ||
          totalBytes > _maxUploadBytes ||
          totalChunks < 1 ||
          totalChunks > _maxUploadChunks ||
          chunkSize < 1 ||
          chunkSize > _maxChunkBytes ||
          totalChunks != max(1, (totalBytes / chunkSize).ceil())) {
        req.response.statusCode = HttpStatus.badRequest;
        req.response.write(
          jsonEncode({'ok': false, 'error': 'Invalid resume metadata'}),
        );
        await req.response.close();
        return;
      }
      final receipt = await _readValidUploadReceipt(uploadId);
      if (receipt != null) {
        req.response.headers.contentType = ContentType.json;
        req.response.write(
          jsonEncode({
            'ok': true,
            'completed': true,
            'fileName': receipt['originalName'],
            'savedName': receipt['savedName'],
            'sizeBytes': receipt['sizeBytes'],
            'crc32': receipt['crc32'],
          }),
        );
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
      final uploadId =
          req.headers.value('x-turbo-upload-id') ??
          req.uri.queryParameters['uploadId'] ??
          '';
      final totalChunksHeader =
          int.tryParse(req.headers.value('x-turbo-total-chunks') ?? '') ?? 0;
      if (uploadId.isEmpty ||
          uploadId.length > 96 ||
          !RegExp(r'^[a-zA-Z0-9_-]+$').hasMatch(uploadId) ||
          totalChunksHeader < 1 ||
          totalChunksHeader > _maxUploadChunks) {
        req.response.statusCode = HttpStatus.badRequest;
        req.response.write(
          jsonEncode({'ok': false, 'error': 'Invalid upload metadata'}),
        );
        await req.response.close();
        return;
      }
      final chunkIdx = int.tryParse(
        req.headers.value('x-turbo-chunk-index') ??
            req.uri.queryParameters['chunk'] ??
            '',
      );
      final totalBytes = int.tryParse(
        req.headers.value('x-turbo-total-bytes') ?? '',
      );
      final declaredChunkSize = int.tryParse(
        req.headers.value('x-turbo-chunk-size') ?? '',
      );
      if (chunkIdx == null ||
          totalBytes == null ||
          (req.headers.value('x-turbo-chunk-size') != null &&
              (declaredChunkSize == null ||
                  declaredChunkSize < 1 ||
                  declaredChunkSize > _maxChunkBytes ||
                  totalChunksHeader !=
                      max(1, (totalBytes / declaredChunkSize).ceil())))) {
        req.response.statusCode = HttpStatus.badRequest;
        req.response.write(
          jsonEncode({'ok': false, 'error': 'Invalid upload metadata'}),
        );
        await req.response.close();
        return;
      }
      if (totalBytes < 0 ||
          totalBytes > _maxUploadBytes ||
          chunkIdx < 0 ||
          chunkIdx >= totalChunksHeader) {
        req.response.statusCode = HttpStatus.requestEntityTooLarge;
        req.response.write(
          jsonEncode({
            'ok': false,
            'error': 'Upload size or chunk index is outside the allowed limit',
          }),
        );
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
          try {
            await expiredDir.delete(recursive: true);
          } catch (_) {}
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
        req.response.write(
          jsonEncode({'ok': false, 'error': 'Too many active uploads'}),
        );
        await req.response.close();
        return;
      }
      if (!_activeIncomingUploads.contains(uploadId)) {
        // Check actual free space before accepting payload bytes. For resumed
        // transfers, only the still-missing verified chunks count as required.
        final stageDir = Directory(
          '${_storageDir().path}${Platform.pathSeparator}.td_stage_$uploadId',
        );
        var verifiedStagedBytes = 0;
        final expectedChunkSize = max(
          1,
          (totalBytes / totalChunksHeader).ceil(),
        );
        if (await stageDir.exists()) {
          for (var index = 0; index < totalChunksHeader; index++) {
            final part = File(
              '${stageDir.path}${Platform.pathSeparator}chunk_${index.toString().padLeft(6, '0')}.part',
            );
            if (!await part.exists()) continue;
            final expectedLength = totalBytes == 0
                ? 0
                : min(
                    expectedChunkSize,
                    totalBytes - index * expectedChunkSize,
                  );
            final actualLength = await part.length();
            if (expectedLength >= 0 && actualLength == expectedLength) {
              verifiedStagedBytes += actualLength;
            }
          }
        }
        final availableBytes =
            await NativePlatformBridge.getAvailableStorageBytes(
              _storageDir().path,
            );
        final requiredBytes = ReceiverStoragePolicy.requiredFreeBytes(
          totalBytes: totalBytes,
          verifiedStagedBytes: verifiedStagedBytes,
        );
        if (availableBytes != null && availableBytes < requiredBytes) {
          req.response.statusCode = HttpStatus.insufficientStorage;
          req.response.headers.contentType = ContentType.json;
          req.response.write(
            jsonEncode({
              'ok': false,
              'error': 'Insufficient destination storage',
              'requiredBytes': requiredBytes,
              'availableBytes': availableBytes,
            }),
          );
          await req.response.close();
          return;
        }
      }
      // TD-014: do not reserve an active-upload slot until the chunk has
      // passed metadata, size, AEAD and CRC validation; failed chunks must
      // not exhaust the concurrent-upload budget.
      String decodeHeader(String? value, String fallback) {
        if (value == null) return fallback;
        try {
          return Uri.decodeComponent(value);
        } catch (_) {
          return fallback;
        }
      }

      final fileName = _sanitizeName(
        decodeHeader(req.headers.value('x-turbo-file-name'), 'Incoming_File'),
      );
      if (fileName.isEmpty || fileName.length > 240) {
        req.response.statusCode = HttpStatus.badRequest;
        req.response.write(
          jsonEncode({'ok': false, 'error': 'Invalid filename'}),
        );
        await req.response.close();
        return;
      }
      final rawSenderName = decodeHeader(
        req.headers.value('x-turbo-sender-name'),
        'Nearby Device',
      );
      final senderName = rawSenderName.length > 128
          ? rawSenderName.substring(0, 128)
          : rawSenderName;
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
      // Gate above guarantees secure-version + valid session proof;
      // the body is always nonce||tag||ciphertext (TD-001).
      List<int> bytes;
      {
        final secureSession = _incomingSecureSessions[uploadId];
        if (secureSession == null ||
            !DateTime.now().isBefore(secureSession.expiresAt)) {
          _incomingSecureSessions.remove(uploadId);
          req.response.statusCode = HttpStatus.preconditionFailed;
          req.response.headers.contentType = ContentType.json;
          req.response.write(
            jsonEncode({
              'ok': false,
              'error': 'Secure session expired; renegotiate before retry.',
            }),
          );
          await req.response.close();
          return;
        }
        if (wireBytes.length < 28) {
          req.response.statusCode = HttpStatus.badRequest;
          await req.response.close();
          return;
        }
        final nonceKey = wireBytes
            .take(12)
            .map((value) => value.toRadixString(16).padLeft(2, '0'))
            .join();
        final nonceOwner = secureSession.nonceChunks[nonceKey];
        if (nonceOwner != null && nonceOwner != chunkIdx) {
          req.response.statusCode = HttpStatus.conflict;
          req.response.headers.contentType = ContentType.json;
          req.response.write(
            jsonEncode({
              'ok': false,
              'error': 'AEAD nonce reuse across chunk indices rejected.',
            }),
          );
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
            cipher: secureSession.cipher,
          );
          secureSession.nonceChunks[nonceKey] = chunkIdx;
        } catch (_) {
          req.response.statusCode = HttpStatus.badRequest;
          req.response.headers.contentType = ContentType.json;
          req.response.write(
            jsonEncode({
              'ok': false,
              'error': 'Encrypted chunk authentication failed.',
            }),
          );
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

      if (declaredChunkSize != null) {
        final expectedLength = totalBytes == 0
            ? 0
            : min(declaredChunkSize, totalBytes - chunkIdx * declaredChunkSize);
        if (bytes.length != expectedLength) {
          req.response.statusCode = HttpStatus.badRequest;
          req.response.write(
            jsonEncode({'ok': false, 'error': 'Chunk length mismatch'}),
          );
          await req.response.close();
          return;
        }
      }
      // Reserve the active slot synchronously (no await between check and
      // add) now that the chunk is fully validated.
      if (!_activeIncomingUploads.contains(uploadId) &&
          _activeIncomingUploads.length >= _maxConcurrentUploads) {
        req.response.statusCode = HttpStatus.tooManyRequests;
        req.response.write(
          jsonEncode({'ok': false, 'error': 'Too many active uploads'}),
        );
        await req.response.close();
        return;
      }
      _activeIncomingUploads.add(uploadId);
      _incomingUploadTouchedAt[uploadId] = DateTime.now();

      final dir = _storageDir();
      if (!await dir.exists()) {
        await dir.create(recursive: true);
      }
      final stageDir = Directory(
        '${dir.path}${Platform.pathSeparator}.td_stage_$uploadId',
      );
      await stageDir.create(recursive: true);
      final chunkFile = File(
        '${stageDir.path}${Platform.pathSeparator}chunk_${chunkIdx.toString().padLeft(6, '0')}.part',
      );
      // Serialize per-upload accounting and disk writes. Parallel HTTP lanes
      // must not race while replacing chunk lengths or updating aggregate bytes.
      final chunkProgress = await _withIncomingUploadLock(uploadId, () async {
        var chunkLengths = _incomingChunkLengths[uploadId];
        if (chunkLengths == null) {
          // TD-014: after a receiver restart the in-memory counters are
          // empty while staged chunks survive on disk. Rebuild accounting
          // from disk once, so duplicate/reordered retries replace their
          // previous length instead of double-counting or going negative.
          chunkLengths = <int, int>{};
          if (await stageDir.exists()) {
            await for (final entity in stageDir.list(followLinks: false)) {
              if (entity is! File) continue;
              final name = entity.uri.pathSegments.last;
              final match = RegExp(r'^chunk_(\d+)\.part$').firstMatch(name);
              if (match == null) continue;
              final index = int.tryParse(match.group(1)!);
              if (index == null || index < 0 || index >= _maxUploadChunks) {
                continue;
              }
              chunkLengths[index] = await entity.length();
            }
          }
          _incomingChunkLengths[uploadId] = chunkLengths;
          _incomingBytesByUpload[uploadId] = chunkLengths.values.fold<int>(
            0,
            (sum, length) => sum + length,
          );
        }
        if (!chunkLengths.containsKey(chunkIdx) && await chunkFile.exists()) {
          // Per-chunk disk fallback, registered into the map so the
          // aggregate stays the sum of known chunk lengths instead of
          // subtracting a length that was never counted.
          final onDiskLength = await chunkFile.length();
          chunkLengths[chunkIdx] = onDiskLength;
          _incomingBytesByUpload[uploadId] =
              (_incomingBytesByUpload[uploadId] ?? 0) + onDiskLength;
        }
        final knownPreviousLength = chunkLengths[chunkIdx] ?? 0;
        final receivedNow =
            (_incomingBytesByUpload[uploadId] ?? 0) -
            knownPreviousLength +
            bytes.length;
        if (receivedNow < 0 ||
            receivedNow > _maxUploadBytes ||
            (totalBytes > 0 && receivedNow > totalBytes)) {
          return null;
        }
        // Write to a temp file and rename so a crash mid-write cannot
        // leave a torn chunk that later looks complete by length alone.
        final tempChunkFile = File('${chunkFile.path}.tmp');
        await tempChunkFile.writeAsBytes(bytes, flush: true);
        try {
          await tempChunkFile.rename(chunkFile.path);
        } on FileSystemException {
          if (await chunkFile.exists()) await chunkFile.delete();
          await tempChunkFile.rename(chunkFile.path);
        }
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
        req.response.write(
          jsonEncode({
            'ok': false,
            'error': 'Upload exceeds declared size limit',
          }),
        );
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
          activeStreams: min(
            totalChunksHeader,
            min(
              int.tryParse(
                    req.headers.value('x-turbo-parallel-streams') ?? '',
                  ) ??
                  20,
              20,
            ),
          ),
          isOutgoing: false,
          isEncrypted: true,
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
    // Serialized per uploadId: a duplicate/concurrent commit (lost-ack
    // retry) waits, then returns the durable receipt instead of assembling
    // a second copy or racing the staged chunks (TD-014/TD-015).
    if (path == '/api/turbodrop/commit-upload' && req.method == 'POST') {
      String? body;
      Object? decodedRaw;
      try {
        body = await _readBoundedBody(req, 16 * 1024);
        if (body != null) decodedRaw = jsonDecode(body);
      } catch (_) {
        await _sendJsonError(req, HttpStatus.badRequest, 'invalid_commit');
        return;
      }
      if (body == null) {
        await _sendJsonError(
          req,
          HttpStatus.requestEntityTooLarge,
          'request_too_large',
        );
        return;
      }
      if (decodedRaw is! Map<String, dynamic>) {
        await _sendJsonError(req, HttpStatus.badRequest, 'invalid_commit');
        return;
      }
      final uploadId = (decodedRaw['uploadId'] ?? '').toString();
      if (uploadId.isEmpty ||
          uploadId.length > 96 ||
          !RegExp(r'^[a-zA-Z0-9_-]+$').hasMatch(uploadId)) {
        req.response.statusCode = HttpStatus.badRequest;
        req.response.write(
          jsonEncode({'ok': false, 'error': 'Invalid upload ID'}),
        );
        await req.response.close();
        return;
      }
      // Serialized per uploadId (TD-014/015): duplicate/concurrent
      // commits and chunk-vs-commit races cannot assemble torn files or
      // double-count receipts; a retry returns the durable receipt.
      await _withIncomingUploadLock(
        uploadId,
        () => _handleCommitUpload(req, body!),
      );
      return;
    }

    // 8. T4 batch resume check: one request reports which of up to 8192
    // small files are already committed (verified receipt) or staged
    // (single chunk stored), so a retry resends only what is missing.
    // TD-001 fail-closed: batch routes are payload routes. Native and
    // browser-portal callers alike must present an X25519 session proof
    // over the body hash; cookie/token-only requests were rejected with
    // HTTP 426 at the auth gate above. There is no plaintext batch path.
    if (path == '/api/turbodrop/batch-status' && req.method == 'POST') {
      try {
        if (req.contentLength > SmallFileBatchLimits.maxStatusBodyBytes) {
          req.response.statusCode = HttpStatus.requestEntityTooLarge;
          await req.response.close();
          return;
        }
        final bodyBuffer = BytesBuilder(copy: false);
        var bodyLength = 0;
        await for (final part in req) {
          bodyLength += part.length;
          if (bodyLength > SmallFileBatchLimits.maxStatusBodyBytes) {
            req.response.statusCode = HttpStatus.requestEntityTooLarge;
            await req.response.close();
            return;
          }
          bodyBuffer.add(part);
        }
        final bodyBytes = bodyBuffer.takeBytes();
        final actualSha = (await Sha256().hash(bodyBytes)).bytes
            .map((b) => b.toRadixString(16).padLeft(2, '0'))
            .join();
        if (!_constantTimeEquals(
          actualSha,
          req.headers.value('x-turbo-batch-sha256') ?? '',
        )) {
          await _sendUnauthorized(req);
          return;
        }
        final decoded = jsonDecode(utf8.decode(bodyBytes));
        final rawFiles = decoded is Map<String, dynamic>
            ? decoded['files']
            : null;
        if (rawFiles is! List ||
            rawFiles.length > SmallFileBatchLimits.maxStatusFiles) {
          req.response.statusCode = HttpStatus.badRequest;
          req.response.write(
            jsonEncode({'ok': false, 'error': 'Invalid batch status request'}),
          );
          await req.response.close();
          return;
        }
        final committed = <String>[];
        final staged = <String>[];
        // Bounded parallelism: receipt validation streams each saved
        // file's CRC, which must not serialize 5000 times.
        for (var base = 0; base < rawFiles.length; base += 64) {
          final slice = rawFiles.sublist(base, min(base + 64, rawFiles.length));
          final outcomes = await Future.wait(
            slice.map((raw) async {
              if (raw is! Map<String, dynamic>) return null;
              final uploadId = (raw['id'] ?? '').toString();
              final fileName = _sanitizeName((raw['name'] ?? '').toString());
              final sizeBytes = (raw['size'] as num?)?.toInt() ?? -1;
              final crc32Hex = (raw['crc'] ?? '').toString().toUpperCase();
              if (!RegExp(r'^[A-Za-z0-9_-]{1,96}$').hasMatch(uploadId) ||
                  fileName.isEmpty ||
                  !SmallFileBatchLimits.isSmallFile(sizeBytes) ||
                  !RegExp(r'^[0-9A-F]{8}$').hasMatch(crc32Hex)) {
                return null;
              }
              final receipt = await _readValidUploadReceipt(uploadId);
              if (receipt != null &&
                  receipt['originalName'] == fileName &&
                  receipt['sizeBytes'] == sizeBytes &&
                  (receipt['crc32'] ?? '').toString().toUpperCase() ==
                      crc32Hex) {
                return (uploadId: uploadId, state: 'committed');
              }
              final stagedChunk = File(
                '${_storageDir().path}${Platform.pathSeparator}.td_stage_$uploadId'
                '${Platform.pathSeparator}chunk_000000.part',
              );
              if (await stagedChunk.exists() &&
                  await stagedChunk.length() == sizeBytes &&
                  await _streamFileCrc32(stagedChunk) == crc32Hex) {
                return (uploadId: uploadId, state: 'staged');
              }
              return null;
            }),
          );
          for (final outcome in outcomes) {
            if (outcome == null) continue;
            if (outcome.state == 'committed') {
              committed.add(outcome.uploadId);
            } else {
              staged.add(outcome.uploadId);
            }
          }
        }
        req.response.headers.contentType = ContentType.json;
        req.response.write(
          jsonEncode({'ok': true, 'committed': committed, 'staged': staged}),
        );
      } catch (_) {
        req.response.statusCode = HttpStatus.badRequest;
        req.response.headers.contentType = ContentType.json;
        req.response.write(
          jsonEncode({'ok': false, 'error': 'Invalid batch status request'}),
        );
      }
      await req.response.close();
      return;
    }

    // 9. T4 batch upload: manifest + concatenated bodies in one request.
    // Each file is AEAD-decrypted, CRC-verified, archive-checked,
    // atomically renamed and receipted independently; the response
    // carries a per-file result so one bad file never fails its mates
    // and a retry resends only the failures.
    if (path == '/api/turbodrop/batch-upload' && req.method == 'POST') {
      final secure = req.headers.value('x-turbo-secure-version') == '1';
      if (req.contentLength > SmallFileBatchLimits.maxBatchBodyBytes) {
        req.response.statusCode = HttpStatus.requestEntityTooLarge;
        await req.response.close();
        return;
      }
      final bodyBuffer = BytesBuilder(copy: false);
      var bodyLength = 0;
      var exceeded = false;
      await for (final part in req) {
        bodyLength += part.length;
        if (bodyLength > SmallFileBatchLimits.maxBatchBodyBytes) {
          exceeded = true;
          break;
        }
        bodyBuffer.add(part);
      }
      if (exceeded) {
        req.response.statusCode = HttpStatus.requestEntityTooLarge;
        await req.response.close();
        return;
      }
      final DecodedSmallBatch batch;
      try {
        batch = decodeSmallBatchFrame(bodyBuffer.takeBytes());
      } catch (_) {
        req.response.statusCode = HttpStatus.badRequest;
        req.response.headers.contentType = ContentType.json;
        req.response.write(
          jsonEncode({'ok': false, 'error': 'Invalid batch frame'}),
        );
        await req.response.close();
        return;
      }
      // TD-001 fail-closed: only AEAD-sealed batches under the secure
      // session they claim are accepted (native and browser portal
      // alike). An unsealed manifest is a downgrade attempt: 426.
      if (!batch.sealed || !secure) {
        req.response.statusCode = HttpStatus.upgradeRequired;
        req.response.headers.contentType = ContentType.json;
        req.response.write(
          jsonEncode({'ok': false, 'error': 'encrypted_session_required'}),
        );
        await req.response.close();
        return;
      }
      if (req.headers.value('x-turbo-upload-id') != batch.batchId) {
        await _sendUnauthorized(req);
        return;
      }
      ({
        SecretKey key,
        TurboChunkCipher cipher,
        DateTime expiresAt,
        Map<String, int> nonceChunks,
      })?
      secureSession;
      if (secure) {
        final manifestSha = (await Sha256().hash(batch.manifestBytes)).bytes
            .map((b) => b.toRadixString(16).padLeft(2, '0'))
            .join();
        if (!_constantTimeEquals(
          manifestSha,
          req.headers.value('x-turbo-batch-sha256') ?? '',
        )) {
          await _sendUnauthorized(req);
          return;
        }
        secureSession = _incomingSecureSessions[batch.batchId];
        if (secureSession == null ||
            !DateTime.now().isBefore(secureSession.expiresAt)) {
          _incomingSecureSessions.remove(batch.batchId);
          req.response.statusCode = HttpStatus.preconditionFailed;
          req.response.headers.contentType = ContentType.json;
          req.response.write(
            jsonEncode({
              'ok': false,
              'error': 'Secure session expired; renegotiate before retry.',
            }),
          );
          await req.response.close();
          return;
        }
      }
      // One active-upload slot per batch session, refcounted across its
      // parallel batch requests.
      final refs = _activeBatchUploadRefs[batch.batchId] ?? 0;
      if (refs == 0 &&
          !_activeIncomingUploads.contains(batch.batchId) &&
          _activeIncomingUploads.length >= _maxConcurrentUploads) {
        req.response.statusCode = HttpStatus.tooManyRequests;
        req.response.headers.set(HttpHeaders.retryAfterHeader, '2');
        req.response.headers.contentType = ContentType.json;
        req.response.write(
          jsonEncode({'ok': false, 'error': 'Too many active uploads'}),
        );
        await req.response.close();
        return;
      }
      _activeBatchUploadRefs[batch.batchId] = refs + 1;
      _activeIncomingUploads.add(batch.batchId);
      _incomingUploadTouchedAt[batch.batchId] = DateTime.now();
      try {
        final dir = _storageDir();
        if (!await dir.exists()) {
          await dir.create(recursive: true);
        }
        // Storage gate once per batch instead of once per file.
        final batchPlainBytes = batch.entries.fold<int>(
          0,
          (sum, e) => sum + e.sizeBytes,
        );
        final availableBytes =
            await NativePlatformBridge.getAvailableStorageBytes(dir.path);
        final requiredBytes = ReceiverStoragePolicy.requiredFreeBytes(
          totalBytes: batchPlainBytes,
          verifiedStagedBytes: 0,
        );
        if (availableBytes != null && availableBytes < requiredBytes) {
          req.response.statusCode = HttpStatus.insufficientStorage;
          req.response.headers.contentType = ContentType.json;
          req.response.write(
            jsonEncode({
              'ok': false,
              'error': 'Insufficient destination storage',
              'requiredBytes': requiredBytes,
              'availableBytes': availableBytes,
            }),
          );
          await req.response.close();
          return;
        }

        final results = <Map<String, dynamic>>[];
        for (var i = 0; i < batch.entries.length; i++) {
          final entry = batch.entries[i];
          final fileName = _sanitizeName(entry.fileName);
          Map<String, dynamic> failure(String message) => {
            'id': entry.uploadId,
            'ok': false,
            'error': message,
          };
          if (fileName.isEmpty || fileName.length > 240) {
            results.add(failure('Invalid filename'));
            continue;
          }
          try {
            // Idempotent per file: a verified receipt means this exact
            // file already landed; never create a duplicate copy.
            final receipt = await _readValidUploadReceipt(entry.uploadId);
            if (receipt != null &&
                receipt['originalName'] == fileName &&
                receipt['sizeBytes'] == entry.sizeBytes &&
                (receipt['crc32'] ?? '').toString().toUpperCase() ==
                    entry.crc32Hex) {
              results.add({
                'id': entry.uploadId,
                'ok': true,
                'crc': entry.crc32Hex,
                'savedName': receipt['savedName'],
                'already': true,
              });
              continue;
            }

            final List<int> bytes;
            if (entry.staged) {
              final stagedChunk = File(
                '${dir.path}${Platform.pathSeparator}.td_stage_${entry.uploadId}'
                '${Platform.pathSeparator}chunk_000000.part',
              );
              if (!await stagedChunk.exists()) {
                results.add(
                  failure('Staged chunk is missing; resend the file body.'),
                );
                continue;
              }
              bytes = await stagedChunk.readAsBytes();
            } else {
              final session = secureSession;
              if (session == null) {
                results.add(
                  failure('Secure session expired; renegotiate before retry.'),
                );
                continue;
              }
              final wire = batch.bodies[i];
              final nonceKey = wire
                  .take(12)
                  .map((value) => value.toRadixString(16).padLeft(2, '0'))
                  .join();
              final nonceOwner = session.nonceChunks[nonceKey];
              if (nonceOwner != null && nonceOwner != entry.index) {
                results.add(failure('AEAD nonce reuse across files rejected.'));
                continue;
              }
              try {
                bytes = await TurboDropPairingCrypto.decryptChunk(
                  sessionKey: session.key,
                  encrypted: EncryptedTransferChunk(
                    nonce: wire.sublist(0, 12),
                    mac: wire.sublist(12, 28),
                    cipherText: wire.sublist(28),
                  ),
                  transferId: entry.uploadId,
                  chunkIndex: entry.index,
                  cipher: session.cipher,
                );
              } catch (_) {
                results.add(failure('Encrypted file authentication failed.'));
                continue;
              }
              session.nonceChunks[nonceKey] = entry.index;
            }
            if (bytes.length != entry.sizeBytes ||
                Crc32.hex(bytes) != entry.crc32Hex) {
              results.add(failure('CRC32 mismatch; file not stored.'));
              continue;
            }

            final partFile = File(
              '${dir.path}${Platform.pathSeparator}.${entry.uploadId}.tdpart',
            );
            await partFile.writeAsBytes(bytes, flush: true);
            final archiveValid =
                await ArchiveIntegrityValidator.verifyFileIntegrity(
                  partFile,
                  expectedSize: entry.sizeBytes,
                );
            if (!archiveValid) {
              await partFile.delete();
              results.add(
                failure('Archive ZIP/APK structural integrity check failed'),
              );
              continue;
            }
            // Destination allocation + rename + receipt under one lock:
            // parallel batches must not race onto the same final name.
            final savedName = await _withKeyedLock(
              _destinationCommitLocks,
              'destination',
              () async {
                final finalFile = await _availableDestinationFile(
                  dir,
                  fileName,
                );
                await partFile.rename(finalFile.path);
                try {
                  await _writeUploadReceipt(
                    uploadId: entry.uploadId,
                    originalName: fileName,
                    savedName: finalFile.uri.pathSegments.last,
                    sizeBytes: entry.sizeBytes,
                    crc32: entry.crc32Hex,
                  );
                } catch (_) {
                  try {
                    if (await finalFile.exists()) await finalFile.delete();
                  } catch (_) {}
                  rethrow;
                }
                return finalFile.uri.pathSegments.last;
              },
            );
            final stageDir = Directory(
              '${dir.path}${Platform.pathSeparator}.td_stage_${entry.uploadId}',
            );
            try {
              if (await stageDir.exists()) {
                await stageDir.delete(recursive: true);
              }
            } catch (_) {}
            _receivedCount++;
            _incomingProgressController.add(
              RealTransferProgress(
                transferId: entry.uploadId,
                fileName: savedName,
                peerName: batch.senderName,
                transferredBytes: entry.sizeBytes,
                totalBytes: entry.sizeBytes,
                speedMBps: 0,
                activeStreams: 0,
                isOutgoing: false,
                isEncrypted: batch.sealed,
                completed: true,
              ),
            );
            _fileController.add(
              IncomingWebFile(
                fileName: savedName,
                sizeBytes: entry.sizeBytes,
                savedPath: '${dir.path}${Platform.pathSeparator}$savedName',
                checksumHex: entry.crc32Hex,
                senderName: batch.senderName,
                vaultToVault: batch.vaultToVault,
              ),
            );
            results.add({
              'id': entry.uploadId,
              'ok': true,
              'crc': entry.crc32Hex,
              'savedName': savedName,
            });
          } catch (_) {
            results.add(failure('Could not store file.'));
          }
        }
        req.response.headers.contentType = ContentType.json;
        req.response.write(
          jsonEncode({
            'ok': results.every((r) => r['ok'] == true),
            'results': results,
          }),
        );
        await req.response.close();
        return;
      } finally {
        final remaining = (_activeBatchUploadRefs[batch.batchId] ?? 1) - 1;
        if (remaining <= 0) {
          _activeBatchUploadRefs.remove(batch.batchId);
          _activeIncomingUploads.remove(batch.batchId);
          _incomingUploadTouchedAt.remove(batch.batchId);
        } else {
          _activeBatchUploadRefs[batch.batchId] = remaining;
        }
      }
    }

    req.response.statusCode = HttpStatus.notFound;
    await req.response.close();
  }

  Future<void> _handleCommitUpload(HttpRequest req, String body) async {
    final decoded = jsonDecode(body) as Map<String, dynamic>;
    final uploadId = (decoded['uploadId'] ?? '').toString();
    final rawFileName = (decoded['fileName'] ?? '').toString();
    final fileName = _sanitizeName(rawFileName);
    if (req.headers.value('x-turbo-upload-id') != uploadId) {
      req.response.statusCode = HttpStatus.badRequest;
      await req.response.close();
      return;
    }
    if (uploadId.isEmpty ||
        uploadId.length > 96 ||
        !RegExp(r'^[a-zA-Z0-9_-]+$').hasMatch(uploadId) ||
        fileName.isEmpty ||
        fileName.length > 240) {
      req.response.statusCode = HttpStatus.badRequest;
      req.response.write(
        jsonEncode({'ok': false, 'error': 'Invalid upload ID or filename'}),
      );
      await req.response.close();
      return;
    }
    final senderName = (decoded['senderName'] ?? 'Nearby Device').toString();
    final vaultToVault = decoded['vaultToVault'] == true;
    final totalChunks = (decoded['totalChunks'] as num?)?.toInt() ?? 0;
    final expectedTotalBytes = (decoded['totalBytes'] as num?)?.toInt();
    final commitContext = [
      Uri.encodeComponent(rawFileName),
      Uri.encodeComponent(senderName),
      '$totalChunks',
      '${expectedTotalBytes ?? ''}',
      (decoded['expectedCrc32'] ?? '').toString().toUpperCase(),
      '${(decoded['parallelStreams'] as num?)?.toInt() ?? 0}',
      vaultToVault ? '1' : '0',
    ].join('|');
    if (req.headers.value('x-turbo-commit-context') != commitContext) {
      req.response.statusCode = HttpStatus.badRequest;
      await req.response.close();
      return;
    }
    if (totalChunks < 1 ||
        totalChunks > _maxUploadChunks ||
        (expectedTotalBytes != null &&
            (expectedTotalBytes < 0 || expectedTotalBytes > _maxUploadBytes))) {
      req.response.statusCode = HttpStatus.badRequest;
      req.response.write(
        jsonEncode({'ok': false, 'error': 'Invalid commit size metadata'}),
      );
      await req.response.close();
      return;
    }
    // The active slot is freed up front (still under the per-upload
    // commit lock); a failed commit retains staged chunks for retry
    // without holding one of the concurrent-upload slots.
    _activeIncomingUploads.remove(uploadId);

    final dir = _storageDir();
    final receipt = await _readValidUploadReceipt(uploadId);
    final requestedCrc = (decoded['expectedCrc32'] ?? '')
        .toString()
        .toUpperCase();
    if (receipt != null &&
        receipt['originalName'] == fileName &&
        (expectedTotalBytes == null ||
            receipt['sizeBytes'] == expectedTotalBytes) &&
        (requestedCrc.isEmpty || receipt['crc32'] == requestedCrc)) {
      final receiptSavedName = receipt['savedName'].toString();
      final receiptSavedPath =
          '${dir.path}${Platform.pathSeparator}$receiptSavedName';
      req.response.statusCode = HttpStatus.ok;
      req.response.headers.contentType = ContentType.json;
      req.response.write(
        jsonEncode({
          'ok': true,
          'savedPath': receiptSavedPath,
          'fileName': receiptSavedName,
          'sizeBytes': receipt['sizeBytes'],
          'crc32': receipt['crc32'],
          'alreadyCommitted': true,
        }),
      );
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

    // Preflight staged sizes so a missing/oversized chunk set is
    // rejected before duplicating bytes into the assembly file.
    var stagedBytes = 0;
    for (var i = 0; i < totalChunks; i++) {
      final cf = File(
        '${stageDir.path}${Platform.pathSeparator}chunk_${i.toString().padLeft(6, '0')}.part',
      );
      if (!await cf.exists()) {
        req.response.statusCode = HttpStatus.conflict;
        req.response.write(
          jsonEncode({'ok': false, 'error': 'Missing chunk $i'}),
        );
        await req.response.close();
        return;
      }
      stagedBytes += await cf.length();
      if (stagedBytes > _maxUploadBytes ||
          (expectedTotalBytes != null && stagedBytes > expectedTotalBytes)) {
        req.response.statusCode = HttpStatus.requestEntityTooLarge;
        req.response.write(
          jsonEncode({
            'ok': false,
            'error': 'Upload exceeds declared size limit',
          }),
        );
        await req.response.close();
        return;
      }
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
    } catch (_) {
      try {
        if (await partFile.exists()) await partFile.delete();
      } catch (_) {}
      rethrow;
    } finally {
      await sink.close();
    }

    if (totalLen > _maxUploadBytes ||
        (expectedTotalBytes != null && totalLen != expectedTotalBytes)) {
      await partFile.delete();
      req.response.statusCode = HttpStatus.requestEntityTooLarge;
      req.response.write(
        jsonEncode({'ok': false, 'error': 'Upload exceeds 10 GiB limit'}),
      );
      await req.response.close();
      return;
    }

    final fullCrc = crcState.toRadixString(16).padLeft(8, '0').toUpperCase();
    final expectedCrc = (decoded['expectedCrc32'] ?? '')
        .toString()
        .toUpperCase();
    if (expectedCrc.isNotEmpty && expectedCrc != fullCrc) {
      await partFile.delete();
      req.response.statusCode = HttpStatus.conflict;
      req.response.headers.contentType = ContentType.json;
      req.response.write(
        jsonEncode({
          'ok': false,
          'error':
              'Full-file CRC32 mismatch; staged chunks are retained for retry',
          'expectedCrc32': expectedCrc,
          'actualCrc32': fullCrc,
        }),
      );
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

    // Claim the destination name, rename and receipt atomically with
    // respect to other uploads: two concurrent same-named uploads must
    // land as two files, never overwrite each other (TD-015). Commit the
    // payload before publishing its durable success receipt; if receipt
    // persistence fails, roll the payload back and retain staged chunks so
    // the sender can safely retry without a false-success record.
    final finalFile = await _withKeyedLock(
      _destinationCommitLocks,
      'destination',
      () async {
        final claimed = await _availableDestinationFile(dir, fileName);
        await partFile.rename(claimed.path);
        try {
          await _writeUploadReceipt(
            uploadId: uploadId,
            originalName: fileName,
            savedName: claimed.uri.pathSegments.last,
            sizeBytes: totalLen,
            crc32: fullCrc,
          );
        } catch (_) {
          try {
            if (await claimed.exists()) await claimed.delete();
          } catch (_) {}
          rethrow;
        }
        return claimed;
      },
    );
    try {
      await stageDir.delete(recursive: true);
    } catch (_) {}

    _receivedCount++;

    final watch = _incomingWatchByUpload.remove(uploadId);
    _incomingBytesByUpload.remove(uploadId);
    _incomingChunkLengths.remove(uploadId);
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
  }

  /// Apple-style Mobile-First Bidirectional iPhone Safari & Web Bridge Portal:
  /// - Works directly inside iPhone Safari (ZERO App Store install, 0 MB 4G data!)
  /// - TD-001: payload is encrypted end to end between browser and this
  ///   server: ephemeral X25519 + HKDF-SHA256 session key, AES-256-GCM
  ///   per chunk with transfer/chunk AAD, HMAC-authenticated handshake
  ///   and per-request proofs, fail closed (no plaintext fallback).
  ///   crypto.subtle is unavailable on http:// LAN origins in Safari
  ///   (not a secure context), so the page carries a pure-JS
  ///   implementation of the same primitives and uses subtle for
  ///   AES-GCM only when a secure context provides it.
  /// - Residual limits (disclosed in-page): the page itself is delivered
  ///   over local HTTP, so an active MITM on an untrusted network could
  ///   substitute it; file names/sizes (metadata) are not encrypted.
  String _buildIphoneAndWebDropPortalHtml(String deviceName) {
    final safeName = htmlEscape.convert(deviceName);
    final webSecretB64 = base64Url.encode(_webCryptoSecret);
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
<div style="background:#7f1d1d;color:#fff;padding:12px 16px;font-family:sans-serif;font-size:15px;line-height:1.6">
🔒 محتوى الملفات في مسار المتصفح/الآيفون مشفّر الآن (X25519 + AES-256-GCM لكل شريحة)، لكن الصفحة نفسها تُسلَّم عبر HTTP محلي وليس HTTPS: استخدمها بس على هوت سبوت الجهاز أو واي فاي تثق فيه، ومتستخدمهاش على شبكة عامة.
</div>
<div class="wrap">
  <div class="hero">
    <h1>⚡ TurboDrop • بوابة الآيفون 🍎</h1>
    <p>متصل محلياً بجهاز: <b>$safeName</b><br>نقل فائق السرعة بين iPhone و Android بدون إنترنت وبدون استهلاك باقة.</p>
    <span class="badge">🔒 تشفير AES-256-GCM لكل شريحة • 0 MB Data</span>
  </div>

  <div class="card" role="alert" aria-live="polite" style="border-color:#F59E0B;background:#2A1B0A">
    <h2 style="color:#FBBF24">⚠️ تنبيه أمان الاتصال</h2>
    <p class="hint" style="color:#FDE68A">محتوى الملفات مشفّر أثناء مروره على الشبكة (تبادل مفاتيح X25519 موثّق + AES-256-GCM لكل شريحة، ويتوقف النقل تماماً لو فشل التشفير). لكن الصفحة نفسها تصل عبر HTTP وليس HTTPS، وأسماء الملفات وأحجامها ظاهرة على الشبكة المحلية، ومهاجم نشط على شبكة غير موثوقة قد يستبدل الصفحة. استخدم هوت سبوت الجهاز أو شبكة موثوقة فقط، ولا ترسل كلمات مرور أو ملفات شديدة الحساسية عبر شبكة عامة.</p>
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
/* TurboDrop web-portal cryptography (pure JS fallback).
   WebCrypto subtle is unavailable on http:// LAN origins in Safari
   (not a secure context), so the portal cannot rely on it. This module
   implements exactly the primitives the Dart server already speaks:
   X25519 (RFC 7748) + HKDF-SHA256 + HMAC-SHA256 + AES-256-GCM with AAD.
   When crypto.subtle IS available (secure context) the portal uses it
   for AES-GCM only; key agreement/HKDF/HMAC stay on this code path so
   there is one handshake implementation to audit. */
const TD = (() => {
  const te = new TextEncoder();
  const utf8 = s => te.encode(s);
  function randomBytes(n){
    const out = new Uint8Array(n);
    if (!globalThis.crypto || !crypto.getRandomValues) throw new Error('secure random unavailable');
    crypto.getRandomValues(out);
    return out;
  }
  function b64urlEncode(bytes){
    let s='';
    for (let i=0;i<bytes.length;i+=0x8000) s += String.fromCharCode.apply(null, bytes.subarray(i,i+0x8000));
    return btoa(s).replace(/\\+/g,'-').replace(/\\//g,'_').replace(/=+\$/,'');
  }
  function b64urlDecode(str){
    const s = String(str).replace(/-/g,'+').replace(/_/g,'/');
    const pad = s.length % 4 ? '='.repeat(4 - (s.length % 4)) : '';
    const bin = atob(s + pad);
    const out = new Uint8Array(bin.length);
    for (let i=0;i<bin.length;i++) out[i] = bin.charCodeAt(i);
    return out;
  }
  function concatBytes(parts){
    let len=0; for (const p of parts) len+=p.length;
    const out=new Uint8Array(len); let off=0;
    for (const p of parts){ out.set(p,off); off+=p.length; }
    return out;
  }
  function timingSafeEqualStr(a,b){
    if (a.length!==b.length) return false;
    let d=0; for (let i=0;i<a.length;i++) d |= a.charCodeAt(i)^b.charCodeAt(i);
    return d===0;
  }

  /* ---- SHA-256 (FIPS 180-4) ---- */
  const SHA_K = new Uint32Array([
    0x428a2f98,0x71374491,0xb5c0fbcf,0xe9b5dba5,0x3956c25b,0x59f111f1,0x923f82a4,0xab1c5ed5,
    0xd807aa98,0x12835b01,0x243185be,0x550c7dc3,0x72be5d74,0x80deb1fe,0x9bdc06a7,0xc19bf174,
    0xe49b69c1,0xefbe4786,0x0fc19dc6,0x240ca1cc,0x2de92c6f,0x4a7484aa,0x5cb0a9dc,0x76f988da,
    0x983e5152,0xa831c66d,0xb00327c8,0xbf597fc7,0xc6e00bf3,0xd5a79147,0x06ca6351,0x14292967,
    0x27b70a85,0x2e1b2138,0x4d2c6dfc,0x53380d13,0x650a7354,0x766a0abb,0x81c2c92e,0x92722c85,
    0xa2bfe8a1,0xa81a664b,0xc24b8b70,0xc76c51a3,0xd192e819,0xd6990624,0xf40e3585,0x106aa070,
    0x19a4c116,0x1e376c08,0x2748774c,0x34b0bcb5,0x391c0cb3,0x4ed8aa4a,0x5b9cca4f,0x682e6ff3,
    0x748f82ee,0x78a5636f,0x84c87814,0x8cc70208,0x90befffa,0xa4506ceb,0xbef9a3f7,0xc67178f2]);
  function sha256(msg){
    const H = new Uint32Array([0x6a09e667,0xbb67ae85,0x3c6ef372,0xa54ff53a,0x510e527f,0x9b05688c,0x1f83d9ab,0x5be0cd19]);
    const bitLen = msg.length * 8;
    const paddedLen = ((msg.length + 9 + 63) >> 6) << 6;
    const buf = new Uint8Array(paddedLen);
    buf.set(msg); buf[msg.length] = 0x80;
    const dv = new DataView(buf.buffer);
    dv.setUint32(paddedLen-4, bitLen >>> 0);
    dv.setUint32(paddedLen-8, Math.floor(bitLen / 4294967296));
    const w = new Uint32Array(64);
    const rotr = (x,n) => (x>>>n) | (x<<(32-n));
    for (let off=0; off<paddedLen; off+=64){
      for (let i=0;i<16;i++) w[i]=dv.getUint32(off+i*4);
      for (let i=16;i<64;i++){
        const s0 = rotr(w[i-15],7)^rotr(w[i-15],18)^(w[i-15]>>>3);
        const s1 = rotr(w[i-2],17)^rotr(w[i-2],19)^(w[i-2]>>>10);
        w[i] = (w[i-16]+s0+w[i-7]+s1)|0;
      }
      let a=H[0],b=H[1],c=H[2],d=H[3],e=H[4],f=H[5],g=H[6],h=H[7];
      for (let i=0;i<64;i++){
        const S1=rotr(e,6)^rotr(e,11)^rotr(e,25);
        const ch=(e&f)^(~e&g);
        const t1=(h+S1+ch+SHA_K[i]+w[i])|0;
        const S0=rotr(a,2)^rotr(a,13)^rotr(a,22);
        const maj=(a&b)^(a&c)^(b&c);
        const t2=(S0+maj)|0;
        h=g;g=f;f=e;e=(d+t1)|0;d=c;c=b;b=a;a=(t1+t2)|0;
      }
      H[0]=(H[0]+a)|0;H[1]=(H[1]+b)|0;H[2]=(H[2]+c)|0;H[3]=(H[3]+d)|0;
      H[4]=(H[4]+e)|0;H[5]=(H[5]+f)|0;H[6]=(H[6]+g)|0;H[7]=(H[7]+h)|0;
    }
    const out=new Uint8Array(32); const odv=new DataView(out.buffer);
    for (let i=0;i<8;i++) odv.setUint32(i*4,H[i]);
    return out;
  }
  function hmacSha256(key,msg){
    let k = key.length>64 ? sha256(key) : key;
    const ipad=new Uint8Array(64), opad=new Uint8Array(64);
    for (let i=0;i<64;i++){ const b=i<k.length?k[i]:0; ipad[i]=b^0x36; opad[i]=b^0x5c; }
    return sha256(concatBytes([opad, sha256(concatBytes([ipad,msg]))]));
  }
  function hkdfSha256(ikm,salt,info,length){
    const prk = hmacSha256(salt.length?salt:new Uint8Array(32), ikm);
    const out=new Uint8Array(length); let t=new Uint8Array(0), off=0, counter=1;
    while (off<length){
      t = hmacSha256(prk, concatBytes([t,info,new Uint8Array([counter++])]));
      const take=Math.min(32,length-off); out.set(t.subarray(0,take),off); off+=take;
    }
    return out;
  }
  const proofB64 = (keyBytes,transcript) => b64urlEncode(hmacSha256(keyBytes,utf8(transcript)));

  /* ---- X25519 (RFC 7748), BigInt Montgomery ladder ---- */
  const P25519 = (1n<<255n)-19n;
  const A24 = 121665n;
  function leToBigInt(bytes){ let v=0n; for (let i=bytes.length-1;i>=0;i--) v=(v<<8n)|BigInt(bytes[i]); return v; }
  function bigIntToLe(v,len){ const out=new Uint8Array(len); for (let i=0;i<len;i++){ out[i]=Number(v&0xffn); v>>=8n; } return out; }
  const modP = v => { v%=P25519; return v<0n?v+P25519:v; };
  function x25519(privateKey, publicKey){
    if (privateKey.length!==32||publicKey.length!==32) throw new Error('invalid X25519 key length');
    const k=new Uint8Array(privateKey);
    k[0]&=248; k[31]&=127; k[31]|=64;
    const n=leToBigInt(k);
    const uBytes=new Uint8Array(publicKey); uBytes[31]&=127;
    const x1=modP(leToBigInt(uBytes));
    let x2=1n,z2=0n,x3=x1,z3=1n,swap=0n;
    for (let t=254;t>=0;t--){
      const kt=(n>>BigInt(t))&1n;
      swap^=kt;
      if (swap){ [x2,x3]=[x3,x2]; [z2,z3]=[z3,z2]; }
      swap=kt;
      const A=modP(x2+z2), AA=modP(A*A), B=modP(x2-z2), BB=modP(B*B);
      const E=modP(AA-BB), C=modP(x3+z3), D=modP(x3-z3);
      const DA=modP(D*A), CB=modP(C*B);
      x3=modP((DA+CB)*(DA+CB));
      z3=modP(x1*modP((DA-CB)*(DA-CB)));
      x2=modP(AA*BB);
      z2=modP(E*modP(AA+A24*E));
    }
    if (swap){ [x2,x3]=[x3,x2]; [z2,z3]=[z3,z2]; }
    // Fermat inverse z2^(p-2)
    let inv=1n, base=z2, exp=P25519-2n;
    while (exp>0n){ if (exp&1n) inv=modP(inv*base); base=modP(base*base); exp>>=1n; }
    const shared=bigIntToLe(modP(x2*inv),32);
    if (shared.every(b=>b===0)) throw new Error('X25519 small-order public key rejected');
    return shared;
  }
  const X25519_BASE = (()=>{ const b=new Uint8Array(32); b[0]=9; return b; })();

  /* ---- AES-256 (FIPS 197), T-table encryption only (GCM is CTR mode) ---- */
  const SBOX=(()=>{ 
    // Generate S-box: GF(2^8) inverse + affine transform (no typed table).
    const p=new Uint8Array(256), q=new Uint8Array(256); let x=1,y=1;
    do { x^=(x<<1)^(x&0x80?0x1b:0); x&=0xff; y^=y<<1; y^=y<<2; y^=y<<4; y&=0xff; if(y&0x80)y^=0x09; y&=0xff; p[x]=y; q[y]=x; } while(x!==1);
    const s=new Uint8Array(256); s[0]=0x63;
    for (let i=1;i<256;i++){ let v=q[i], r=v; for(let j=0;j<4;j++){ v=((v<<1)|(v>>7))&0xff; r^=v; } s[i]=(r^0x63)&0xff; }
    return s;
  })();
  const xtime=v=>((v<<1)^(v&0x80?0x1b:0))&0xff;
  const TE0=new Uint32Array(256),TE1=new Uint32Array(256),TE2=new Uint32Array(256),TE3=new Uint32Array(256);
  for (let i=0;i<256;i++){
    const s=SBOX[i], s2=xtime(s), s3=s2^s;
    TE0[i]=((s2<<24)|(s<<16)|(s<<8)|s3)>>>0;
    TE1[i]=((s3<<24)|(s2<<16)|(s<<8)|s)>>>0;
    TE2[i]=((s<<24)|(s3<<16)|(s2<<8)|s)>>>0;
    TE3[i]=((s<<24)|(s<<16)|(s3<<8)|s2)>>>0;
  }
  function aes256ExpandKey(key){
    if (key.length!==32) throw new Error('AES-256 key required');
    const w=new Uint32Array(60); const dv=new DataView(key.buffer,key.byteOffset,32);
    for (let i=0;i<8;i++) w[i]=dv.getUint32(i*4);
    let rcon=1;
    for (let i=8;i<60;i++){
      let t=w[i-1];
      if (i%8===0){ t=((SBOX[(t>>16)&0xff]<<24)|(SBOX[(t>>8)&0xff]<<16)|(SBOX[t&0xff]<<8)|SBOX[(t>>24)&0xff])>>>0; t^=(rcon<<24); rcon=xtime(rcon); }
      else if (i%8===4){ t=((SBOX[(t>>24)&0xff]<<24)|(SBOX[(t>>16)&0xff]<<16)|(SBOX[(t>>8)&0xff]<<8)|SBOX[t&0xff])>>>0; }
      w[i]=(w[i-8]^t)>>>0;
    }
    return w;
  }
  function aesEncryptBlock(w,input,output,inOff,outOff){
    const dv=new DataView(input.buffer,input.byteOffset,input.byteLength);
    aesEncryptWords(w,dv.getUint32(inOff),dv.getUint32(inOff+4),dv.getUint32(inOff+8),dv.getUint32(inOff+12),output,outOff);
  }
  function aesEncryptWords(w,in0,in1,in2,in3,output,outOff){
    let s0=(in0^w[0])>>>0, s1=(in1^w[1])>>>0, s2=(in2^w[2])>>>0, s3=(in3^w[3])>>>0;
    for (let r=1;r<14;r++){
      const t0=(TE0[(s0>>24)&0xff]^TE1[(s1>>16)&0xff]^TE2[(s2>>8)&0xff]^TE3[s3&0xff]^w[r*4])>>>0;
      const t1=(TE0[(s1>>24)&0xff]^TE1[(s2>>16)&0xff]^TE2[(s3>>8)&0xff]^TE3[s0&0xff]^w[r*4+1])>>>0;
      const t2=(TE0[(s2>>24)&0xff]^TE1[(s3>>16)&0xff]^TE2[(s0>>8)&0xff]^TE3[s1&0xff]^w[r*4+2])>>>0;
      const t3=(TE0[(s3>>24)&0xff]^TE1[(s0>>16)&0xff]^TE2[(s1>>8)&0xff]^TE3[s2&0xff]^w[r*4+3])>>>0;
      s0=t0;s1=t1;s2=t2;s3=t3;
    }
    const odv=new DataView(output.buffer,output.byteOffset,output.byteLength);
    odv.setUint32(outOff,   (((SBOX[(s0>>24)&0xff]<<24)|(SBOX[(s1>>16)&0xff]<<16)|(SBOX[(s2>>8)&0xff]<<8)|SBOX[s3&0xff])^w[56])>>>0);
    odv.setUint32(outOff+4, (((SBOX[(s1>>24)&0xff]<<24)|(SBOX[(s2>>16)&0xff]<<16)|(SBOX[(s3>>8)&0xff]<<8)|SBOX[s0&0xff])^w[57])>>>0);
    odv.setUint32(outOff+8, (((SBOX[(s2>>24)&0xff]<<24)|(SBOX[(s3>>16)&0xff]<<16)|(SBOX[(s0>>8)&0xff]<<8)|SBOX[s1&0xff])^w[58])>>>0);
    odv.setUint32(outOff+12,(((SBOX[(s3>>24)&0xff]<<24)|(SBOX[(s0>>16)&0xff]<<16)|(SBOX[(s1>>8)&0xff]<<8)|SBOX[s2&0xff])^w[59])>>>0);
  }

  /* ---- GHASH (NIST SP 800-38D) via reflected-polynomial BigInt ---- */
  const MASK128=(1n<<128n)-1n;
  function reflect128(bytes,off){
    // Map block bits (MSB-first per spec) to polynomial coefficients:
    // bit i from the left becomes coefficient of x^i.
    let v=0n;
    for (let i=0;i<16;i++){
      let b=bytes[off+i];
      b=((b&0x55)<<1)|((b>>1)&0x55); b=((b&0x33)<<2)|((b>>2)&0x33); b=((b&0x0f)<<4)|((b>>4)&0x0f);
      v |= BigInt(b) << BigInt(i*8);
    }
    return v;
  }
  function unreflect128(v){
    const out=new Uint8Array(16);
    for (let i=0;i<16;i++){
      let b=Number((v>>BigInt(i*8))&0xffn);
      b=((b&0x55)<<1)|((b>>1)&0x55); b=((b&0x33)<<2)|((b>>2)&0x33); b=((b&0x0f)<<4)|((b>>4)&0x0f);
      out[i]=b;
    }
    return out;
  }
  const REFLECT8=(()=>{const t=new Uint8Array(256);for(let i=0;i<256;i++){let b=i;b=((b&0x55)<<1)|((b>>1)&0x55);b=((b&0x33)<<2)|((b>>2)&0x33);b=((b&0x0f)<<4)|((b>>4)&0x0f);t[i]=b;}return t;})();
  function makeGhash(hBytes){
    const H=reflect128(hBytes,0);
    // Byte tables: tables[i][b] = carryless(H << 8i) * b (b as polynomial),
    // summed then folded once per block (values stay below 2^256).
    const tables=[];
    for (let i=0;i<16;i++){
      const base=H<<BigInt(8*i); const row=new Array(256); row[0]=0n;
      for (let n=1;n<256;n++){ const low=n&-n; const bit=31-Math.clz32(low); row[n]=row[n^low]^(base<<BigInt(bit)); }
      tables.push(row);
    }
    function reduce(v){
      // x^128 = x^7 + x^2 + x + 1 (mod the GCM polynomial)
      let hi=v>>128n; let lo=v&MASK128;
      v = lo ^ hi ^ (hi<<7n) ^ (hi<<2n) ^ (hi<<1n);
      hi=v>>128n; lo=v&MASK128;
      v = lo ^ hi ^ (hi<<7n) ^ (hi<<2n) ^ (hi<<1n);
      return v&MASK128;
    }
    return function ghash(aad,cipherText){
      let y=0n;
      const absorb=(data)=>{
        for (let off=0;off<data.length;off+=16){
          let acc=0n;
          const take=Math.min(16,data.length-off);
          for (let i=0;i<16;i++){
            const yByte=Number((y>>BigInt(8*i))&0xffn);
            const blockByte=i<take?REFLECT8[data[off+i]]:0;
            acc ^= tables[i][yByte^blockByte];
          }
          y=reduce(acc);
        }
      };
      absorb(aad); absorb(cipherText);
      const lenBlock=new Uint8Array(16); const dv=new DataView(lenBlock.buffer);
      dv.setUint32(0,Math.floor(aad.length*8/4294967296)); dv.setUint32(4,(aad.length*8)>>>0);
      dv.setUint32(8,Math.floor(cipherText.length*8/4294967296)); dv.setUint32(12,(cipherText.length*8)>>>0);
      let acc=0n;
      for (let i=0;i<16;i++){
        const yByte=Number((y>>BigInt(8*i))&0xffn);
        acc ^= tables[i][yByte^REFLECT8[lenBlock[i]]];
      }
      return unreflect128(reduce(acc));
    };
  }

  function aesGcmCrypt(w,nonce,data){
    // CTR mode starting at inc32(J0), J0 = nonce || 0x00000001
    const out=new Uint8Array(data.length);
    const n0=((nonce[0]<<24)|(nonce[1]<<16)|(nonce[2]<<8)|nonce[3])>>>0;
    const n1=((nonce[4]<<24)|(nonce[5]<<16)|(nonce[6]<<8)|nonce[7])>>>0;
    const n2=((nonce[8]<<24)|(nonce[9]<<16)|(nonce[10]<<8)|nonce[11])>>>0;
    const keyStream=new Uint8Array(16);
    const inDv=new DataView(data.buffer,data.byteOffset,data.byteLength);
    const outDv=new DataView(out.buffer);
    let ctr=1;
    for (let off=0;off<data.length;off+=16){
      ctr=(ctr+1)>>>0;
      aesEncryptWords(w,n0,n1,n2,ctr,keyStream,0);
      const take=Math.min(16,data.length-off);
      if (take===16){
        const ksDv=new DataView(keyStream.buffer);
        outDv.setUint32(off,(inDv.getUint32(off)^ksDv.getUint32(0))>>>0);
        outDv.setUint32(off+4,(inDv.getUint32(off+4)^ksDv.getUint32(4))>>>0);
        outDv.setUint32(off+8,(inDv.getUint32(off+8)^ksDv.getUint32(8))>>>0);
        outDv.setUint32(off+12,(inDv.getUint32(off+12)^ksDv.getUint32(12))>>>0);
      } else {
        for (let i=0;i<take;i++) out[off+i]=data[off+i]^keyStream[i];
      }
    }
    return out;
  }
  const ghashCache=new WeakMap();
  function aesGcmTag(key,w,nonce,aad,cipherText){
    let ghash=ghashCache.get(key);
    if (!ghash){
      const hBlock=new Uint8Array(16); const zero=new Uint8Array(16);
      aesEncryptBlock(w,zero,hBlock,0,0);
      ghash=makeGhash(hBlock); ghashCache.set(key,ghash);
    }
    const s=ghash(aad,cipherText);
    const j0=new Uint8Array(16); j0.set(nonce); j0[15]=1;
    const ej0=new Uint8Array(16); aesEncryptBlock(w,j0,ej0,0,0);
    const tag=new Uint8Array(16);
    for (let i=0;i<16;i++) tag[i]=s[i]^ej0[i];
    return tag;
  }
  function aesGcmEncrypt(key,nonce,plaintext,aad){
    if (nonce.length!==12) throw new Error('GCM nonce must be 12 bytes');
    const w=aes256ExpandKey(key);
    const cipherText=aesGcmCrypt(w,nonce,plaintext);
    return {cipherText, tag:aesGcmTag(key,w,nonce,aad,cipherText)};
  }
  function aesGcmDecrypt(key,nonce,cipherText,tag,aad){
    if (nonce.length!==12||tag.length!==16) throw new Error('invalid GCM nonce/tag length');
    const w=aes256ExpandKey(key);
    const expected=aesGcmTag(key,w,nonce,aad,cipherText);
    let diff=0; for (let i=0;i<16;i++) diff|=expected[i]^tag[i];
    if (diff!==0) throw new Error('AES-GCM authentication failed');
    return aesGcmCrypt(w,nonce,cipherText);
  }

  return {utf8,randomBytes,b64urlEncode,b64urlDecode,concatBytes,timingSafeEqualStr,
    sha256,hmacSha256,hkdfSha256,proofB64,x25519,X25519_BASE,
    aesGcmEncrypt,aesGcmDecrypt};
})();


try{history.replaceState(null,'',location.pathname);}catch(_){}
const CHUNK_SIZE = 1024 * 1024;
let MAX_STREAMS = 8;
const TD_WEB_SECRET = TD.b64urlDecode('$webSecretB64');
const TD_CRYPTO_OK = (()=>{ try{ return typeof BigInt==='function' && !!crypto.getRandomValues; }catch(_){ return false; } })();
async function loadLaneLimit(){try{const r=await fetch('/api/turbodrop/info');const d=await r.json();const n=Number(d.maxParallelStreams);if(Number.isFinite(n))MAX_STREAMS=Math.max(1,Math.min(20,Math.floor(n)));}catch(_){}}
const CRC_TABLE = (()=>{const t=new Uint32Array(256);for(let i=0;i<256;i++){let c=i;for(let k=0;k<8;k++)c=(c&1)?(0xEDB88320^(c>>>1)):(c>>>1);t[i]=c>>>0;}return t;})();
function crc32Update(c,u8){for(let i=0;i<u8.length;i++)c=CRC_TABLE[(c^u8[i])&0xFF]^(c>>>8);return c;}
function crc32Hex(u8){return ((crc32Update(0xFFFFFFFF,u8)^0xFFFFFFFF)>>>0).toString(16).padStart(8,'0').toUpperCase();}
async function fileCrc32(file){
  let c=0xFFFFFFFF;
  for(let offset=0;offset<file.size;offset+=CHUNK_SIZE){
    const bytes=new Uint8Array(await file.slice(offset,Math.min(file.size,offset+CHUNK_SIZE)).arrayBuffer());
    c=crc32Update(c,bytes);
  }
  return ((c^0xFFFFFFFF)>>>0).toString(16).padStart(8,'0').toUpperCase();
}
function safeFileName(v){return String(v).replace(/[^a-zA-Z0-9._\\u0600-\\u06FF -]/g,'_').replace(/^[.]+/,'').trim();}
function fmt(b){if(b<1024)return b+' B';if(b<1048576)return (b/1024).toFixed(1)+' KB';return (b/1048576).toFixed(2)+' MB';}
function escapeHtml(v){return String(v).replace(/[&<>"']/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));}
function updateUploadProgress(fi,files,totalBatchBytes,sentBatchBytes){
  const pct=totalBatchBytes>0?Math.min(100,Math.round((sentBatchBytes/totalBatchBytes)*100)):100;
  document.getElementById('upBar').style.width=pct+'%';
  document.getElementById('upStatus').textContent='🔒⚡ '+MAX_STREAMS+' مسار مشفّر: '+(fi+1)+'/'+files.length+' • '+pct+'%';
}

/* --- Encrypted session (TD-001): X25519 + HKDF-SHA256 + AES-256-GCM ---
   Handshake transcript is HMAC-authenticated with the per-start portal
   secret embedded in this authenticated page; the server proof is
   verified before any payload byte moves. Any failure aborts the
   transfer: there is deliberately no plaintext fallback. */
async function establishSession(transferId){
  if(!TD_CRYPTO_OK) throw new Error('المتصفح لا يدعم التشفير المطلوب — تم إيقاف النقل بدل إرساله بدون تشفير');
  const privateKey=TD.randomBytes(32);
  const publicKey=TD.x25519(privateKey,TD.X25519_BASE);
  const clientNonce=TD.randomBytes(32);
  const publicKeyB64=TD.b64urlEncode(publicKey);
  const clientNonceB64=TD.b64urlEncode(clientNonce);
  const proof=TD.proofB64(TD_WEB_SECRET,'TurboDrop/v2/web-handshake/client/'+transferId+'/'+publicKeyB64+'/'+clientNonceB64);
  const r=await fetch('/api/turbodrop/web-secure-session',{
    method:'POST',headers:{'Content-Type':'application/json'},
    body:JSON.stringify({transferId:transferId,publicKey:publicKeyB64,clientNonce:clientNonceB64,proof:proof})
  });
  if(!r.ok) throw new Error('فشل إنشاء جلسة التشفير ('+r.status+')');
  const d=await r.json();
  if(d.version!==2||!d.publicKey||!d.salt||!d.serverProof) throw new Error('رد جلسة تشفير غير صالح');
  const expectedProof=TD.proofB64(TD_WEB_SECRET,'TurboDrop/v2/web-handshake/server/'+transferId+'/'+publicKeyB64+'/'+d.publicKey+'/'+d.salt+'/'+clientNonceB64);
  if(!TD.timingSafeEqualStr(expectedProof,String(d.serverProof))) throw new Error('فشل التحقق من هوية جلسة التشفير — تم الإيقاف');
  const shared=TD.x25519(privateKey,TD.b64urlDecode(d.publicKey));
  const key=TD.hkdfSha256(shared,TD.b64urlDecode(d.salt),TD.utf8('TurboDrop/v1/session/'+transferId),32);
  return {transferId:transferId,key:key,subtleKey:null,seenNonces:new Set()};
}
function sessionProof(session,method,path,detail){
  return TD.proofB64(session.key,'TurboDrop/v1/request/'+method+'/'+path+'/'+session.transferId+'/'+detail);
}
async function closeSession(session){
  try{
    await fetch('/api/turbodrop/secure-session-close',{
      method:'POST',
      headers:{'X-Turbo-Secure-Version':'1','X-Turbo-Upload-Id':session.transferId,
        'X-Turbo-Session-Proof':sessionProof(session,'POST','/api/turbodrop/secure-session-close','close')}
    });
  }catch(_){}
}
async function subtleAesKey(session){
  if(!(window.isSecureContext&&crypto.subtle)) return null;
  if(!session.subtleKey){
    session.subtleKey=await crypto.subtle.importKey('raw',session.key,{name:'AES-GCM'},false,['encrypt','decrypt']);
  }
  return session.subtleKey;
}
async function encryptChunkWire(session,chunkIndex,plaintext){
  const aad=TD.utf8('TurboDrop/v1/chunk/'+session.transferId+'/'+chunkIndex);
  const nonce=TD.randomBytes(12);
  const subtleKey=await subtleAesKey(session);
  if(subtleKey){
    const sealed=new Uint8Array(await crypto.subtle.encrypt(
      {name:'AES-GCM',iv:nonce,additionalData:aad,tagLength:128},subtleKey,plaintext));
    return TD.concatBytes([nonce,sealed.subarray(sealed.length-16),sealed.subarray(0,sealed.length-16)]);
  }
  const enc=TD.aesGcmEncrypt(session.key,nonce,plaintext,aad);
  return TD.concatBytes([nonce,enc.tag,enc.cipherText]);
}
function sha256Hex(bytes){
  return Array.from(TD.sha256(bytes)).map(b=>b.toString(16).padStart(2,'0')).join('');
}
/* Sealed batch body: same AES-256-GCM wire format as a chunk
   (nonce||tag||ciphertext) but AAD bound to the file's own uploadId +
   session index, exactly as the native batch sender and the receiver's
   decryptChunk expect. The session key is the batch session's. */
async function encryptBatchWire(session,uploadId,index,plaintext){
  const aad=TD.utf8('TurboDrop/v1/chunk/'+uploadId+'/'+index);
  const nonce=TD.randomBytes(12);
  const subtleKey=await subtleAesKey(session);
  if(subtleKey){
    const sealed=new Uint8Array(await crypto.subtle.encrypt(
      {name:'AES-GCM',iv:nonce,additionalData:aad,tagLength:128},subtleKey,plaintext));
    return TD.concatBytes([nonce,sealed.subarray(sealed.length-16),sealed.subarray(0,sealed.length-16)]);
  }
  const enc=TD.aesGcmEncrypt(session.key,nonce,plaintext,aad);
  return TD.concatBytes([nonce,enc.tag,enc.cipherText]);
}
async function decryptChunkWire(session,chunkIndex,wire,expectedPlainLength){
  if(wire.length!==expectedPlainLength+28) throw new Error('شريحة مشفّرة بطول غير صالح — تم الإيقاف');
  const nonce=wire.subarray(0,12), tag=wire.subarray(12,28), cipherText=wire.subarray(28);
  const nonceKey=TD.b64urlEncode(nonce);
  if(session.seenNonces.has(nonceKey)) throw new Error('تكرار nonce في التنزيل — تم الإيقاف');
  session.seenNonces.add(nonceKey);
  const aad=TD.utf8('TurboDrop/v1/chunk/'+session.transferId+'/'+chunkIndex);
  const subtleKey=await subtleAesKey(session);
  if(subtleKey){
    const sealed=TD.concatBytes([cipherText,tag]);
    try{
      return new Uint8Array(await crypto.subtle.decrypt(
        {name:'AES-GCM',iv:nonce,additionalData:aad,tagLength:128},subtleKey,sealed));
    }catch(_){ throw new Error('AES-GCM authentication failed'); }
  }
  return TD.aesGcmDecrypt(session.key,nonce,cipherText,tag,aad);
}

async function sendFromIphone(fileList){
  await loadLaneLimit();
  const files=Array.from(fileList||[]);
  if(!files.length)return;
  let sessionId='';
  try{sessionId=sessionStorage.getItem('td_ios_session')||'';}catch(_){}
  if(!sessionId){sessionId='ios_'+Date.now();try{sessionStorage.setItem('td_ios_session',sessionId);}catch(_){}}
  const totalBatchBytes=files.reduce((sum,f)=>sum+f.size,0);
  let sentBatchBytes=0;
  let anyFileFailed=false;
  const senderName='iPhone Safari';
  const SMALL_MAX_BYTES=256*1024;
  const BATCH_MAX_FILES=64;
  const BATCH_MAX_BYTES=4*1024*1024;
  const uploadIdFor=function(fi){return 'ios_'+sessionId.replace(/[^a-zA-Z0-9_-]/g,'_')+'_'+fi;};

  try{
    await fetch('/api/turbodrop/session-start',{
      method:'POST',
      headers:{'Content-Type':'application/json',},
      body:JSON.stringify({sessionId:sessionId,senderName:'🍎 iPhone Safari',files:files.map(f=>({name:f.name,sizeBytes:f.size,category:'iPhone'}))})
    });
  }catch(_){}

  const qEl=document.getElementById('upQueue');
  qEl.innerHTML=files.map((f,idx)=>'<div class="file-row"><div><div class="fname">'+escapeHtml(f.name)+'</div><div class="fmeta" id="st_'+idx+'">⏳ '+fmt(f.size)+'</div></div></div>').join('');

  // Legacy per-file path: upload-status + chunk(s) + commit. Still used
  // for large files, single small files, and receivers without batching.
  async function sendOneLegacy(fi){
    const file=files[fi];
    const totalChunks=Math.max(1,Math.ceil(file.size/CHUNK_SIZE));
    const uploadId=uploadIdFor(fi);
    const statusEl=document.getElementById('st_'+fi);
    statusEl.textContent='🔐 إنشاء جلسة تشفير وفحص الشرائح المحفوظة...';
    let session=null;
    try{
      const expectedCrc32=await fileCrc32(file);
      session=await establishSession(uploadId);
      const statusUrl='/api/turbodrop/upload-status?'+new URLSearchParams({
        uploadId:uploadId,totalBytes:String(file.size),totalChunks:String(totalChunks),chunkSize:String(CHUNK_SIZE)
      }).toString();
      const sr=await fetch(statusUrl,{headers:{
        'X-Turbo-Secure-Version':'1',
        'X-Turbo-Session-Proof':sessionProof(session,'GET','/api/turbodrop/upload-status',file.size+'/'+totalChunks+'/'+CHUNK_SIZE)
      }});
      if(!sr.ok)throw new Error('تعذر استعادة حالة النقل ('+sr.status+')');
      const statusJson=await sr.json();
      if(statusJson.completed===true && statusJson.fileName===safeFileName(file.name) &&
         Number(statusJson.sizeBytes)===file.size &&
         String(statusJson.crc32||'').toUpperCase()===expectedCrc32){
        statusEl.textContent='✅ الملف مكتمل بالفعل وتم التحقق منه ('+fmt(file.size)+')';
        sentBatchBytes+=file.size;
        updateUploadProgress(fi,files,totalBatchBytes,sentBatchBytes);
        return;
      }
      const received=statusJson.chunks||{};
      statusEl.textContent='🔒⚡ إرسال '+totalChunks+' شريحة مشفّرة عبر '+MAX_STREAMS+' مساراً...';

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
            const wire=await encryptChunkWire(session,ci,slice);
            const fileNameHeader=encodeURIComponent(file.name);
            const senderNameHeader=encodeURIComponent(senderName);
            const detail=[String(ci),String(totalChunks),String(file.size),fileNameHeader,senderNameHeader,String(MAX_STREAMS),crc].join('|');
            const proof=sessionProof(session,'POST','/api/turbodrop/upload-chunk',detail);
            let ok=false;
            let lastError='';
            for(let attempt=1;attempt<=15;attempt++){
              let retryAfterMs=0;
              try{
                const r=await fetch('/api/turbodrop/upload-chunk?uploadId='+encodeURIComponent(uploadId)+'&chunk='+ci+'&crc32='+crc,{
                  method:'POST',
                  headers:{
                    'X-Turbo-Secure-Version':'1',
                    'X-Turbo-Session-Proof':proof,
                    'X-Turbo-Upload-Id':uploadId,
                    'X-Turbo-Chunk-Index':String(ci),
                    'X-Turbo-Total-Chunks':String(totalChunks),
                    'X-Turbo-Total-Bytes':String(file.size),
                    'X-Turbo-Chunk-Size':String(CHUNK_SIZE),
                    'X-Turbo-Parallel-Streams':String(MAX_STREAMS),
                    'X-Turbo-File-Name':fileNameHeader,
                    'X-Turbo-Sender-Name':senderNameHeader,
                    'X-Chunk-CRC32':crc
                  },
                  body:wire
                });
                if(r.ok){ok=true;break;}
                lastError='HTTP '+r.status;
                if(r.status===401||r.status===403||r.status===426) break;
                const retryAfter=Number(r.headers.get('Retry-After'));
                if(r.status===429 && Number.isFinite(retryAfter) && retryAfter>0){
                  retryAfterMs=Math.min(60000,Math.max(1000,retryAfter*1000));
                }
              }catch(e){lastError=String(e);}
              await new Promise(res=>setTimeout(res,retryAfterMs||Math.min(8000,250*Math.pow(2,Math.min(attempt-1,5)))));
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

      const commitContext=[encodeURIComponent(file.name),encodeURIComponent(senderName),
        String(totalChunks),String(file.size),expectedCrc32,String(MAX_STREAMS),'0'].join('|');
      const cr=await fetch('/api/turbodrop/commit-upload',{
        method:'POST',
        headers:{'Content-Type':'application/json',
          'X-Turbo-Secure-Version':'1','X-Turbo-Upload-Id':uploadId,
          'X-Turbo-Commit-Context':commitContext,
          'X-Turbo-Session-Proof':sessionProof(session,'POST','/api/turbodrop/commit-upload',commitContext)},
        body:JSON.stringify({
          uploadId:uploadId,fileName:file.name,senderName:senderName,
          totalChunks:totalChunks,totalBytes:file.size,
          expectedCrc32:expectedCrc32,parallelStreams:MAX_STREAMS
        })
      });
      const cj=await cr.json();
      if(!cr.ok||cj.ok!==true)throw new Error(cj.error||'فشل التحقق النهائي من الملف');
      statusEl.textContent='✅ تم النقل المشفّر والتحقق من الملف ('+fmt(file.size)+')';
    }catch(e){
      anyFileFailed=true;
      statusEl.textContent='⏸️ '+escapeHtml(e&&e.message?e.message:String(e))+' — الشرائح السليمة محفوظة لإعادة المحاولة';
    }finally{
      if(session) await closeSession(session);
    }
  }

  // T4 batched path for a run of small files: one encrypted batch
  // session (same X25519/AES-256-GCM session as the per-file path, keyed
  // by batchId), one batch-status resume check for the whole run, then
  // one request per batch of up to 64 files / 4 MiB with every body
  // AEAD-sealed per file. There is no plaintext batch variant: if the
  // session cannot be established, files fall back to the equally
  // encrypted per-file path, never to cleartext. Returns the set of
  // file indices fully handled; anything else falls back to legacy.
  async function sendSmallRun(indices){
    const handled=new Set();
    const meta=[];
    for(const fi of indices){
      const file=files[fi];
      document.getElementById('st_'+fi).textContent='🔎 فحص الملف...';
      meta.push({fi:fi,id:uploadIdFor(fi),name:file.name,size:file.size,crc:await fileCrc32(file)});
    }
    const batchId='iosbatch_'+Array.from(TD.randomBytes(12)).map(b=>b.toString(16).padStart(2,'0')).join('');
    let session=null;
    try{
      session=await establishSession(batchId);
      const statusBody=new TextEncoder().encode(JSON.stringify(
        {batchId:batchId,files:meta.map(m=>({id:m.id,name:m.name,size:m.size,crc:m.crc}))}));
      const statusSha=sha256Hex(statusBody);
      const sr=await fetch('/api/turbodrop/batch-status',{
        method:'POST',
        headers:{'Content-Type':'application/json',
          'X-Turbo-Secure-Version':'1','X-Turbo-Upload-Id':batchId,
          'X-Turbo-Batch-Sha256':statusSha,
          'X-Turbo-Session-Proof':sessionProof(session,'POST','/api/turbodrop/batch-status',statusSha)},
        body:statusBody
      });
      if(sr.status===404)return handled;
      if(!sr.ok)throw new Error('batch-status HTTP '+sr.status);
      const statusJson=await sr.json();
      const committed=new Set(statusJson.committed||[]);
      const staged=new Set(statusJson.staged||[]);
      const pending=[];
      for(const m of meta){
        if(committed.has(m.id)){
          handled.add(m.fi);
          sentBatchBytes+=m.size;
          document.getElementById('st_'+m.fi).textContent='✅ الملف مكتمل بالفعل وتم التحقق منه ('+fmt(m.size)+')';
          updateUploadProgress(m.fi,files,totalBatchBytes,sentBatchBytes);
        }else{
          pending.push({fi:m.fi,id:m.id,name:m.name,size:m.size,crc:m.crc,staged:staged.has(m.id)});
        }
      }
      const batches=[];
      let current=[];
      let currentBytes=0;
      for(const m of pending){
        if(current.length>0 && (current.length>=BATCH_MAX_FILES || currentBytes+m.size>BATCH_MAX_BYTES)){
          batches.push(current);
          current=[];
          currentBytes=0;
        }
        current.push(m);
        currentBytes+=m.size;
      }
      if(current.length)batches.push(current);

      for(const batch of batches){
        let done=false;
        for(let attempt=1;attempt<=4 && !done;attempt++){
          let retryAfterMs=0;
          try{
            // Rebuilt (and re-sealed with fresh nonces) per attempt.
            const entries=[];
            const bodies=[];
            for(const m of batch){
              if(handled.has(m.fi))continue;
              if(m.staged){
                entries.push({i:m.fi,id:m.id,name:m.name,size:m.size,crc:m.crc,wire:0,staged:true,fi:m.fi});
                bodies.push(new Uint8Array(0));
                continue;
              }
              const bytes=new Uint8Array(await files[m.fi].arrayBuffer());
              if(bytes.length!==m.size || crc32Hex(bytes)!==m.crc){
                anyFileFailed=true;
                handled.add(m.fi);
                document.getElementById('st_'+m.fi).textContent='⏸️ تغيّر الملف أثناء الإرسال — أعد اختياره';
                continue;
              }
              const wire=await encryptBatchWire(session,m.id,m.fi,bytes);
              entries.push({i:m.fi,id:m.id,name:m.name,size:m.size,crc:m.crc,wire:wire.length,fi:m.fi});
              bodies.push(wire);
            }
            if(!entries.length){done=true;break;}
            const manifest={v:1,batchId:batchId,senderName:'🍎 iPhone',vaultToVault:false,sealed:true,
              files:entries.map(e=>{const o={i:e.i,id:e.id,name:e.name,size:e.size,crc:e.crc,wire:e.wire};if(e.staged)o.staged=true;return o;})};
            const manifestBytes=new TextEncoder().encode(JSON.stringify(manifest));
            const manifestSha=sha256Hex(manifestBytes);
            const bodyBytes=bodies.reduce((sum,b)=>sum+b.length,0);
            const frame=new Uint8Array(4+manifestBytes.length+bodyBytes);
            new DataView(frame.buffer).setUint32(0,manifestBytes.length,false);
            frame.set(manifestBytes,4);
            let offset=4+manifestBytes.length;
            for(const b of bodies){frame.set(b,offset);offset+=b.length;}
            for(const e of entries){
              document.getElementById('st_'+e.fi).textContent='🔒⚡ إرسال مجمّع مشفّر ('+entries.length+' ملف في طلب واحد)...';
            }
            const r=await fetch('/api/turbodrop/batch-upload',{
              method:'POST',
              headers:{'Content-Type':'application/octet-stream',
                'X-Turbo-Secure-Version':'1','X-Turbo-Upload-Id':batchId,
                'X-Turbo-Batch-Sha256':manifestSha,
                'X-Turbo-Session-Proof':sessionProof(session,'POST','/api/turbodrop/batch-upload',manifestSha)},
              body:frame
            });
            if(r.status===404)return handled;
            if(r.ok){
              const rj=await r.json();
              const byId={};
              for(const x of (rj.results||[]))byId[x.id]=x;
              for(const e of entries){
                handled.add(e.fi);
                const outcome=byId[e.id];
                if(outcome && outcome.ok===true){
                  sentBatchBytes+=e.size;
                  document.getElementById('st_'+e.fi).textContent='✅ تم النقل المشفّر والتحقق من الملف ('+fmt(e.size)+')';
                }else{
                  anyFileFailed=true;
                  document.getElementById('st_'+e.fi).textContent='⏸️ '+escapeHtml(outcome&&outcome.error?outcome.error:'رفض المستقبل الملف')+' — أعد اختيار الملفات للاستكمال';
                }
                updateUploadProgress(e.fi,files,totalBatchBytes,sentBatchBytes);
              }
              done=true;
              break;
            }
            const retryAfter=Number(r.headers.get('Retry-After'));
            if(r.status===429 && Number.isFinite(retryAfter) && retryAfter>0){
              retryAfterMs=Math.min(60000,Math.max(1000,retryAfter*1000));
            }else if(r.status<500 && r.status!==429){
              break;
            }
          }catch(_){}
          if(attempt<4)await new Promise(res=>setTimeout(res,retryAfterMs||Math.min(8000,250*Math.pow(2,attempt-1))));
        }
        if(!done){
          for(const m of batch){
            if(handled.has(m.fi))continue;
            handled.add(m.fi);
            anyFileFailed=true;
            document.getElementById('st_'+m.fi).textContent='⏸️ فشل الإرسال المجمّع المشفّر — أعد اختيار الملفات في نفس التبويب للاستكمال';
          }
        }
      }
      return handled;
    }catch(_){
      // Encrypted batch unavailable (old receiver / no crypto): the
      // per-file fallback is encrypted too; nothing goes out in clear.
      return handled;
    }finally{
      if(session)await closeSession(session);
    }
  }

  let smallRun=[];
  async function flushSmallRun(){
    if(!smallRun.length)return;
    const run=smallRun;
    smallRun=[];
    if(run.length===1){
      await sendOneLegacy(run[0]);
      return;
    }
    const handled=await sendSmallRun(run);
    for(const fi of run){
      if(!handled.has(fi))await sendOneLegacy(fi);
    }
  }
  for(let fi=0;fi<files.length;fi++){
    if(files[fi].size<=SMALL_MAX_BYTES && fi<=20479){
      smallRun.push(fi);
    }else{
      await flushSmallRun();
      await sendOneLegacy(fi);
    }
  }
  await flushSmallRun();
  document.getElementById('upStatus').textContent=anyFileFailed
    ?'⚠️ توجد ملفات غير مكتملة. أعد اختيار الملفات في نفس تبويب Safari لاستكمال الشرائح المحفوظة.'
    :'✅ اكتمل نقل جميع الملفات مشفّرة مع التحقق من سلامتها.';
}

async function downloadSharedFile(file,button){
  const name=file.name, sizeBytes=Number(file.sizeBytes)||0;
  const transferId='webdl_'+Array.from(TD.randomBytes(16)).map(b=>b.toString(16).padStart(2,'0')).join('');
  const session=await establishSession(transferId);
  try{
    const totalChunks=sizeBytes===0?0:Math.ceil(sizeBytes/CHUNK_SIZE);
    const parts=new Array(totalChunks);
    let doneChunks=0;
    for(let base=0;base<totalChunks;base+=MAX_STREAMS){
      const jobs=[];
      const count=Math.min(MAX_STREAMS,totalChunks-base);
      for(let k=0;k<count;k++){
        const ci=base+k;
        jobs.push((async()=>{
          const start=ci*CHUNK_SIZE, end=Math.min(sizeBytes,start+CHUNK_SIZE)-1;
          const expectedLength=end-start+1;
          let lastError='';
          for(let attempt=1;attempt<=15;attempt++){
            try{
              const r=await fetch('/api/turbodrop/download?name='+encodeURIComponent(name),{
                headers:{
                  'Range':'bytes='+start+'-'+end,
                  'X-Turbo-Secure-Version':'1',
                  'X-Turbo-Download-Id':transferId,
                  'X-Turbo-Download-Chunk-Size':String(CHUNK_SIZE)
                }
              });
              if(r.status!==206) throw new Error('HTTP '+r.status);
              if(r.headers.get('X-Turbo-Secure-Version')!=='1') throw new Error('رد غير مشفّر — تم الإيقاف');
              const wire=new Uint8Array(await r.arrayBuffer());
              const plain=await decryptChunkWire(session,ci,wire,expectedLength);
              const chunkCrc=r.headers.get('X-Chunk-CRC32');
              if(chunkCrc && crc32Hex(plain)!==String(chunkCrc).toUpperCase()) throw new Error('CRC الشريحة غير مطابق');
              parts[ci]=plain;
              doneChunks++;
              if(button) button.textContent='🔒 '+Math.round(doneChunks/totalChunks*100)+'%';
              return;
            }catch(e){
              lastError=String(e&&e.message?e.message:e);
              if(/غير مشفّر|authentication|nonce|بطول/.test(lastError)) throw e;
              await new Promise(res=>setTimeout(res,Math.min(8000,250*Math.pow(2,Math.min(attempt-1,5)))));
            }
          }
          throw new Error('فشل تنزيل الشريحة '+(ci+1)+': '+lastError);
        })());
      }
      const results=await Promise.allSettled(jobs);
      const failed=results.find(x=>x.status==='rejected');
      if(failed)throw failed.reason||new Error('فشل جزء من التنزيل');
    }
    let receivedBytes=0; for(const part of parts) receivedBytes+=part.length;
    if(receivedBytes!==sizeBytes) throw new Error('حجم الملف المستلم غير مطابق');
    if(file.crc32){
      let c=0xFFFFFFFF; for(const part of parts) c=crc32Update(c,part);
      const actual=((c^0xFFFFFFFF)>>>0).toString(16).padStart(8,'0').toUpperCase();
      if(actual!==String(file.crc32).toUpperCase()) throw new Error('CRC الملف الكامل غير مطابق — لم يتم الحفظ');
    }
    const blob=new Blob(parts,{type:'application/octet-stream'});
    const url=URL.createObjectURL(blob);
    const anchor=document.createElement('a');
    anchor.href=url;
    anchor.download=name;
    document.body.appendChild(anchor);
    anchor.click();
    anchor.remove();
    setTimeout(()=>URL.revokeObjectURL(url),60000);
  }finally{
    await closeSession(session);
  }
}
async function loadFiles(){
  const el = document.getElementById('fileList');
  try{
    const r = await fetch('/api/turbodrop/files',{headers:{}});
    const d = await r.json();
    if(!d.files || !d.files.length){
      el.innerHTML = '<p class="hint">لا توجد ملفات محددة للإرسال من الأندرويد حالياً — اختر ملفات من الأندرويد ثم اضغط تحديث.</p>';
      return;
    }
    el.innerHTML = d.files.map(f=>'<div class="file-row"><div><div class="fname">'+escapeHtml(f.name)+'</div><div class="fmeta">'+fmt(f.sizeBytes)+' • 🔒 تنزيل مشفّر</div></div><button class="dl-btn" type="button">حفظ ⬇️</button></div>').join('');
    el.querySelectorAll('.dl-btn').forEach((button,idx)=>{
      button.addEventListener('click',async()=>{
        button.disabled=true;
        const original=button.textContent;
        try{await downloadSharedFile(d.files[idx],button);button.textContent='✅ تم';}
        catch(e){button.textContent='فشل التنزيل';document.getElementById('upStatus').textContent='⏸️ '+escapeHtml(e&&e.message?e.message:String(e));}
        finally{button.disabled=false;setTimeout(()=>{button.textContent=original;},4000);}
      });
    });
  }catch(e){
    el.innerHTML = '<p class="hint">⚠️ تعذّر الاتصال — تأكد من اتصالك بنفس الهوتسبوت أو الواي فاي.</p>';
  }
}
if(!TD_CRYPTO_OK){
  document.getElementById('upStatus').textContent='⛔ هذا المتصفح لا يدعم التشفير المطلوب، وتم إيقاف النقل بدل إرساله بدون تشفير.';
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
