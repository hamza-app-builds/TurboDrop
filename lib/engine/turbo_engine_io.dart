import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../core/models.dart';
import 'turbo_engine.dart';
import 'turbo_engine_stub.dart';

TurboEnginePlatform createTurboEnginePlatform() => _IoTurboEngine();

class _IoTurboEngine implements TurboEnginePlatform {
  HttpServer? _server;
  RawDatagramSocket? _udpSocket;
  final _peerController = StreamController<PeerDevice>.broadcast();
  final _fileController = StreamController<IncomingWebFile>.broadcast();

  String _deviceName = 'TurboDrop Device';
  String _destinationFolder = '';
  int _port = 53318;
  String _localIp = '127.0.0.1';
  int _receivedCount = 0;

  @override
  Stream<PeerDevice> get onPeerDiscovered => _peerController.stream;

  @override
  Stream<IncomingWebFile> get onIncomingWebFile => _fileController.stream;

  @override
  Future<WebDropStatus> startLocalServer({
    required String deviceName,
    required String destinationFolder,
    required SpeedProfile speedProfile,
  }) async {
    _deviceName = deviceName;
    _destinationFolder = destinationFolder;
    _localIp = await _resolveLocalIpv4();

    if (_server == null) {
      try {
        _server = await HttpServer.bind(InternetAddress.anyIPv4, 53318);
      } catch (_) {
        _server = await HttpServer.bind(InternetAddress.anyIPv4, 0);
      }
      _port = _server!.port;
      _server!.listen(_handleRequest);
    }

    await _startUdpDiscovery();

    return WebDropStatus(
      isRunning: true,
      url: 'http://$_localIp:$_port',
      localIp: _localIp,
      port: _port,
      receivedFilesCount: _receivedCount,
    );
  }

