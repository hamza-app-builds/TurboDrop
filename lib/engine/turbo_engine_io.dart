import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import '../core/models.dart';
import 'resilient_download_manager.dart';
import 'turbo_engine.dart';
import 'turbo_engine_stub.dart';

TurboEnginePlatform createTurboEnginePlatform() => _IoTurboEngine();

class _IoTurboEngine implements TurboEnginePlatform {
  HttpServer? _server;
  RawDatagramSocket? _udpSocket;
  Timer? _beaconTimer;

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

  final Map<String, String> _sharedSendFiles = {};
  final Map<String, int> _incomingBytesByUpload = {};
  final Map<String, Stopwatch> _incomingWatchByUpload = {};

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
      url: 'http://$_localIp:$_port',
      localIp: _localIp,
      port: _port,
      receivedFilesCount: _receivedCount,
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
    // Prefer Hotspot SoftAP (192.168.43.x / 192.168.49.x) then standard Wi-Fi LAN IPs.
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
                  (decoded['alias'] ?? decoded['deviceName'] ?? 'TurboDrop Peer')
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

              // Reply directly to discovery probes so sender sees us instantly!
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
          : 'TurboDrop Hyper-Turbo v2',
      'readyToReceive': _readyToReceive,
      'port': _port,
      'maxStreams': 16,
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
      // Periodically announce our ready-to-receive beacon every 2s while radar is open!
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
    // Common Android Mobile Hotspot & Wi-Fi Direct gateway IPs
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

