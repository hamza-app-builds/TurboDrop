import 'models.dart';

/// Bi-directional Authenticated QR Pairing Payload shared between Sender & Receiver.
/// Encodes direct LAN/Hotspot IP, port, cryptographic per-session token (`tok`),
/// optional LocalOnlyHotspot SSID/password, device name, role, speed profile, and vault flag.
class TurboQrPayload {
  const TurboQrPayload({
    required this.ip,
    required this.port,
    required this.deviceName,
    required this.role,
    required this.speedProfile,
    this.sessionToken = '',
    this.hotspotSsid = '',
    this.hotspotPassword = '',
    this.vaultToVault = false,
  });

  final String ip;
  final int port;
  final String deviceName;
  final String role;
  final SpeedProfile speedProfile;
  final String sessionToken;
  final String hotspotSsid;
  final String hotspotPassword;
  final bool vaultToVault;

  bool get hasHotspotCredentials => hotspotSsid.trim().isNotEmpty;
  bool get isSenderQr => role == 'send';

  String encode() {
    final params = <String, String>{
      'ip': ip,
      'port': '$port',
      'name': deviceName,
      'role': role,
      'mode': _encodeSpeed(speedProfile),
      if (sessionToken.isNotEmpty) 'tok': sessionToken,
      if (hotspotSsid.isNotEmpty) 'ssid': hotspotSsid,
      if (hotspotPassword.isNotEmpty) 'pass': hotspotPassword,
      if (vaultToVault) 'vault': '1',
    };
    return Uri(
      scheme: 'turbodrop',
      host: 'pair',
      queryParameters: params,
    ).toString();
  }

  /// Standard ISO Wi-Fi QR string natively recognized by iPhone Camera & Android!
  static String buildWifiQr({
    required String ssid,
    required String password,
  }) {
    String esc(String v) => v
        .replaceAll(r'\', r'\\')
        .replaceAll(';', r'\;')
        .replaceAll(',', r'\,')
        .replaceAll(':', r'\:');
    return 'WIFI:T:WPA;S:${esc(ssid)};P:${esc(password)};;';
  }

  /// Standard Safari URL QR string for zero-install iPhone ↔ Android transfers!
  static String buildIphoneBridgeUrl({
    required String ip,
    required int port,
    required String token,
  }) {
    return 'http://$ip:$port/ios?token=${Uri.encodeQueryComponent(token)}';
  }

  static TurboQrPayload? tryParse(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return null;

    // Raw IPv4 string fallback (e.g. "192.168.43.1" or "192.168.49.1:53318")
    final ipMatch = RegExp(
      r'^(\d{1,3}(?:\.\d{1,3}){3})(?::(\d+))?$',
    ).firstMatch(trimmed);
    if (ipMatch != null && _isValidIpv4(ipMatch.group(1)!)) {
      final rawPort = int.tryParse(ipMatch.group(2) ?? '') ?? 53318;
      if (rawPort < 1 || rawPort > 65535) return null;
      return TurboQrPayload(
        ip: ipMatch.group(1)!,
        port: rawPort,
        deviceName: 'TurboDrop Peer',
        role: 'receive',
        speedProfile: SpeedProfile.hyperTurbo,
      );
    }

    final uri = Uri.tryParse(trimmed);
    if (uri == null) return null;

    if (uri.scheme == 'turbodrop') {
      final ip = (uri.queryParameters['ip'] ?? '').trim();
      if (ip.isEmpty) return null;
      final port = int.tryParse(uri.queryParameters['port'] ?? '') ?? 53318;
      final name = (uri.queryParameters['name'] ?? 'TurboDrop Peer').trim();
      final role = (uri.queryParameters['role'] ?? '').trim();
      if (role != 'send' && role != 'receive') return null;
      final parsedPort = int.tryParse(uri.queryParameters['port'] ?? '');
      if (parsedPort == null || parsedPort < 1 || parsedPort > 65535) {
        return null;
      }
      if (!_isValidIpv4(ip)) return null;
      final mode = _decodeSpeed(uri.queryParameters['mode'] ?? '');
      final tok = (uri.queryParameters['tok'] ?? '').trim();
      final ssid = (uri.queryParameters['ssid'] ?? '').trim();
      final pass = (uri.queryParameters['pass'] ?? '').trim();
      final vault = uri.queryParameters['vault'] == '1';
      return TurboQrPayload(
        ip: ip,
        port: port,
        deviceName: name.isEmpty ? 'TurboDrop Peer' : name,
        role: role,
        speedProfile: mode,
        sessionToken: tok,
        hotspotSsid: ssid,
        hotspotPassword: pass,
        vaultToVault: vault,
      );
    }

    // Also support scanning a plain http://<ip>:<port>/ios?token=... URL!
    if ((uri.scheme == 'http' || uri.scheme == 'https') &&
        uri.host.isNotEmpty) {
      return TurboQrPayload(
        ip: uri.host,
        port: uri.hasPort ? uri.port : 53318,
        deviceName: 'TurboDrop Peer',
        role: 'receive',
        speedProfile: SpeedProfile.hyperTurbo,
        sessionToken: (uri.queryParameters['token'] ?? '').trim(),
      );
    }

    return null;
  }


  static bool _isValidIpv4(String value) {
    final parts = value.split('.');
    if (parts.length != 4) return false;
    for (final part in parts) {
      final octet = int.tryParse(part);
      if (octet == null || octet < 0 || octet > 255 || part.isEmpty) {
        return false;
      }
    }
    return true;
  }

  static String _encodeSpeed(SpeedProfile profile) => switch (profile) {
    SpeedProfile.hyperTurbo => 'hyperTurbo',
    SpeedProfile.turboStandard => 'turboStandard',
    SpeedProfile.ecoBackground => 'ecoBackground',
  };

  static SpeedProfile _decodeSpeed(String raw) => switch (raw) {
    'turboStandard' => SpeedProfile.turboStandard,
    'ecoBackground' => SpeedProfile.ecoBackground,
    _ => SpeedProfile.hyperTurbo,
  };
}