  Future<String> _resolveLocalIpv4() async {
    try {
      final interfaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
        includeLoopback: false,
      );
      for (final iface in interfaces) {
        for (final addr in iface.addresses) {
          if (!addr.isLoopback && !addr.address.startsWith('169.254.')) {
            return addr.address;
          }
        }
      }
    } catch (_) {
      // Fallback to loopback when network interfaces are restricted.
    }
    return '127.0.0.1';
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
          if (senderIp == _localIp) return;
          try {
            final decoded = jsonDecode(utf8.decode(dg.data));
            if (decoded is Map<String, dynamic>) {
              final alias =
                  (decoded['alias'] ?? decoded['deviceName'] ?? 'Nearby Device')
                      .toString();
              final protocol =
                  decoded['protocol']?.toString() ??
                  (decoded.containsKey('fingerprint')
                      ? 'LocalSend v2'
                      : 'TurboDrop Hyper-Turbo');
              final port = (decoded['port'] is int)
                  ? decoded['port'] as int
                  : 53318;
              _peerController.add(
                PeerDevice(
                  id: 'lan_$senderIp',
                  name: alias,
                  platform: _guessPlatform(
                    decoded['deviceModel']?.toString() ?? '',
                  ),
                  ip: senderIp,
                  port: port,
                  protocolLabel: protocol,
                  linkBand: '5GHz LAN Direct',
                  estimatedMbps: 866,
                ),
              );
            }
          } catch (_) {
            // Ignore malformed packets on LAN.
          }
        }
      });
    } catch (_) {
      // Port 53317 may be held by another instance; gracefully skip UDP bind.
    }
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
  Future<void> broadcastDiscoveryPing({
    required String deviceName,
    required CompatMode mode,
  }) async {
    _deviceName = deviceName;
    final socket = _udpSocket;
    if (socket == null) return;
    final payload = jsonEncode({
      'alias': deviceName,
      'deviceName': deviceName,
      'deviceModel': Platform.operatingSystem,
      'protocol': mode == CompatMode.localSendProtocol
          ? 'LocalSend v2'
          : 'TurboDrop Hyper-Turbo v1',
      'port': _port,
      'maxStreams': 16,
      'announce': true,
    });
    try {
      socket.send(
        utf8.encode(payload),
        InternetAddress('255.255.255.255'),
        53317,
      );
    } catch (_) {
      // Broadcast may be blocked in sandboxed environments.
    }
  }

  Future<void> _handleRequest(HttpRequest req) async {
    req.response.headers.set('Access-Control-Allow-Origin', '*');
    req.response.headers.set(
      'Access-Control-Allow-Methods',
      'GET, POST, OPTIONS',
    );
    req.response.headers.set(
      'Access-Control-Allow-Headers',
      'Content-Type, X-Turbo-File-Name, X-Turbo-Chunk-Index, X-Turbo-Destination',
    );

    if (req.method == 'OPTIONS') {
      req.response.statusCode = HttpStatus.noContent;
      await req.response.close();
      return;
    }

    final path = req.uri.path;
    if (path == '/' || path == '/web-drop') {
      req.response.headers.contentType = ContentType.html;
      req.response.write(_buildWebDropPortalHtml(_deviceName));
      await req.response.close();
      return;
    }

    if (path == '/api/turbodrop/info') {
      req.response.headers.contentType = ContentType.json;
      req.response.write(
        jsonEncode({
          'app': 'TurboDrop',
          'deviceName': _deviceName,
          'platform': Platform.operatingSystem,
          'hyperTurboMaxStreams': 16,
          'protocols': ['turbodrop-v1', 'web-drop', 'localsend-v2'],
          'destinationFolder': _destinationFolder,
          'receivedCount': _receivedCount,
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

    if (path == '/api/turbodrop/upload' && req.method == 'POST') {
      final rawName =
          req.headers.value('x-turbo-file-name') ??
          req.uri.queryParameters['name'] ??
          'turbodrop_${DateTime.now().millisecondsSinceEpoch}.bin';
      final safeName = rawName.replaceAll(RegExp(r'[^a-zA-Z0-9._\-\u0600-\u06FF ]'), '_');
      final chunks = <int>[];
      await for (final data in req) {
        chunks.addAll(data);
      }
      final digest = TurboEngine.computeIntegrityHash(chunks);
      String savedPath = 'memory://$safeName';
      try {
        final dir = Directory(
          _destinationFolder.isEmpty
              ? Directory.systemTemp.path
              : _destinationFolder,
        );
        if (!await dir.exists()) {
          await dir.create(recursive: true);
        }
        final outFile = File('${dir.path}${Platform.pathSeparator}$safeName');
        await outFile.writeAsBytes(chunks, flush: true);
        savedPath = outFile.path;
      } catch (_) {
        // Keep virtual path if OS storage path is read-only.
      }
      _receivedCount++;
      _fileController.add(
        IncomingWebFile(
          fileName: safeName,
          sizeBytes: chunks.length,
          savedPath: savedPath,
          checksumHex: digest,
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

  String _buildWebDropPortalHtml(String deviceName) {
    return '''<!DOCTYPE html>
<html lang="ar" dir="rtl">
<head>
<meta charset="UTF-8" />
<meta name="viewport" content="width=device-width,initial-scale=1" />
<title>TurboDrop Web Drop — $deviceName</title>
<style>
  body{margin:0;font-family:system-ui,-apple-system,sans-serif;background:#060B18;color:#F3F7FF;display:flex;align-items:center;justify-content:center;min-height:100vh;padding:16px}
  .card{max-width:480px;width:100%;background:#0E172C;border:1px solid #1E3258;border-radius:24px;padding:28px;text-align:center;box-shadow:0 20px 60px rgba(0,240,255,.12)}
  h1{margin:0 0 8px;background:linear-gradient(90deg,#00F0FF,#3B82F6);-webkit-background-clip:text;-webkit-text-fill-color:transparent;font-size:28px}
  p{color:#94A3C8;font-size:14px;margin:0 0 20px}
  .drop{border:2px dashed #00F0FF;border-radius:18px;padding:34px 16px;background:rgba(0,240,255,.05);cursor:pointer;transition:.2s}
  .drop:hover{background:rgba(0,240,255,.12)}
  button{margin-top:16px;background:linear-gradient(90deg,#00F0FF,#3B82F6);color:#041016;font-weight:800;border:0;border-radius:14px;padding:14px 24px;width:100%;font-size:16px;cursor:pointer}
  #status{margin-top:16px;font-size:13px;color:#10E89A;min-height:20px}
</style>
</head>
<body>
  <div class="card">
    <h1>⚡ TurboDrop Web Drop</h1>
    <p>متصل مباشرة بجهاز: <b>$deviceName</b> — سرعة محلية بدون إنترنت وبدون تثبيت تطبيق</p>
    <label class="drop" for="fileInput">
      <div style="font-size:38px">🚀</div>
      <div style="font-weight:700;margin-top:8px">اضغط لاختيار ملفات أو اسحبها هنا</div>
      <div style="font-size:12px;color:#94A3C8;margin-top:4px">صور • فيديوهات 4K • تطبيقات APK • مستندات</div>
      <input id="fileInput" type="file" multiple style="display:none" />
    </label>
    <button onclick="sendFiles()">إرسال فوري بوضع التربو ⚡</button>
    <div id="status"></div>
  </div>
<script>
async function sendFiles(){
  const files = document.getElementById('fileInput').files;
  const st = document.getElementById('status');
  if(!files.length){ st.textContent='اختر ملفاً واحداً على الأقل أولاً'; return; }
  for(const f of files){
    st.textContent='جاري إرسال ' + f.name + '...';
    const res = await fetch('/api/turbodrop/upload?name='+encodeURIComponent(f.name), {
      method:'POST',
      headers:{'X-Turbo-File-Name': encodeURIComponent(f.name)},
      body: f
    });
    const j = await res.json();
    st.textContent='✅ تم إرسال ' + f.name + ' بنجاح (Checksum: ' + j.checksum + ')';
  }
}
</script>
</body>
</html>''';
  }

  @override
  Future<void> dispose() async {
    await _server?.close(force: true);
    _udpSocket?.close();
    await _peerController.close();
    await _fileController.close();
  }
}
