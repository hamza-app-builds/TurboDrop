import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import '../core/models.dart';
import 'resilient_download_manager.dart';
import 'turbo_engine.dart';
import 'turbo_engine_stub.dart';

TurboEnginePlatform createTurboEnginePlatform() => _IoTurboEngine();

class _IoTurboEngine implements TurboEnginePlatform {
  static const int _maxChunkBytes = 8 * 1024 * 1024; // 8 MB hard cap per chunk
  static const int _maxUploadBytes = 10 * 1024 * 1024 * 1024;
  static const int _maxUploadChunks = 20480;
  static const int _maxConcurrentUploads = 3;

  HttpServer? _server;
  RawDatagramSocket? _udpSocket;
  Timer? _beaconTimer;

  final Random _secureRng = Random.secure();
  final Set<String> _pausedTransfers = {};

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
  final Map<String, int> _incomingBytesByUpload = {};
  final Map<String, Stopwatch> _incomingWatchByUpload = {};
  final Map<String, Map<int, int>> _incomingChunkLengths = {};
  final Map<String, int> _incomingExpectedChunks = {};
  final Map<String, int> _incomingExpectedBytes = {};
  final Map<String, String> _incomingFileNames = {};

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

  bool _isAuthorized(HttpRequest req) {
    final hdr = (req.headers.value('x-turbo-token') ?? '').trim();
    final qp = (req.uri.queryParameters['token'] ?? '').trim();
    final supplied = hdr.isNotEmpty ? hdr : qp;
    return _constantTimeEquals(supplied, _sessionToken);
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
    if (paused) {
      _pausedTransfers.add(transferId);
    } else {
      _pausedTransfers.remove(transferId);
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
    await _refreshLocalIps();

    if (_server == null) {
      _sessionToken = _generateSecureToken();
      try {
        _server = await HttpServer.bind(InternetAddress.anyIPv4, preferredPort);
      } catch (_) {
        _server = await HttpServer.bind(InternetAddress.anyIPv4, 0);
      }
      _port = _server!.port;
      _server!.listen(_handleRequest);
    }

    await _startUdpDiscovery();
    await broadcastDiscoveryPing(
      deviceName: _deviceName,
      mode: CompatMode.turboDropNative,
    );

    return WebDropStatus(
      isRunning: true,
      url: 'http://$_localIp:$_port/ios?token=$_sessionToken',
      localIp: _localIp,
      port: _port,
      receivedFilesCount: _receivedCount,
      sessionToken: _sessionToken,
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
          if (_allLocalIps.contains(senderIp) || senderIp == _localIp) return;
          try {
            final decoded = jsonDecode(utf8.decode(dg.data));
            if (decoded is Map<String, dynamic>) {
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
                  linkBand: ready ? '5GHz Ready to Receive' : '5GHz LAN Direct',
                  estimatedMbps: 1200,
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
      'maxStreams': 8,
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
    for (final p in filePaths) {
      final f = File(p);
      if (await f.exists()) {
        final name = _sanitizeName(f.uri.pathSegments.last);
        _sharedSendFiles[name] = p;
      }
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
    await broadcastDiscoveryPing(
      deviceName: deviceName,
      mode: CompatMode.turboDropNative,
    );

    final found = <PeerDevice>[];
    final seenIps = <String>{..._allLocalIps, _localIp, '127.0.0.1'};

    final candidateIps = <String>[];
    for (final local in _allLocalIps) {
      final parts = local.split('.');
      if (parts.length != 4) continue;
      final prefix = '${parts[0]}.${parts[1]}.${parts[2]}';
      for (var host = 1; host <= 254; host++) {
        final ip = '$prefix.$host';
        if (!seenIps.contains(ip)) {
          candidateIps.add(ip);
        }
      }
    }
    for (final gw in ['192.168.43.1', '192.168.49.1', '192.168.137.1']) {
      if (!seenIps.contains(gw) && !candidateIps.contains(gw)) {
        candidateIps.insert(0, gw);
      }
    }

    const batchSize = 32;
    for (var i = 0; i < candidateIps.length; i += batchSize) {
      final batch = candidateIps.sublist(
        i,
        min(i + batchSize, candidateIps.length),
      );
      final results = await Future.wait(
        batch.map((ip) => _quickProbeHttpPeer(ip, 53318, timeoutMs: 320)),
      );
      for (final peer in results) {
        if (peer != null) {
          found.add(peer);
          _peerController.add(peer);
        }
      }
    }
    return found;
  }

  @override
  Future<PeerDevice?> probePeerByIp(
    String ip, {
    int port = 53318,
    String sessionToken = '',
  }) async {
    final cleanIp = ip.trim();
    if (cleanIp.isEmpty) return null;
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
      if (knownToken.isNotEmpty) {
        req.headers.set('X-Turbo-Token', knownToken);
      }
      final res = await req.close().timeout(const Duration(seconds: 2));
      if (res.statusCode != HttpStatus.ok) {
        await res.drain<void>();
        return null;
      }
      final body = await utf8.decoder.bind(res).join();
      final json = jsonDecode(body) as Map<String, dynamic>;
      final name = (json['deviceName'] ?? 'TurboDrop Device').toString();
      final ready = json['readyToReceive'] == true;
      final peerToken = knownToken.isNotEmpty
          ? knownToken
          : (json['pairingToken'] ?? '').toString();
      return PeerDevice(
        id: 'lan_$ip:$port',
        name: name,
        platform: _guessPlatform((json['platform'] ?? '').toString()),
        ip: ip,
        port: port,
        protocolLabel: ready
            ? 'TurboDrop • مستعد للاستقبال ✅'
            : 'TurboDrop LAN Connected',
        linkBand: ready ? '5GHz Ready to Receive' : '5GHz Direct LAN',
        estimatedMbps: 1200,
        sessionToken: peerToken,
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
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 6);
    try {
      final uri = Uri.parse(
        'http://${peer.ip}:${peer.port}/api/turbodrop/session-start',
      );
      final req = await client.postUrl(uri);
      if (peer.sessionToken.isNotEmpty) {
        req.headers.set('X-Turbo-Token', peer.sessionToken);
      }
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
      await res.drain<void>();
      return res.statusCode == HttpStatus.ok;
    } catch (_) {
      return false;
    } finally {
      client.close(force: true);
    }
  }

  /// Sends REAL bytes of a file in parallel authenticated lanes matching [speedProfile.maxStreams]
  /// (8x Hyper-Turbo, 4x Standard, 1x Eco) with per-chunk IEEE CRC32 & real Pause/Resume!
  @override
  Future<RealSendResult> sendRealFileToPeer({
    required PeerDevice peer,
    required String filePath,
    required String fileName,
    required String senderName,
    required SpeedProfile speedProfile,
    bool vaultToVault = false,
    void Function(RealTransferProgress progress)? onProgress,
  }) async {
    final file = File(filePath);
    if (!await file.exists()) {
      return RealSendResult(
        success: false,
        errorMessage: 'File not found: $filePath',
      );
    }

    final totalBytes = await file.length();
    final chunkSize = speedProfile.chunkSizeKb * 1024;
    final concurrency = speedProfile.maxStreams;

    final totalChunks = max(1, (totalBytes / chunkSize).ceil());
    final uploadId =
        'tx_${DateTime.now().millisecondsSinceEpoch}_${_secureRng.nextInt(9999)}';
    final sw = Stopwatch()..start();
    var sentBytes = 0;

    onProgress?.call(
      RealTransferProgress(
        transferId: uploadId,
        fileName: fileName,
        peerName: peer.name,
        transferredBytes: 0,
        totalBytes: totalBytes,
        speedMBps: 0,
        activeStreams: concurrency,
        isOutgoing: true,
        completed: false,
      ),
    );

    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 12)
      ..maxConnectionsPerHost = concurrency + 2;

    try {
      for (var baseIdx = 0; baseIdx < totalChunks; baseIdx += concurrency) {
        // Real Pause / Resume check between batches!
        await _waitWhilePaused(uploadId, () {
          onProgress?.call(
            RealTransferProgress(
              transferId: uploadId,
              fileName: fileName,
              peerName: peer.name,
              transferredBytes: sentBytes,
              totalBytes: totalBytes,
              speedMBps: 0,
              activeStreams: 0,
              isOutgoing: true,
              completed: false,
              paused: true,
            ),
          );
        });

        final batchCount = min(concurrency, totalChunks - baseIdx);
        final futures = <Future<void>>[];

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
            var uploaded = false;
            Object? lastErr;

            for (var attempt = 1; attempt <= 5; attempt++) {
              try {
                final uri = Uri.parse(
                  'http://${peer.ip}:${peer.port}/api/turbodrop/upload-chunk'
                  '?uploadId=$uploadId&chunk=$chunkIdx&crc32=$crc',
                );
                final req = await client.postUrl(uri);
                if (peer.sessionToken.isNotEmpty) {
                  req.headers.set('X-Turbo-Token', peer.sessionToken);
                }
                req.headers.set('X-Turbo-Upload-Id', uploadId);
                req.headers.set('X-Turbo-Chunk-Index', '$chunkIdx');
                req.headers.set('X-Turbo-Total-Chunks', '$totalChunks');
                req.headers.set('X-Turbo-Total-Bytes', '$totalBytes');
                req.headers.set(
                  'X-Turbo-File-Name',
                  Uri.encodeComponent(fileName),
                );
                req.headers.set(
                  'X-Turbo-Sender-Name',
                  Uri.encodeComponent(senderName),
                );
                req.headers.set('X-Chunk-CRC32', crc);
                req.headers.contentLength = slice.length;
                req.add(slice);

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
              await Future<void>.delayed(Duration(milliseconds: 250 * attempt));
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
                transferredBytes: min(sentBytes, totalBytes),
                totalBytes: totalBytes,
                speedMBps: mbps,
                activeStreams: concurrency,
                isOutgoing: true,
                completed: false,
              ),
            );
          }());
        }

        await Future.wait(futures);
      }

      final commitUri = Uri.parse(
        'http://${peer.ip}:${peer.port}/api/turbodrop/commit-upload',
      );
      final commitReq = await client.postUrl(commitUri);
      if (peer.sessionToken.isNotEmpty) {
        commitReq.headers.set('X-Turbo-Token', peer.sessionToken);
      }
      commitReq.headers.contentType = ContentType.json;
      commitReq.write(
        jsonEncode({
          'uploadId': uploadId,
          'fileName': fileName,
          'senderName': senderName,
          'totalChunks': totalChunks,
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
            transferredBytes: sentBytes,
            totalBytes: totalBytes,
            speedMBps: 0,
            activeStreams: 0,
            isOutgoing: true,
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
          transferredBytes: totalBytes,
          totalBytes: totalBytes,
          speedMBps: avgSpeed,
          activeStreams: concurrency,
          isOutgoing: true,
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
          transferredBytes: sentBytes,
          totalBytes: totalBytes,
          speedMBps: 0,
          activeStreams: 0,
          isOutgoing: true,
          completed: false,
          failed: true,
          errorMessage: e.toString(),
        ),
      );
      return RealSendResult(success: false, errorMessage: e.toString());
    } finally {
      _pausedTransfers.remove(uploadId);
      client.close(force: true);
    }
  }

  /// Pulls all queued files from a Sender peer in REAL PARALLEL LANES (8x/4x/1x)
  /// writing verified HTTP Range chunks directly to disk offsets with IEEE CRC32
  /// verification and real Pause/Resume support!
  @override
  Future<int> pullQueuedFilesFromPeer({
    required PeerDevice peer,
    required String destinationFolder,
    required SpeedProfile speedProfile,
    bool vaultToVault = false,
    void Function(RealTransferProgress progress)? onProgress,
    void Function(List<SessionManifestFile> manifest)? onManifestLoaded,
  }) async {
    final targetDir = Directory(
      destinationFolder.isEmpty ? _storageDir().path : destinationFolder,
    );
    if (!await targetDir.exists()) {
      await targetDir.create(recursive: true);
    }

    final chunkSize = speedProfile.chunkSizeKb * 1024;
    final concurrency = speedProfile.maxStreams;

    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 12)
      ..maxConnectionsPerHost = concurrency + 2;
    var pulledCount = 0;

    try {
      final listUri = Uri.parse(
        'http://${peer.ip}:${peer.port}/api/turbodrop/files?queuedOnly=1',
      );
      final listReq = await client.getUrl(listUri);
      if (peer.sessionToken.isNotEmpty) {
        listReq.headers.set('X-Turbo-Token', peer.sessionToken);
      }
      final listRes = await listReq.close().timeout(
        const Duration(seconds: 10),
      );
      if (listRes.statusCode != HttpStatus.ok) {
        await listRes.drain<void>();
        return 0;
      }
      final body = await utf8.decoder.bind(listRes).join();
      final decoded = jsonDecode(body) as Map<String, dynamic>;
      final rawFiles = (decoded['files'] as List<dynamic>?) ?? const [];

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
      if (manifest.isNotEmpty) {
        onManifestLoaded?.call(manifest);
      }

      for (final entry in rawFiles.whereType<Map<dynamic, dynamic>>()) {
        final rawName = (entry['name'] ?? '').toString();
        final safeName = _sanitizeName(rawName);
        final totalBytes = (entry['sizeBytes'] as num?)?.toInt() ?? 0;
        final etag = entry['etag']?.toString();
        if (safeName.isEmpty) continue;

        final transferId =
            'pull_${DateTime.now().millisecondsSinceEpoch}_${_secureRng.nextInt(9999)}';
        final partFile = File(
          '${targetDir.path}${Platform.pathSeparator}$safeName.tdpart',
        );
        final finalFile = File(
          '${targetDir.path}${Platform.pathSeparator}$safeName',
        );
        final sw = Stopwatch()..start();
        var downloaded = 0;

        void emitProgress({
          required bool completed,
          bool paused = false,
          bool failed = false,
          String? errorMessage,
        }) {
          final sec = max(sw.elapsedMilliseconds / 1000.0, 0.05);
          final speed = (downloaded / (1024 * 1024)) / sec;
          final p = RealTransferProgress(
            transferId: transferId,
            fileName: safeName,
            peerName: peer.name,
            transferredBytes: min(downloaded, totalBytes),
            totalBytes: totalBytes,
            speedMBps: (failed || paused) ? 0 : speed,
            activeStreams: (completed || failed || paused) ? 0 : concurrency,
            isOutgoing: false,
            completed: completed,
            paused: paused,
            failed: failed,
            errorMessage: errorMessage,
          );
          onProgress?.call(p);
          _incomingProgressController.add(p);
        }

        emitProgress(completed: false);

        try {
          if (totalBytes == 0) {
            await partFile.writeAsBytes(const [], flush: true);
          } else {
            final totalChunks = max(1, (totalBytes / chunkSize).ceil());
            // Pre-allocate exact target file size for parallel random-access writes!
            final preRaf = await partFile.open(mode: FileMode.write);
            try {
              await preRaf.truncate(totalBytes);
            } finally {
              await preRaf.close();
            }

            for (var base = 0; base < totalChunks; base += concurrency) {
              await _waitWhilePaused(
                transferId,
                () => emitProgress(completed: false, paused: true),
              );

              final batchCount = min(concurrency, totalChunks - base);
              final batchFutures = <Future<void>>[];

              for (var k = 0; k < batchCount; k++) {
                final chunkIdx = base + k;
                final start = chunkIdx * chunkSize;
                final end = min(start + chunkSize - 1, totalBytes - 1);

                batchFutures.add(() async {
                  List<int>? verifiedChunk;
                  Object? lastErr;

                  for (var attempt = 1; attempt <= 5; attempt++) {
                    try {
                      final dlUri = Uri.parse(
                        'http://${peer.ip}:${peer.port}/api/turbodrop/download'
                        '?name=${Uri.encodeQueryComponent(safeName)}',
                      );
                      final req = await client.getUrl(dlUri);
                      if (peer.sessionToken.isNotEmpty) {
                        req.headers.set('X-Turbo-Token', peer.sessionToken);
                      }
                      req.headers.set(
                        HttpHeaders.rangeHeader,
                        'bytes=$start-$end',
                      );
                      if (etag != null && etag.isNotEmpty) {
                        req.headers.set('If-Range', etag);
                      }
                      final res = await req.close().timeout(
                        const Duration(seconds: 25),
                      );
                      if (res.statusCode != HttpStatus.partialContent &&
                          res.statusCode != HttpStatus.ok) {
                        await res.drain<void>();
                        lastErr = 'HTTP ${res.statusCode}';
                      } else {
                        final bytes = <int>[];
                        await for (final part in res) {
                          bytes.addAll(part);
                        }
                        final expectedCrc =
                            (res.headers.value('x-chunk-crc32') ??
                                    res.headers.value('x-file-crc32') ??
                                    '')
                                .toUpperCase();
                        final actualCrc = Crc32.hex(bytes);
                        if (expectedCrc.isNotEmpty &&
                            expectedCrc != actualCrc) {
                          lastErr = 'CRC32 mismatch at byte $start';
                        } else {
                          verifiedChunk = bytes;
                          break;
                        }
                      }
                    } catch (e) {
                      lastErr = e;
                    }
                    await Future<void>.delayed(
                      Duration(milliseconds: 220 * attempt),
                    );
                  }

                  if (verifiedChunk == null) {
                    throw HttpException(
                      'Failed pulling chunk $chunkIdx: $lastErr',
                    );
                  }

                  final writeRaf = await partFile.open(
                    mode: FileMode.writeOnlyAppend,
                  );
                  try {
                    await writeRaf.setPosition(start);
                    await writeRaf.writeFrom(verifiedChunk);
                  } finally {
                    await writeRaf.close();
                  }

                  downloaded += verifiedChunk.length;
                  emitProgress(completed: false);
                }());
              }
              await Future.wait(batchFutures);
            }
          }

          final safeFinalFile = await _availableDestinationFile(targetDir, safeName);
          await partFile.rename(safeFinalFile.path);

          final crcHex = await _streamFileCrc32(finalFile);
          final finalLen = await finalFile.length();
          _receivedCount++;
          pulledCount++;

          emitProgress(completed: true);
          _fileController.add(
            IncomingWebFile(
              fileName: safeFinalFile.uri.pathSegments.last,
              sizeBytes: finalLen,
              savedPath: safeFinalFile.path,
              checksumHex: crcHex,
              senderName: peer.name,
              vaultToVault: vaultToVault,
            ),
          );
        } catch (e) {
          if (await partFile.exists()) {
            try {
              await partFile.delete();
            } catch (_) {}
          }
          emitProgress(
            completed: false,
            failed: true,
            errorMessage: e.toString(),
          );
        } finally {
          _pausedTransfers.remove(transferId);
        }
      }
      return pulledCount;
    } catch (_) {
      return pulledCount;
    } finally {
      client.close(force: true);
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

  Directory _storageDir() => Directory(
    _destinationFolder.isEmpty
        ? Directory.systemTemp.path
        : _destinationFolder,
  );

  String _sanitizeName(String raw) =>
      raw.replaceAll(RegExp(r'[^a-zA-Z0-9._\-\u0600-\u06FF ]'), '_')
          .replaceAll(RegExp(r'^\.+'), '')
          .trim();

  /// Never destroys an existing user file when an incoming name collides.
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
      'Content-Type, Range, If-Range, X-Turbo-Token, X-Turbo-File-Name, X-Turbo-Sender-Name, X-Turbo-Upload-Id, X-Turbo-Chunk-Index, X-Turbo-Total-Chunks, X-Turbo-Total-Bytes, X-Chunk-CRC32',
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
          'version': '3.0.0',
          'deviceName': _deviceName,
          'platform': Platform.operatingSystem,
          'readyToReceive': _readyToReceive,
          // Only expose pairing token over LAN discovery while user explicitly has
          // Receive Radar open; when Receive screen is closed, QR token is required!
          if (_readyToReceive) 'pairingToken': _sessionToken,
          'queuedFilesCount': _sharedSendFiles.length,
          'maxParallelStreams': 8,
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

    // ALL routes below require cryptographic session token authentication!
    if (!_isAuthorized(req)) {
      await _sendUnauthorized(req);
      return;
    }

    // 2. Apple-Grade Bidirectional Android ↔ iPhone Safari Bridge (/ios, /, /web-drop)
    if (path == '/' || path == '/ios' || path == '/web-drop') {
      req.response.headers.contentType = ContentType.html;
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
        final sessionId =
            (decoded['sessionId'] ??
                    'sess_${DateTime.now().millisecondsSinceEpoch}')
                .toString();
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

      if (req.method == 'HEAD') {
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
        final raf = await file.open();
        try {
          await raf.setPosition(start);
          final chunkBytes = await raf.read(len);
          req.response.statusCode = HttpStatus.partialContent;
          req.response.headers.set(
            'Content-Range',
            'bytes $start-$end/$totalLen',
          );
          req.response.headers.contentLength = chunkBytes.length;
          req.response.headers.set('X-Chunk-CRC32', Crc32.hex(chunkBytes));
          req.response.add(chunkBytes);
          await req.response.close();
          return;
        } finally {
          await raf.close();
        }
      }

      // Full download (e.g. iPhone Safari 1-tap download) — pure disk-to-socket stream!
      req.response.statusCode = HttpStatus.ok;
      req.response.headers.contentLength = totalLen;
      await req.response.addStream(file.openRead());
      await req.response.close();
      return;
    }

    // 6. Authenticated Chunked Upload Receiver with 8 MB hard chunk size cap!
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
          !RegExp(r'^[a-zA-Z0-9_-]+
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
      if (!_incomingChunkLengths.containsKey(uploadId) &&
          _incomingChunkLengths.length >= _maxConcurrentUploads) {
        req.response.statusCode = HttpStatus.tooManyRequests;
        req.response.write(jsonEncode({'ok': false, 'error': 'Too many concurrent uploads'}));
        await req.response.close();
        return;
      }
      final fileNameHeader = req.headers.value('x-turbo-file-name');
      final fileName = fileNameHeader != null
          ? Uri.decodeComponent(fileNameHeader)
          : 'Incoming_File';
      final senderHeader = req.headers.value('x-turbo-sender-name');
      final senderName = senderHeader != null
          ? Uri.decodeComponent(senderHeader)
          : 'Nearby Device';
      final safeIncomingName = _sanitizeName(fileName);
      final previousExpectedChunks = _incomingExpectedChunks[uploadId];
      final previousExpectedBytes = _incomingExpectedBytes[uploadId];
      final previousFileName = _incomingFileNames[uploadId];
      if ((previousExpectedChunks != null && previousExpectedChunks != totalChunksHeader) ||
          (previousExpectedBytes != null && previousExpectedBytes != totalBytes) ||
          (previousFileName != null && previousFileName != safeIncomingName)) {
        req.response.statusCode = HttpStatus.conflict;
        req.response.write(jsonEncode({'ok': false, 'error': 'Upload metadata changed during transfer'}));
        await req.response.close();
        return;
      }
      _incomingExpectedChunks[uploadId] = totalChunksHeader;
      _incomingExpectedBytes[uploadId] = totalBytes;
      _incomingFileNames[uploadId] = safeIncomingName;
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
        if (byteCount > _maxChunkBytes) {
          exceeded = true;
          break;
        }
        chunks.add(data);
      }

      if (exceeded) {
        req.response.statusCode = HttpStatus.requestEntityTooLarge;
        req.response.headers.contentType = ContentType.json;
        req.response.write(
          jsonEncode({'ok': false, 'error': 'Chunk exceeds 8 MB safety limit'}),
        );
        await req.response.close();
        return;
      }

      final bytes = chunks.takeBytes();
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
      if (!await stageDir.exists()) {
        await stageDir.create(recursive: true);
      }
      final chunkFile = File(
        '${stageDir.path}${Platform.pathSeparator}chunk_${chunkIdx.toString().padLeft(6, '0')}.part',
      );
      final chunkLengths = _incomingChunkLengths.putIfAbsent(uploadId, () => {});
      final previousChunkLength = chunkLengths[chunkIdx] ?? 0;
      final receivedNow = (_incomingBytesByUpload[uploadId] ?? 0) -
          previousChunkLength + bytes.length;
      if (receivedNow > _maxUploadBytes || (totalBytes > 0 && receivedNow > totalBytes)) {
        req.response.statusCode = HttpStatus.requestEntityTooLarge;
        req.response.write(jsonEncode({'ok': false, 'error': 'Upload exceeds declared size limit'}));
        await req.response.close();
        return;
      }
      await chunkFile.writeAsBytes(bytes, flush: true);
      chunkLengths[chunkIdx] = bytes.length;
      _incomingBytesByUpload[uploadId] = receivedNow;
      final watch = _incomingWatchByUpload.putIfAbsent(
        uploadId,
        () => Stopwatch()..start(),
      );
      final sec = max(watch.elapsedMilliseconds / 1000.0, 0.05);
      final speed = (receivedNow / (1024 * 1024)) / sec;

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
          activeStreams: 8,
          isOutgoing: false,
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
      final fileName = _sanitizeName((decoded['fileName'] ?? '').toString());
      if (uploadId.isEmpty || uploadId.length > 96 ||
          !RegExp(r'^[a-zA-Z0-9_-]+
      final senderName = (decoded['senderName'] ?? 'Nearby Device').toString();
      final vaultToVault = decoded['vaultToVault'] == true;
      final totalChunks = (decoded['totalChunks'] as num?)?.toInt() ?? 0;
      final expectedChunks = _incomingExpectedChunks[uploadId];
      final expectedBytes = _incomingExpectedBytes[uploadId];
      final chunkLengths = _incomingChunkLengths[uploadId];
      if (expectedChunks != totalChunks || chunkLengths == null ||
          chunkLengths.length != totalChunks) {
        req.response.statusCode = HttpStatus.conflict;
        req.response.write(jsonEncode({'ok': false, 'error': 'Upload is incomplete or chunk metadata does not match'}));
        await req.response.close();
        return;
      }
      if (totalChunks < 1 || totalChunks > _maxUploadChunks) {
        req.response.statusCode = HttpStatus.badRequest;
        req.response.write(jsonEncode({'ok': false, 'error': 'Invalid chunk count'}));
        await req.response.close();
        return;
      }

      final dir = _storageDir();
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
          (expectedBytes != null && expectedBytes != totalLen)) {
        await partFile.delete();
        req.response.statusCode = HttpStatus.requestEntityTooLarge;
        req.response.write(jsonEncode({'ok': false, 'error': 'Upload exceeds 10 GiB limit'}));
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
      await partFile.rename(finalFile.path);
      try {
        await stageDir.delete(recursive: true);
      } catch (_) {}

      final fullCrc = crcState
          .toRadixString(16)
          .padLeft(8, '0')
          .toUpperCase();
      _receivedCount++;

      final watch = _incomingWatchByUpload.remove(uploadId);
      _incomingBytesByUpload.remove(uploadId);
      _incomingChunkLengths.remove(uploadId);
      _incomingExpectedChunks.remove(uploadId);
      _incomingExpectedBytes.remove(uploadId);
      _incomingFileNames.remove(uploadId);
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
          activeStreams: 8,
          isOutgoing: false,
          completed: true,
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
const CHUNK_SIZE = 512 * 1024;
const CRC_TABLE = (()=>{const t=new Uint32Array(256);for(let i=0;i<256;i++){let c=i;for(let k=0;k<8;k++)c=(c&1)?(0xEDB88320^(c>>>1)):(c>>>1);t[i]=c>>>0;}return t;})();
function crc32Hex(u8){let c=0xFFFFFFFF;for(let i=0;i<u8.length;i++)c=CRC_TABLE[(c^u8[i])&0xFF]^(c>>>8);return((c^0xFFFFFFFF)>>>0).toString(16).padStart(8,'0').toUpperCase();}
function fmt(b){if(b<1024)return b+' B';if(b<1048576)return (b/1024).toFixed(1)+' KB';return (b/1048576).toFixed(2)+' MB';}
function escapeHtml(v){return String(v).replace(/[&<>"']/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));}

async function sendFromIphone(fileList){
  const files = Array.from(fileList || []);
  if(!files.length) return;
  const sessionId = 'ios_' + Date.now();
  const totalBatchBytes = files.reduce((s,f)=>s+f.size, 0);
  let sentBatchBytes = 0;
  let anyFileFailed = false;

  // Notify Android to immediately open SHAREit-style Live Transfer Screen!
  try{
    await fetch('/api/turbodrop/session-start?token='+encodeURIComponent(TOKEN),{
      method:'POST',
      headers:{'Content-Type':'application/json','X-Turbo-Token':TOKEN},
      body:JSON.stringify({
        sessionId,
        senderName:'🍎 iPhone Safari',
        files:files.map(f=>({name:f.name,sizeBytes:f.size,category:'iPhone'}))
      })
    });
  }catch(_){}

  const qEl = document.getElementById('upQueue');
  qEl.innerHTML = files.map((f,idx)=>'<div class="file-row"><div><div class="fname">'+escapeHtml(f.name)+'</div><div class="fmeta" id="st_'+idx+'">⏳ '+fmt(f.size)+'</div></div></div>').join('');

  for(let fi=0; fi<files.length; fi++){
    const file = files[fi];
    const totalChunks = Math.max(1, Math.ceil(file.size / CHUNK_SIZE));
    const uploadId = sessionId + '_' + fi;
    document.getElementById('st_'+fi).textContent = '⚡ جاري الإرسال...';

    for(let ci=0; ci<totalChunks; ci++){
      const slice = new Uint8Array(await file.slice(ci*CHUNK_SIZE, Math.min(file.size,(ci+1)*CHUNK_SIZE)).arrayBuffer());
      const crc = crc32Hex(slice);
      let ok = false;
      for(let attempt=1; attempt<=4; attempt++){
        try{
          const r = await fetch('/api/turbodrop/upload-chunk?token='+encodeURIComponent(TOKEN)+'&uploadId='+uploadId+'&chunk='+ci+'&crc32='+crc,{
            method:'POST',
            headers:{
              'X-Turbo-Token':TOKEN,
              'X-Turbo-Upload-Id':uploadId,
              'X-Turbo-Chunk-Index':String(ci),
              'X-Turbo-Total-Chunks':String(totalChunks),
              'X-Turbo-Total-Bytes':String(file.size),
              'X-Turbo-File-Name':encodeURIComponent(file.name),
              'X-Turbo-Sender-Name':encodeURIComponent('🍎 iPhone'),
              'X-Chunk-CRC32':crc
            },
            body:slice
          });
          if(r.ok){ ok=true; break; }
        }catch(_){}
        await new Promise(res=>setTimeout(res, 250*attempt));
      }
      if(!ok){
        document.getElementById('st_'+fi).textContent = '❌ تعذّر الإرسال — تأكد من بقاء شاشة Safari مفتوحة';
        anyFileFailed = true;
        continue;
      }
      sentBatchBytes += slice.length;
      const pct = totalBatchBytes > 0 ? Math.min(100, Math.round((sentBatchBytes/totalBatchBytes)*100)) : 100;
      document.getElementById('upBar').style.width = pct + '%';
      document.getElementById('upStatus').textContent = '⚡ جاري الإرسال ('+(fi+1)+'/'+files.length+'): ' + pct + '%';
    }

    const cr = await fetch('/api/turbodrop/commit-upload?token='+encodeURIComponent(TOKEN),{
      method:'POST',
      headers:{'Content-Type':'application/json','X-Turbo-Token':TOKEN},
      body:JSON.stringify({uploadId,fileName:file.name,senderName:'🍎 iPhone',totalChunks})
    });
    const cj = await cr.json();
    if(cj.ok){
      document.getElementById('st_'+fi).textContent = '✅ تم الإرسال ('+fmt(file.size)+')';
    }else{
      anyFileFailed = true;
      document.getElementById('st_'+fi).textContent = '❌ '+escapeHtml(cj.error || 'فشل اعتماد الملف');
    }
  }
  document.getElementById('upStatus').textContent = anyFileFailed
    ? '⚠️ انتهت المحاولة مع وجود ملفات لم تكتمل. راجع حالة كل ملف.'
    : '✅ اكتمل إرسال جميع الملفات ('+files.length+') بنجاح.';
}

async function loadFiles(){
  const el = document.getElementById('fileList');
  try{
    const r = await fetch('/api/turbodrop/files?token='+encodeURIComponent(TOKEN),{headers:{'X-Turbo-Token':TOKEN}});
    const d = await r.json();
    if(!d.files || !d.files.length){
      el.innerHTML = '<p class="hint">لا توجد ملفات محددة للإرسال من الأندرويد حالياً — اختر ملفات من الأندرويد ثم اضغط تحديث.</p>';
      return;
    }
    el.innerHTML = d.files.map(f=>'<div class="file-row"><div><div class="fname">'+escapeHtml(f.name)+'</div><div class="fmeta">'+fmt(f.sizeBytes)+'</div></div><a class="dl-btn" href="/api/turbodrop/download?token='+encodeURIComponent(TOKEN)+'&name='+encodeURIComponent(f.name)+'" download>حفظ ⬇️</a></div>').join('');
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
    await _server?.close(force: true);
    _udpSocket?.close();
    await _peerController.close();
    await _fileController.close();
    await _incomingProgressController.close();
    await _sessionController.close();
  }
}
).hasMatch(uploadId) ||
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
      final fileNameHeader = req.headers.value('x-turbo-file-name');
      final fileName = fileNameHeader != null
          ? Uri.decodeComponent(fileNameHeader)
          : 'Incoming_File';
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
        if (byteCount > _maxChunkBytes) {
          exceeded = true;
          break;
        }
        chunks.add(data);
      }

      if (exceeded) {
        req.response.statusCode = HttpStatus.requestEntityTooLarge;
        req.response.headers.contentType = ContentType.json;
        req.response.write(
          jsonEncode({'ok': false, 'error': 'Chunk exceeds 8 MB safety limit'}),
        );
        await req.response.close();
        return;
      }

      final bytes = chunks.takeBytes();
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
      if (!await stageDir.exists()) {
        await stageDir.create(recursive: true);
      }
      final chunkFile = File(
        '${stageDir.path}${Platform.pathSeparator}chunk_${chunkIdx.toString().padLeft(6, '0')}.part',
      );
      await chunkFile.writeAsBytes(bytes, flush: true);

      final receivedNow = (_incomingBytesByUpload[uploadId] ?? 0) + bytes.length;
      _incomingBytesByUpload[uploadId] = receivedNow;
      final watch = _incomingWatchByUpload.putIfAbsent(
        uploadId,
        () => Stopwatch()..start(),
      );
      final sec = max(watch.elapsedMilliseconds / 1000.0, 0.05);
      final speed = (receivedNow / (1024 * 1024)) / sec;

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
          activeStreams: 8,
          isOutgoing: false,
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
      final fileName = _sanitizeName(
        (decoded['fileName'] ?? 'TurboDrop_File').toString(),
      );
      final senderName = (decoded['senderName'] ?? 'Nearby Device').toString();
      final vaultToVault = decoded['vaultToVault'] == true;
      final totalChunks = (decoded['totalChunks'] as num?)?.toInt() ?? 0;

      final dir = _storageDir();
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
        '${dir.path}${Platform.pathSeparator}$fileName.tdpart',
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

      final finalFile = File('${dir.path}${Platform.pathSeparator}$fileName');
      if (await finalFile.exists()) {
        await finalFile.delete();
      }
      await partFile.rename(finalFile.path);
      try {
        await stageDir.delete(recursive: true);
      } catch (_) {}

      final fullCrc = crcState
          .toRadixString(16)
          .padLeft(8, '0')
          .toUpperCase();
      _receivedCount++;

      final watch = _incomingWatchByUpload.remove(uploadId);
      _incomingBytesByUpload.remove(uploadId);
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
          activeStreams: 8,
          isOutgoing: false,
          completed: true,
        ),
      );

      _fileController.add(
        IncomingWebFile(
          fileName: fileName,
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
const CHUNK_SIZE = 512 * 1024;
const CRC_TABLE = (()=>{const t=new Uint32Array(256);for(let i=0;i<256;i++){let c=i;for(let k=0;k<8;k++)c=(c&1)?(0xEDB88320^(c>>>1)):(c>>>1);t[i]=c>>>0;}return t;})();
function crc32Hex(u8){let c=0xFFFFFFFF;for(let i=0;i<u8.length;i++)c=CRC_TABLE[(c^u8[i])&0xFF]^(c>>>8);return((c^0xFFFFFFFF)>>>0).toString(16).padStart(8,'0').toUpperCase();}
function fmt(b){if(b<1024)return b+' B';if(b<1048576)return (b/1024).toFixed(1)+' KB';return (b/1048576).toFixed(2)+' MB';}

async function sendFromIphone(fileList){
  const files = Array.from(fileList || []);
  if(!files.length) return;
  const sessionId = 'ios_' + Date.now();
  const totalBatchBytes = files.reduce((s,f)=>s+f.size, 0);
  let sentBatchBytes = 0;

  // Notify Android to immediately open SHAREit-style Live Transfer Screen!
  try{
    await fetch('/api/turbodrop/session-start?token='+encodeURIComponent(TOKEN),{
      method:'POST',
      headers:{'Content-Type':'application/json','X-Turbo-Token':TOKEN},
      body:JSON.stringify({
        sessionId,
        senderName:'🍎 iPhone Safari',
        files:files.map(f=>({name:f.name,sizeBytes:f.size,category:'iPhone'}))
      })
    });
  }catch(_){}

  const qEl = document.getElementById('upQueue');
  qEl.innerHTML = files.map((f,idx)=>'<div class="file-row"><div><div class="fname">'+f.name+'</div><div class="fmeta" id="st_'+idx+'">⏳ '+fmt(f.size)+'</div></div></div>').join('');

  for(let fi=0; fi<files.length; fi++){
    const file = files[fi];
    const totalChunks = Math.max(1, Math.ceil(file.size / CHUNK_SIZE));
    const uploadId = sessionId + '_' + fi;
    document.getElementById('st_'+fi).textContent = '⚡ جاري الإرسال...';

    for(let ci=0; ci<totalChunks; ci++){
      const slice = new Uint8Array(await file.slice(ci*CHUNK_SIZE, Math.min(file.size,(ci+1)*CHUNK_SIZE)).arrayBuffer());
      const crc = crc32Hex(slice);
      let ok = false;
      for(let attempt=1; attempt<=4; attempt++){
        try{
          const r = await fetch('/api/turbodrop/upload-chunk?token='+encodeURIComponent(TOKEN)+'&uploadId='+uploadId+'&chunk='+ci+'&crc32='+crc,{
            method:'POST',
            headers:{
              'X-Turbo-Token':TOKEN,
              'X-Turbo-Upload-Id':uploadId,
              'X-Turbo-Chunk-Index':String(ci),
              'X-Turbo-Total-Chunks':String(totalChunks),
              'X-Turbo-Total-Bytes':String(file.size),
              'X-Turbo-File-Name':encodeURIComponent(file.name),
              'X-Turbo-Sender-Name':encodeURIComponent('🍎 iPhone'),
              'X-Chunk-CRC32':crc
            },
            body:slice
          });
          if(r.ok){ ok=true; break; }
        }catch(_){}
        await new Promise(res=>setTimeout(res, 250*attempt));
      }
      if(!ok){
        document.getElementById('st_'+fi).textContent = '❌ تعذّر الإرسال — تأكد من بقاء شاشة Safari مفتوحة';
        return;
      }
      sentBatchBytes += slice.length;
      const pct = totalBatchBytes > 0 ? Math.min(100, Math.round((sentBatchBytes/totalBatchBytes)*100)) : 100;
      document.getElementById('upBar').style.width = pct + '%';
      document.getElementById('upStatus').textContent = '⚡ جاري الإرسال ('+(fi+1)+'/'+files.length+'): ' + pct + '%';
    }

    const cr = await fetch('/api/turbodrop/commit-upload?token='+encodeURIComponent(TOKEN),{
      method:'POST',
      headers:{'Content-Type':'application/json','X-Turbo-Token':TOKEN},
      body:JSON.stringify({uploadId,fileName:file.name,senderName:'🍎 iPhone',totalChunks})
    });
    const cj = await cr.json();
    document.getElementById('st_'+fi).textContent = cj.ok ? ('✅ تم الإرسال بنجاح 100% ('+fmt(file.size)+')') : ('❌ '+cj.error);
  }
  document.getElementById('upStatus').textContent = '✅ اكتمل إرسال جميع الملفات ('+files.length+') إلى الأندرويد بنجاح 100%!';
}

async function loadFiles(){
  const el = document.getElementById('fileList');
  try{
    const r = await fetch('/api/turbodrop/files?token='+encodeURIComponent(TOKEN),{headers:{'X-Turbo-Token':TOKEN}});
    const d = await r.json();
    if(!d.files || !d.files.length){
      el.innerHTML = '<p class="hint">لا توجد ملفات محددة للإرسال من الأندرويد حالياً — اختر ملفات من الأندرويد ثم اضغط تحديث.</p>';
      return;
    }
    el.innerHTML = d.files.map(f=>'<div class="file-row"><div><div class="fname">'+f.name+'</div><div class="fmeta">'+fmt(f.sizeBytes)+'</div></div><a class="dl-btn" href="/api/turbodrop/download?token='+encodeURIComponent(TOKEN)+'&name='+encodeURIComponent(f.name)+'" download>حفظ ⬇️</a></div>').join('');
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
    await _server?.close(force: true);
    _udpSocket?.close();
    await _peerController.close();
    await _fileController.close();
    await _incomingProgressController.close();
    await _sessionController.close();
  }
}
).hasMatch(uploadId) ||
          fileName.isEmpty || fileName.length > 240) {
        req.response.statusCode = HttpStatus.badRequest;
        req.response.write(jsonEncode({'ok': false, 'error': 'Invalid upload ID or filename'}));
        await req.response.close();
        return;
      }
      final senderName = (decoded['senderName'] ?? 'Nearby Device').toString();
      final vaultToVault = decoded['vaultToVault'] == true;
      final totalChunks = (decoded['totalChunks'] as num?)?.toInt() ?? 0;

      final dir = _storageDir();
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
        '${dir.path}${Platform.pathSeparator}$fileName.tdpart',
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

      final finalFile = File('${dir.path}${Platform.pathSeparator}$fileName');
      if (await finalFile.exists()) {
        await finalFile.delete();
      }
      await partFile.rename(finalFile.path);
      try {
        await stageDir.delete(recursive: true);
      } catch (_) {}

      final fullCrc = crcState
          .toRadixString(16)
          .padLeft(8, '0')
          .toUpperCase();
      _receivedCount++;

      final watch = _incomingWatchByUpload.remove(uploadId);
      _incomingBytesByUpload.remove(uploadId);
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
          activeStreams: 8,
          isOutgoing: false,
          completed: true,
        ),
      );

      _fileController.add(
        IncomingWebFile(
          fileName: fileName,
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
const CHUNK_SIZE = 512 * 1024;
const CRC_TABLE = (()=>{const t=new Uint32Array(256);for(let i=0;i<256;i++){let c=i;for(let k=0;k<8;k++)c=(c&1)?(0xEDB88320^(c>>>1)):(c>>>1);t[i]=c>>>0;}return t;})();
function crc32Hex(u8){let c=0xFFFFFFFF;for(let i=0;i<u8.length;i++)c=CRC_TABLE[(c^u8[i])&0xFF]^(c>>>8);return((c^0xFFFFFFFF)>>>0).toString(16).padStart(8,'0').toUpperCase();}
function fmt(b){if(b<1024)return b+' B';if(b<1048576)return (b/1024).toFixed(1)+' KB';return (b/1048576).toFixed(2)+' MB';}

async function sendFromIphone(fileList){
  const files = Array.from(fileList || []);
  if(!files.length) return;
  const sessionId = 'ios_' + Date.now();
  const totalBatchBytes = files.reduce((s,f)=>s+f.size, 0);
  let sentBatchBytes = 0;

  // Notify Android to immediately open SHAREit-style Live Transfer Screen!
  try{
    await fetch('/api/turbodrop/session-start?token='+encodeURIComponent(TOKEN),{
      method:'POST',
      headers:{'Content-Type':'application/json','X-Turbo-Token':TOKEN},
      body:JSON.stringify({
        sessionId,
        senderName:'🍎 iPhone Safari',
        files:files.map(f=>({name:f.name,sizeBytes:f.size,category:'iPhone'}))
      })
    });
  }catch(_){}

  const qEl = document.getElementById('upQueue');
  qEl.innerHTML = files.map((f,idx)=>'<div class="file-row"><div><div class="fname">'+f.name+'</div><div class="fmeta" id="st_'+idx+'">⏳ '+fmt(f.size)+'</div></div></div>').join('');

  for(let fi=0; fi<files.length; fi++){
    const file = files[fi];
    const totalChunks = Math.max(1, Math.ceil(file.size / CHUNK_SIZE));
    const uploadId = sessionId + '_' + fi;
    document.getElementById('st_'+fi).textContent = '⚡ جاري الإرسال...';

    for(let ci=0; ci<totalChunks; ci++){
      const slice = new Uint8Array(await file.slice(ci*CHUNK_SIZE, Math.min(file.size,(ci+1)*CHUNK_SIZE)).arrayBuffer());
      const crc = crc32Hex(slice);
      let ok = false;
      for(let attempt=1; attempt<=4; attempt++){
        try{
          const r = await fetch('/api/turbodrop/upload-chunk?token='+encodeURIComponent(TOKEN)+'&uploadId='+uploadId+'&chunk='+ci+'&crc32='+crc,{
            method:'POST',
            headers:{
              'X-Turbo-Token':TOKEN,
              'X-Turbo-Upload-Id':uploadId,
              'X-Turbo-Chunk-Index':String(ci),
              'X-Turbo-Total-Chunks':String(totalChunks),
              'X-Turbo-Total-Bytes':String(file.size),
              'X-Turbo-File-Name':encodeURIComponent(file.name),
              'X-Turbo-Sender-Name':encodeURIComponent('🍎 iPhone'),
              'X-Chunk-CRC32':crc
            },
            body:slice
          });
          if(r.ok){ ok=true; break; }
        }catch(_){}
        await new Promise(res=>setTimeout(res, 250*attempt));
      }
      if(!ok){
        document.getElementById('st_'+fi).textContent = '❌ تعذّر الإرسال — تأكد من بقاء شاشة Safari مفتوحة';
        return;
      }
      sentBatchBytes += slice.length;
      const pct = totalBatchBytes > 0 ? Math.min(100, Math.round((sentBatchBytes/totalBatchBytes)*100)) : 100;
      document.getElementById('upBar').style.width = pct + '%';
      document.getElementById('upStatus').textContent = '⚡ جاري الإرسال ('+(fi+1)+'/'+files.length+'): ' + pct + '%';
    }

    const cr = await fetch('/api/turbodrop/commit-upload?token='+encodeURIComponent(TOKEN),{
      method:'POST',
      headers:{'Content-Type':'application/json','X-Turbo-Token':TOKEN},
      body:JSON.stringify({uploadId,fileName:file.name,senderName:'🍎 iPhone',totalChunks})
    });
    const cj = await cr.json();
    document.getElementById('st_'+fi).textContent = cj.ok ? ('✅ تم الإرسال بنجاح 100% ('+fmt(file.size)+')') : ('❌ '+cj.error);
  }
  document.getElementById('upStatus').textContent = '✅ اكتمل إرسال جميع الملفات ('+files.length+') إلى الأندرويد بنجاح 100%!';
}

async function loadFiles(){
  const el = document.getElementById('fileList');
  try{
    const r = await fetch('/api/turbodrop/files?token='+encodeURIComponent(TOKEN),{headers:{'X-Turbo-Token':TOKEN}});
    const d = await r.json();
    if(!d.files || !d.files.length){
      el.innerHTML = '<p class="hint">لا توجد ملفات محددة للإرسال من الأندرويد حالياً — اختر ملفات من الأندرويد ثم اضغط تحديث.</p>';
      return;
    }
    el.innerHTML = d.files.map(f=>'<div class="file-row"><div><div class="fname">'+f.name+'</div><div class="fmeta">'+fmt(f.sizeBytes)+'</div></div><a class="dl-btn" href="/api/turbodrop/download?token='+encodeURIComponent(TOKEN)+'&name='+encodeURIComponent(f.name)+'" download>حفظ ⬇️</a></div>').join('');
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
    await _server?.close(force: true);
    _udpSocket?.close();
    await _peerController.close();
    await _fileController.close();
    await _incomingProgressController.close();
    await _sessionController.close();
  }
}
).hasMatch(uploadId) ||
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
      final fileNameHeader = req.headers.value('x-turbo-file-name');
      final fileName = fileNameHeader != null
          ? Uri.decodeComponent(fileNameHeader)
          : 'Incoming_File';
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
        if (byteCount > _maxChunkBytes) {
          exceeded = true;
          break;
        }
        chunks.add(data);
      }

      if (exceeded) {
        req.response.statusCode = HttpStatus.requestEntityTooLarge;
        req.response.headers.contentType = ContentType.json;
        req.response.write(
          jsonEncode({'ok': false, 'error': 'Chunk exceeds 8 MB safety limit'}),
        );
        await req.response.close();
        return;
      }

      final bytes = chunks.takeBytes();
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
      if (!await stageDir.exists()) {
        await stageDir.create(recursive: true);
      }
      final chunkFile = File(
        '${stageDir.path}${Platform.pathSeparator}chunk_${chunkIdx.toString().padLeft(6, '0')}.part',
      );
      await chunkFile.writeAsBytes(bytes, flush: true);

      final receivedNow = (_incomingBytesByUpload[uploadId] ?? 0) + bytes.length;
      _incomingBytesByUpload[uploadId] = receivedNow;
      final watch = _incomingWatchByUpload.putIfAbsent(
        uploadId,
        () => Stopwatch()..start(),
      );
      final sec = max(watch.elapsedMilliseconds / 1000.0, 0.05);
      final speed = (receivedNow / (1024 * 1024)) / sec;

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
          activeStreams: 8,
          isOutgoing: false,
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
      final fileName = _sanitizeName(
        (decoded['fileName'] ?? 'TurboDrop_File').toString(),
      );
      final senderName = (decoded['senderName'] ?? 'Nearby Device').toString();
      final vaultToVault = decoded['vaultToVault'] == true;
      final totalChunks = (decoded['totalChunks'] as num?)?.toInt() ?? 0;

      final dir = _storageDir();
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
        '${dir.path}${Platform.pathSeparator}$fileName.tdpart',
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

      final finalFile = File('${dir.path}${Platform.pathSeparator}$fileName');
      if (await finalFile.exists()) {
        await finalFile.delete();
      }
      await partFile.rename(finalFile.path);
      try {
        await stageDir.delete(recursive: true);
      } catch (_) {}

      final fullCrc = crcState
          .toRadixString(16)
          .padLeft(8, '0')
          .toUpperCase();
      _receivedCount++;

      final watch = _incomingWatchByUpload.remove(uploadId);
      _incomingBytesByUpload.remove(uploadId);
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
          activeStreams: 8,
          isOutgoing: false,
          completed: true,
        ),
      );