  /// Active HTTP /24 subnet radar sweep — discovers REAL TurboDrop devices
  /// even when routers/mobile hotspots block UDP broadcast packets!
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
      // Prioritize gateway (.1) and common DHCP range first!
      for (var host = 1; host <= 254; host++) {
        final ip = '$prefix.$host';
        if (!seenIps.contains(ip)) {
          candidateIps.add(ip);
        }
      }
    }
    // Also probe common Android Hotspot gateway if not already included.
    for (final gw in ['192.168.43.1', '192.168.49.1', '192.168.137.1']) {
      if (!seenIps.contains(gw) && !candidateIps.contains(gw)) {
        candidateIps.insert(0, gw);
      }
    }

    // Probe in fast parallel batches of 32 hosts with 320ms connect timeout.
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
  Future<PeerDevice?> probePeerByIp(String ip, {int port = 53318}) async {
    final cleanIp = ip.trim();
    if (cleanIp.isEmpty) return null;
    final peer = await _quickProbeHttpPeer(cleanIp, port, timeoutMs: 2500);
    if (peer != null) {
      _peerController.add(peer);
    }
    return peer;
  }

  Future<PeerDevice?> _quickProbeHttpPeer(
    String ip,
    int port, {
    required int timeoutMs,
  }) async {
    // Fast TCP reachability check first so dead hosts fail quickly without
    // lingering HttpClient sockets.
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
      );
    } catch (_) {
      return null;
    } finally {
      client.close(force: true);
    }
  }

  /// Sends REAL bytes of a real file from disk to a discovered peer over HTTP
  /// parallel chunks with IEEE CRC32 per chunk, exponential retry, and live progress!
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
    final chunkSize = switch (speedProfile) {
      SpeedProfile.hyperTurbo => 1024 * 1024, // 1 MB chunks
      SpeedProfile.turboStandard => 512 * 1024,
      SpeedProfile.ecoBackground => 256 * 1024,
    };
    final concurrency = switch (speedProfile) {
      SpeedProfile.hyperTurbo => 4,
      SpeedProfile.turboStandard => 2,
      SpeedProfile.ecoBackground => 1,
    };

    final totalChunks = max(1, (totalBytes / chunkSize).ceil());
    final uploadId =
        'tx_${DateTime.now().millisecondsSinceEpoch}_${Random().nextInt(9999)}';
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
      // Upload chunks in parallel batches for real Hyper-Turbo throughput!
      for (var baseIdx = 0; baseIdx < totalChunks; baseIdx += concurrency) {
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

      // Atomic commit on receiver (assembles chunks, validates ZIP/APK EOCD & saves!)
      final commitUri = Uri.parse(
        'http://${peer.ip}:${peer.port}/api/turbodrop/commit-upload',
      );
      final commitReq = await client.postUrl(commitUri);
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

  /// Pulls all files currently queued on a Sender peer over HTTP Range chunks
  /// with per-chunk IEEE CRC32 verification and live progress callbacks.
  /// Used when the Receiver scans the Sender's QR code!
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

    final chunkSize = switch (speedProfile) {
      SpeedProfile.hyperTurbo => 1024 * 1024,
      SpeedProfile.turboStandard => 512 * 1024,
      SpeedProfile.ecoBackground => 256 * 1024,
    };
    final activeStreams = switch (speedProfile) {
      SpeedProfile.hyperTurbo => 4,
      SpeedProfile.turboStandard => 2,
      SpeedProfile.ecoBackground => 1,
    };

    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 12);
    var pulledCount = 0;

    try {
      final listUri = Uri.parse(
        'http://${peer.ip}:${peer.port}/api/turbodrop/files?queuedOnly=1',
      );
      final listReq = await client.getUrl(listUri);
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
            'pull_${DateTime.now().millisecondsSinceEpoch}_${Random().nextInt(9999)}';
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
          bool failed = false,
          String? errorMessage,
        }) {
          final sec = max(sw.elapsedMilliseconds / 1000.0, 0.05);
          final speed = (downloaded / (1024 * 1024)) / sec;
          final p = RealTransferProgress(
            transferId: transferId,
            fileName: safeName,
            peerName: peer.name,
            transferredBytes: downloaded,
            totalBytes: totalBytes,
            speedMBps: failed ? 0 : speed,
            activeStreams: (completed || failed) ? 0 : activeStreams,
            isOutgoing: false,
            completed: completed,
            failed: failed,
            errorMessage: errorMessage,
          );
          onProgress?.call(p);
          _incomingProgressController.add(p);
        }

        emitProgress(completed: false);

        try {
          final sink = partFile.openWrite();
          try {
            if (totalBytes == 0) {
              // Empty file — write 0 bytes cleanly.
            } else {
              var offset = 0;
              while (offset < totalBytes) {
                final end = min(offset + chunkSize - 1, totalBytes - 1);
                List<int>? verifiedChunk;
                Object? lastErr;

                for (var attempt = 1; attempt <= 5; attempt++) {
                  try {
                    final dlUri = Uri.parse(
                      'http://${peer.ip}:${peer.port}/api/turbodrop/download'
                      '?name=${Uri.encodeQueryComponent(safeName)}',
                    );
                    final req = await client.getUrl(dlUri);
                    req.headers.set(
                      HttpHeaders.rangeHeader,
                      'bytes=$offset-$end',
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
                      final expectedCrc = (res.headers.value('x-chunk-crc32') ??
                              res.headers.value('x-file-crc32') ??
                              '')
                          .toUpperCase();
                      final actualCrc = Crc32.hex(bytes);
                      if (expectedCrc.isNotEmpty && expectedCrc != actualCrc) {
                        lastErr = 'CRC32 mismatch at byte $offset';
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
                    'Failed pulling chunk at $offset: $lastErr',
                  );
                }
                sink.add(verifiedChunk);
                offset += verifiedChunk.length;
                downloaded = offset;
                emitProgress(completed: false);
              }
            }
          } finally {
            await sink.flush();
            await sink.close();
          }

          if (await finalFile.exists()) {
            await finalFile.delete();
          }
          await partFile.rename(finalFile.path);

          final fullBytes = await finalFile.readAsBytes();
          final crcHex = Crc32.hex(fullBytes);
          _receivedCount++;
          pulledCount++;

          emitProgress(completed: true);
          _fileController.add(
            IncomingWebFile(
              fileName: safeName,
              sizeBytes: fullBytes.length,
              savedPath: finalFile.path,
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
        }
      }
      return pulledCount;
    } catch (_) {
      return pulledCount;
    } finally {
      client.close(force: true);
    }
  }

  Directory _storageDir() => Directory(
    _destinationFolder.isEmpty
        ? Directory.systemTemp.path
        : _destinationFolder,
  );

  String _sanitizeName(String raw) =>
      raw.replaceAll(RegExp(r'[^a-zA-Z0-9._\-\u0600-\u06FF ]'), '_');

  Future<void> _handleRequest(HttpRequest req) async {
    req.response.headers.set('Access-Control-Allow-Origin', '*');
    req.response.headers.set(
      'Access-Control-Allow-Methods',
      'GET, HEAD, POST, OPTIONS',
    );
    req.response.headers.set(
      'Access-Control-Allow-Headers',
      'Content-Type, Range, If-Range, X-Turbo-File-Name, X-Turbo-Sender-Name, X-Turbo-Upload-Id, X-Turbo-Chunk-Index, X-Turbo-Total-Chunks, X-Turbo-Total-Bytes, X-Chunk-CRC32, X-Turbo-Destination',
    );
    req.response.headers.set(
      'Access-Control-Expose-Headers',
      'Accept-Ranges, Content-Range, Content-Length, ETag, X-Chunk-CRC32, X-File-CRC32',
    );

    if (req.method == 'OPTIONS') {
      req.response.statusCode = HttpStatus.noContent;
      await req.response.close();
      return;
    }

    final path = req.uri.path;
    if (path == '/' || path == '/web-drop') {
      req.response.headers.contentType = ContentType.html;
      req.response.write(_buildResilientWebDropPortalHtml(_deviceName));
      await req.response.close();
      return;
    }

    if (path == '/api/turbodrop/info') {
      req.response.headers.contentType = ContentType.json;
      req.response.write(
        jsonEncode({
          'app': 'TurboDrop',
          'version': '2.4.0',
          'deviceName': _deviceName,
          'platform': Platform.operatingSystem,
          'readyToReceive': _readyToReceive,
          'queuedFilesCount': _sharedSendFiles.length,
          'hyperTurboMaxStreams': 16,
          'resilientDownloadManager': true,
          'destinationFolder': _destinationFolder,
          'receivedCount': _receivedCount,
        }),
      );
      await req.response.close();
      return;
    }

    if (path == '/api/turbodrop/session-start' && req.method == 'POST') {
      try {
        final body = await utf8.decoder.bind(req).join();
        final decoded = jsonDecode(body) as Map<String, dynamic>;
        final sessionId =
            (decoded['sessionId'] ?? 'sess_${DateTime.now().millisecondsSinceEpoch}')
                .toString();
        final senderName = (decoded['senderName'] ?? 'Nearby Device').toString();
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

    if (path == '/api/turbodrop/files' && req.method == 'GET') {
      final queuedOnly = req.uri.queryParameters['queuedOnly'] == '1';
      final list = <Map<String, dynamic>>[];
      final seen = <String>{};
      for (final entry in _sharedSendFiles.entries) {
        final f = File(entry.value);
        if (await f.exists()) {
          final stat = await f.stat();
          seen.add(entry.key);
          list.add({
            'name': entry.key,
            'sizeBytes': stat.size,
            'etag': '"td-${stat.size}-${stat.modified.millisecondsSinceEpoch}"',
          });
        }
      }
      if (!queuedOnly) {
        final dir = _storageDir();
        if (await dir.exists()) {
          await for (final entity in dir.list()) {
            if (entity is File &&
                !entity.path.endsWith('.tdpart') &&
                !entity.path.endsWith('.tdmeta.json')) {
              final name = entity.uri.pathSegments.last;
              if (seen.contains(name)) continue;
              final stat = await entity.stat();
              list.add({
                'name': name,
                'sizeBytes': stat.size,
                'etag':
                    '"td-${stat.size}-${stat.modified.millisecondsSinceEpoch}"',
              });
            }
          }
        }
      }
      req.response.headers.contentType = ContentType.json;
      req.response.write(jsonEncode({'files': list}));
      await req.response.close();
      return;
    }

    if (path == '/api/turbodrop/download' &&
        (req.method == 'GET' || req.method == 'HEAD')) {
      final rawName = req.uri.queryParameters['name'] ?? '';
      final safeName = _sanitizeName(rawName);
      final queuedPath = _sharedSendFiles[safeName];
      final file = queuedPath != null
          ? File(queuedPath)
          : File('${_storageDir().path}${Platform.pathSeparator}$safeName');
      if (safeName.isEmpty || !await file.exists()) {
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
            : totalLen - 1;

        if (start < 0 || start >= totalLen || end < start) {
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

      final allBytes = await file.readAsBytes();
      req.response.statusCode = HttpStatus.ok;
      req.response.headers.contentLength = allBytes.length;
      req.response.headers.set('X-File-CRC32', Crc32.hex(allBytes));
      req.response.add(allBytes);
      await req.response.close();
      return;
    }

    // Real Chunked Upload Receiver with live progress updates on Receiver UI!
    if (path == '/api/turbodrop/upload-chunk' && req.method == 'POST') {
      final uploadId = _sanitizeName(
        req.headers.value('x-turbo-upload-id') ??
            req.uri.queryParameters['uploadId'] ??
            'default',
      );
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

      final chunks = <int>[];
      await for (final data in req) {
        chunks.addAll(data);
      }

      final actualCrc = Crc32.hex(chunks);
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
        '${stageDir.path}${Platform.pathSeparator}chunk_$chunkIdx.bin',
      );
      await chunkFile.writeAsBytes(chunks, flush: true);

      // Broadcast real live receive progress to Receiver UI!
      final sw = _incomingWatchByUpload.putIfAbsent(
        uploadId,
        () => Stopwatch()..start(),
      );
      final recBytes = (_incomingBytesByUpload[uploadId] ?? 0) + chunks.length;
      _incomingBytesByUpload[uploadId] = recBytes;
      final sec = max(sw.elapsedMilliseconds / 1000.0, 0.05);
      final speed = (recBytes / (1024 * 1024)) / sec;

      _incomingProgressController.add(
        RealTransferProgress(
          transferId: uploadId,
          fileName: fileName,
          peerName: senderName,
          transferredBytes: totalBytes > 0 ? min(recBytes, totalBytes) : recBytes,
          totalBytes: totalBytes > 0 ? totalBytes : recBytes,
          speedMBps: speed,
          activeStreams: 4,
          isOutgoing: false,
          completed: false,
        ),
      );

      req.response.headers.contentType = ContentType.json;
      req.response.write(
        jsonEncode({
          'ok': true,
          'chunk': chunkIdx,
          'sizeBytes': chunks.length,
          'crc32': actualCrc,
        }),
      );
      await req.response.close();
      return;
    }

    // Atomic Commit for Chunked Upload
    if (path == '/api/turbodrop/commit-upload' && req.method == 'POST') {
      final body = jsonDecode(await utf8.decoder.bind(req).join())
          as Map<String, dynamic>;
      final uploadId = _sanitizeName((body['uploadId'] ?? '').toString());
      final safeName = _sanitizeName((body['fileName'] ?? 'file.bin').toString());
      final senderName = (body['senderName'] ?? 'Nearby Device').toString();
      final totalChunks = (body['totalChunks'] as int?) ?? 0;
      final vaultToVault = body['vaultToVault'] == true;

      final dir = _storageDir();
      if (!await dir.exists()) await dir.create(recursive: true);
      final stageDir = Directory(
        '${dir.path}${Platform.pathSeparator}.td_stage_$uploadId',
      );
      final finalFile = File('${dir.path}${Platform.pathSeparator}$safeName');
      final partFile = File('${finalFile.path}.tdpart');

      final sink = partFile.openWrite(mode: FileMode.write);
      var rollingCrc = 0;
      var totalSize = 0;
      try {
        for (var i = 0; i < totalChunks; i++) {
          final cf = File(
            '${stageDir.path}${Platform.pathSeparator}chunk_$i.bin',
          );
          if (!await cf.exists()) {
            await sink.close();
            req.response.statusCode = HttpStatus.badRequest;
            req.response.write(
              jsonEncode({'ok': false, 'error': 'Missing chunk $i'}),
            );
            await req.response.close();
            return;
          }
          final data = await cf.readAsBytes();
          rollingCrc = Crc32.compute(data, rollingCrc);
          totalSize += data.length;
          sink.add(data);
        }
        await sink.flush();
      } finally {
        await sink.close();
      }

      final archiveOk = await ArchiveIntegrityValidator.verifyFileIntegrity(
        partFile,
        expectedSize: totalSize,
      );
      if (!archiveOk) {
        req.response.statusCode = HttpStatus.unprocessableEntity;
        req.response.headers.contentType = ContentType.json;
        req.response.write(
          jsonEncode({
            'ok': false,
            'error': 'ZIP/APK archive integrity check failed',
          }),
        );
        await req.response.close();
        return;
      }

      if (await finalFile.exists()) await finalFile.delete();
      await partFile.rename(finalFile.path);
      if (await stageDir.exists()) await stageDir.delete(recursive: true);

      final sw = _incomingWatchByUpload.remove(uploadId);
      _incomingBytesByUpload.remove(uploadId);
      final sec = max((sw?.elapsedMilliseconds ?? 50) / 1000.0, 0.05);
      final avgSpeed = (totalSize / (1024 * 1024)) / sec;

      final crcHex = rollingCrc.toRadixString(16).padLeft(8, '0').toUpperCase();
      _receivedCount++;

      _incomingProgressController.add(
        RealTransferProgress(
          transferId: uploadId,
          fileName: safeName,
          peerName: senderName,
          transferredBytes: totalSize,
          totalBytes: totalSize,
          speedMBps: avgSpeed,
          activeStreams: 4,
          isOutgoing: false,
          completed: true,
        ),
      );

      _fileController.add(
        IncomingWebFile(
          fileName: safeName,
          sizeBytes: totalSize,
          savedPath: finalFile.path,
          checksumHex: crcHex,
          senderName: senderName,
          vaultToVault: vaultToVault,
        ),
      );

      req.response.headers.contentType = ContentType.json;
      req.response.write(
        jsonEncode({
          'ok': true,
          'fileName': safeName,
          'sizeBytes': totalSize,
          'crc32': crcHex,
          'archiveVerified': true,
          'savedPath': finalFile.path,
        }),
      );
      await req.response.close();
      return;
    }

    if (path == '/api/turbodrop/upload' && req.method == 'POST') {
      final rawName =
          req.headers.value('x-turbo-file-name') ??
          req.uri.queryParameters['name'] ??
          'turbodrop_${DateTime.now().millisecondsSinceEpoch}.bin';
      final safeName = _sanitizeName(rawName);
      final chunks = <int>[];
      await for (final data in req) {
        chunks.addAll(data);
      }
      final digest = Crc32.hex(chunks);
      String savedPath = 'memory://$safeName';
      try {
        final dir = _storageDir();
        if (!await dir.exists()) await dir.create(recursive: true);
        final finalFile = File('${dir.path}${Platform.pathSeparator}$safeName');
        final partFile = File('${finalFile.path}.tdpart');
        await partFile.writeAsBytes(chunks, flush: true);
        if (await finalFile.exists()) await finalFile.delete();
        await partFile.rename(finalFile.path);
        savedPath = finalFile.path;
      } catch (_) {}
      _receivedCount++;
      _fileController.add(
        IncomingWebFile(
          fileName: safeName,
          sizeBytes: chunks.length,
          savedPath: savedPath,
          checksumHex: digest,
          senderName: 'Web Drop Browser',
        ),
      );
      req.response.headers.contentType = ContentType.json;
      req.response.write(
        jsonEncode({
          'ok': true,
          'fileName': safeName,
          'sizeBytes': chunks.length,
          'checksum': digest,
          'savedPath': savedPath,
        }),
      );
      await req.response.close();
      return;
    }

    req.response.statusCode = HttpStatus.notFound;
    req.response.write('TurboDrop endpoint not found');
    await req.response.close();
  }

  String _buildResilientWebDropPortalHtml(String deviceName) {
    return '''<!DOCTYPE html>
<html lang="ar" dir="rtl">
<head>
<meta charset="UTF-8" />
<meta name="viewport" content="width=device-width,initial-scale=1" />
<title>TurboDrop Resilient Browser — $deviceName</title>
<style>
  body{margin:0;font-family:system-ui,-apple-system,sans-serif;background:#060B18;color:#F3F7FF;padding:16px}
  .wrap{max-width:620px;margin:0 auto;display:flex;flex-direction:column;gap:14px}
  .card{background:#0E172C;border:1px solid #1E3258;border-radius:20px;padding:20px}
  h1{margin:0 0 6px;background:linear-gradient(90deg,#00F0FF,#3B82F6);-webkit-background-clip:text;-webkit-text-fill-color:transparent;font-size:22px}
  h2{margin:0 0 10px;font-size:15px;color:#00F0FF}
  p{color:#94A3C8;font-size:13px;margin:0 0 10px}
  .drop{display:block;border:2px dashed #00F0FF;border-radius:16px;padding:22px 14px;background:rgba(0,240,255,.05);cursor:pointer;text-align:center}
  button{background:linear-gradient(90deg,#00F0FF,#3B82F6);color:#041016;font-weight:800;border:0;border-radius:12px;padding:11px 16px;font-size:13px;cursor:pointer}
  .bar-wrap{height:10px;background:#060B18;border-radius:99px;overflow:hidden;margin:10px 0}
  .bar{height:100%;width:0%;background:linear-gradient(90deg,#00F0FF,#10E89A);transition:width .2s}
  .file-row{display:flex;align-items:center;justify-content:space-between;gap:10px;padding:10px 0;border-bottom:1px solid #1E3258;font-size:13px}
</style>
</head>
<body>
<div class="wrap">
  <div class="card">
    <h1>⚡ TurboDrop — $deviceName</h1>
    <p>نقل مباشر على الشبكة المحلية مع فحص CRC32 واستكمال تلقائي ضد انقطاع الشبكة.</p>
  </div>
  <div class="card">
    <h2>📤 إرسال ملفات إلى $deviceName</h2>
    <label class="drop" for="fileInput">
      <div style="font-size:30px">🚀</div>
      <div style="font-weight:700;margin-top:6px">اختر ملفاً للإرسال الآمن</div>
      <input id="fileInput" type="file" style="display:none" />
    </label>
    <button style="width:100%;margin-top:10px" onclick="startUpload()">إرسال الآن ⚡</button>
    <div class="bar-wrap"><div id="upBar" class="bar"></div></div>
    <div id="upStatus" style="font-size:12px;color:#10E89A"></div>
  </div>
  <div class="card">
    <h2>📥 تحميل الملفات المحددة من $deviceName</h2>
    <div id="fileList">جاري التحميل...</div>
    <div class="bar-wrap"><div id="dlBar" class="bar"></div></div>
    <div id="dlStatus" style="font-size:12px;color:#00F0FF"></div>
  </div>
</div>
<script>
const CHUNK_SIZE = 512 * 1024;
const CRC_TABLE = (() => { const t = new Uint32Array(256); for(let i=0;i<256;i++){let c=i;for(let k=0;k<8;k++)c=(c&1)?(0xEDB88320^(c>>>1)):(c>>>1);t[i]=c>>>0;} return t; })();
function crc32Hex(u8){let c=0xFFFFFFFF;for(let i=0;i<u8.length;i++)c=CRC_TABLE[(c^u8[i])&0xFF]^(c>>>8);return((c^0xFFFFFFFF)>>>0).toString(16).padStart(8,'0').toUpperCase();}
async function startUpload(){
  const file=document.getElementById('fileInput').files[0]; if(!file) return;
  const totalChunks=Math.max(1,Math.ceil(file.size/CHUNK_SIZE));
  const uploadId='web_'+Date.now();
  for(let i=0;i<totalChunks;i++){
    const slice=new Uint8Array(await file.slice(i*CHUNK_SIZE,Math.min(file.size,(i+1)*CHUNK_SIZE)).arrayBuffer());
    const crc=crc32Hex(slice);
    await fetch('/api/turbodrop/upload-chunk?uploadId='+uploadId+'&chunk='+i+'&crc32='+crc,{
      method:'POST',headers:{'X-Turbo-Upload-Id':uploadId,'X-Turbo-Chunk-Index':String(i),'X-Turbo-Total-Bytes':String(file.size),'X-Turbo-File-Name':encodeURIComponent(file.name),'X-Chunk-CRC32':crc},body:slice
    });
    const pct=Math.round(((i+1)/totalChunks)*100);
    document.getElementById('upBar').style.width=pct+'%';
    document.getElementById('upStatus').textContent='⚡ '+pct+'%';
  }
  const r=await fetch('/api/turbodrop/commit-upload',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({uploadId,fileName:file.name,senderName:'Web Browser',totalChunks})});
  const j=await r.json();
  document.getElementById('upStatus').textContent=j.ok?('✅ تم الإرسال بنجاح 100% (CRC32: '+j.crc32+')'):('❌ '+j.error);
  loadFiles();
}
async function loadFiles(){
  const r=await fetch('/api/turbodrop/files'); const d=await r.json();
  const el=document.getElementById('fileList');
  if(!d.files||!d.files.length){el.innerHTML='<p>لا توجد ملفات محددة حالياً.</p>';return;}
  el.innerHTML=d.files.map(f=>'<div class="file-row"><div><b>'+f.name+'</b><div style="font-size:11px;color:#94A3C8">'+(f.sizeBytes/1048576).toFixed(2)+' MB</div></div><a href="/api/turbodrop/download?name='+encodeURIComponent(f.name)+'" download><button>تحميل ⬇️</button></a></div>').join('');
}
loadFiles();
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