      _fileController.add(
        IncomingWebFile(
          fileName: fileName,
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
const CHUNK_SIZE = 512 * 1024;
const CRC_TABLE = (()=>{const t=new Uint32Array(256);for(let i=0;i<256;i++){let c=i;for(let k=0;k<8;k++)c=(c&1)?(0xEDB88320^(c>>>1)):(c>>>1);t[i]=c>>>0;}return t;})();
function crc32Hex(u8){let c=0xFFFFFFFF;for(let i=0;i<u8.length;i++)c=CRC_TABLE[(c^u8[i])&0xFF]^(c>>>8);return((c^0xFFFFFFFF)>>>0).toString(16).padStart(8,'0').toUpperCase();}
function fmt(b){if(b<1024)return b+' B';if(b<1048576)return (b/1024).toFixed(1)+' KB';return (b/1048576).toFixed(2)+' MB';}

async function sendFromIphone(fileList){
  const files = Array.from(fileList || []);
  if(!files.length) return;
  const sessionId = 'ios_' + Date.now();
  const totalBatchBytes = files.reduce((s,f)=>s+f.size, 0);
  let sentBatchBytes = 0;

  // Notify Android to immediately open SHAREit-style Live Transfer Screen!
  try{
    await fetch('/api/turbodrop/session-start?token='+encodeURIComponent(TOKEN),{
      method:'POST',
      headers:{'Content-Type':'application/json','X-Turbo-Token':TOKEN},
      body:JSON.stringify({
        sessionId,
        senderName:'🍎 iPhone Safari',
        files:files.map(f=>({name:f.name,sizeBytes:f.size,category:'iPhone'}))
      })
    });
  }catch(_){}

  const qEl = document.getElementById('upQueue');
  qEl.innerHTML = files.map((f,idx)=>'<div class="file-row"><div><div class="fname">'+f.name+'</div><div class="fmeta" id="st_'+idx+'">⏳ '+fmt(f.size)+'</div></div></div>').join('');

  for(let fi=0; fi<files.length; fi++){
    const file = files[fi];
    const totalChunks = Math.max(1, Math.ceil(file.size / CHUNK_SIZE));
    const uploadId = sessionId + '_' + fi;
    document.getElementById('st_'+fi).textContent = '⚡ جاري الإرسال...';

    for(let ci=0; ci<totalChunks; ci++){
      const slice = new Uint8Array(await file.slice(ci*CHUNK_SIZE, Math.min(file.size,(ci+1)*CHUNK_SIZE)).arrayBuffer());
      const crc = crc32Hex(slice);
      let ok = false;
      for(let attempt=1; attempt<=4; attempt++){
        try{
          const r = await fetch('/api/turbodrop/upload-chunk?token='+encodeURIComponent(TOKEN)+'&uploadId='+uploadId+'&chunk='+ci+'&crc32='+crc,{
            method:'POST',
            headers:{
              'X-Turbo-Token':TOKEN,
              'X-Turbo-Upload-Id':uploadId,
              'X-Turbo-Chunk-Index':String(ci),
              'X-Turbo-Total-Chunks':String(totalChunks),
              'X-Turbo-Total-Bytes':String(file.size),
              'X-Turbo-File-Name':encodeURIComponent(file.name),
              'X-Turbo-Sender-Name':encodeURIComponent('🍎 iPhone'),
              'X-Chunk-CRC32':crc
            },
            body:slice
          });
          if(r.ok){ ok=true; break; }
        }catch(_){}
        await new Promise(res=>setTimeout(res, 250*attempt));
      }
      if(!ok){
        document.getElementById('st_'+fi).textContent = '❌ تعذّر الإرسال — تأكد من بقاء شاشة Safari مفتوحة';
        return;
      }
      sentBatchBytes += slice.length;
      const pct = totalBatchBytes > 0 ? Math.min(100, Math.round((sentBatchBytes/totalBatchBytes)*100)) : 100;
      document.getElementById('upBar').style.width = pct + '%';
      document.getElementById('upStatus').textContent = '⚡ جاري الإرسال ('+(fi+1)+'/'+files.length+'): ' + pct + '%';
    }

    const cr = await fetch('/api/turbodrop/commit-upload?token='+encodeURIComponent(TOKEN),{
      method:'POST',
      headers:{'Content-Type':'application/json','X-Turbo-Token':TOKEN},
      body:JSON.stringify({uploadId,fileName:file.name,senderName:'🍎 iPhone',totalChunks})
    });
    const cj = await cr.json();
    document.getElementById('st_'+fi).textContent = cj.ok ? ('✅ تم الإرسال بنجاح 100% ('+fmt(file.size)+')') : ('❌ '+cj.error);
  }
  document.getElementById('upStatus').textContent = '✅ اكتمل إرسال جميع الملفات ('+files.length+') إلى الأندرويد بنجاح 100%!';
}

async function loadFiles(){
  const el = document.getElementById('fileList');
  try{
    const r = await fetch('/api/turbodrop/files?token='+encodeURIComponent(TOKEN),{headers:{'X-Turbo-Token':TOKEN}});
    const d = await r.json();
    if(!d.files || !d.files.length){
      el.innerHTML = '<p class="hint">لا توجد ملفات محددة للإرسال من الأندرويد حالياً — اختر ملفات من الأندرويد ثم اضغط تحديث.</p>';
      return;
    }
    el.innerHTML = d.files.map(f=>'<div class="file-row"><div><div class="fname">'+f.name+'</div><div class="fmeta">'+fmt(f.sizeBytes)+'</div></div><a class="dl-btn" href="/api/turbodrop/download?token='+encodeURIComponent(TOKEN)+'&name='+encodeURIComponent(f.name)+'" download>حفظ ⬇️</a></div>').join('');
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
    await _server?.close(force: true);
    _udpSocket?.close();
    await _peerController.close();
    await _fileController.close();
    await _incomingProgressController.close();
    await _sessionController.close();
  }
}
