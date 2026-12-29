import 'models.dart';
import 'pairing_address.dart';

/// Bi-directional authenticated QR pairing payload shared between sender and
/// receiver.
///
/// New QR codes use a compact v2 encoding so the displayed code stays at a
/// low module density that a phone camera can read from another screen:
/// short keys, a capped device name, omitted defaults, and at most three
/// ranked LAN/hotspot candidate addresses. Loopback and other non-peer
/// addresses are never encoded. The parser still accepts the previous
/// verbose encoding so an older TurboDrop build can pair with this one.
class TurboQrPayload {
  const TurboQrPayload({
    required this.ip,
    required this.port,
    required this.deviceName,
    required this.role,
    required this.speedProfile,
    this.candidateIps = const [],
    this.sessionToken = '',
    this.pairingTicket = '',
    this.hotspotSsid = '',
    this.hotspotPassword = '',
    this.vaultToVault = false,
  });

  /// Primary advertised address (first valid candidate), retained for
  /// compatibility with existing callers. May be a legacy invalid value when
  /// parsing an old QR; always use [addresses] for connection attempts.
  final String ip;
  final int port;
  final String deviceName;
  final String role;
  final SpeedProfile speedProfile;

  /// Additional advertised candidate addresses, in advertised order.
  final List<String> candidateIps;

  /// Legacy-only compatibility field; newly encoded QR codes never include it.
  final String sessionToken;
  final String pairingTicket;
  final String hotspotSsid;
  final String hotspotPassword;
  final bool vaultToVault;

  bool get hasHotspotCredentials => hotspotSsid.trim().isNotEmpty;
  bool get isSenderQr => role == 'send';

  /// Valid, ranked peer addresses from this payload. Invalid addresses such
  /// as 127.0.0.1 are removed; standard SoftAP gateways are appended only
  /// when hotspot credentials are present.
  List<String> get addresses => PairingAddress.qrCandidates([
    ip,
    ...candidateIps,
  ], hasHotspotCredentials: hasHotspotCredentials);

  String encode() {
    final candidates = PairingAddress.rankedCandidates(
      [ip, ...candidateIps],
      hotspot: hasHotspotCredentials,
      maxCandidates: 3,
    );
    final name = _shortDeviceName(deviceName);
    final params = <String, String>{
      if (candidates.isNotEmpty) 'i': candidates.first,
      if (candidates.length > 1) 'a': candidates.skip(1).join(','),
      if (port != 53318) 'p': '$port',
      if (name.isNotEmpty) 'n': name,
      'r': isSenderQr ? 's' : 'v',
      if (speedProfile != SpeedProfile.hyperTurbo)
        'm': _encodeSpeed(speedProfile),
      if (pairingTicket.isNotEmpty) 't': pairingTicket,
      if (hotspotSsid.isNotEmpty) 's': hotspotSsid,
      if (hotspotPassword.isNotEmpty) 'w': hotspotPassword,
      if (vaultToVault) 'x': '1',
    };
    return Uri(
      scheme: 'turbodrop',
      host: 'pair',
      queryParameters: params,
    ).toString();
  }

  static String _shortDeviceName(String value) {
    final clean = value.trim().replaceAll(RegExp(r'\s+'), ' ');
    if (clean.length <= 24) return clean;
    return clean.substring(0, 24).trimRight();
  }

  /// Standard ISO Wi-Fi QR string natively recognized by iPhone Camera & Android!
  static String buildWifiQr({required String ssid, required String password}) {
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
    required String ticket,
  }) {
    return 'http://$ip:$port/ios?ticket=${Uri.encodeQueryComponent(ticket)}';
  }

  static TurboQrPayload? tryParse(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return null;

    final ipMatch = RegExp(r'^(\d{1,3}(?:\.\d{1,3}){3})(?::(\d+))?$')
        .firstMatch(trimmed);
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
      final q = uri.queryParameters;
      final ip = (q['i'] ?? q['ip'] ?? '').trim();
      final extra = (q['a'] ?? '')
          .split(',')
          .map((value) => value.trim())
          .where((value) => value.isNotEmpty)
          .toList(growable: false);
      final portText = q['p'] ?? q['port'];
      final parsedPort = portText == null ? 53318 : int.tryParse(portText);
      if (parsedPort == null || parsedPort < 1 || parsedPort > 65535) {
        return null;
      }
      final rawRole = (q['r'] ?? q['role'] ?? '').trim();
      final role = switch (rawRole) {
        's' || 'send' => 'send',
        'v' || 'receive' => 'receive',
        _ => '',
      };
      if (role.isEmpty) return null;
      if (ip.isNotEmpty && !_isValidIpv4(ip)) return null;
      if (extra.any((value) => !_isValidIpv4(value))) return null;
      final name = (q['n'] ?? q['name'] ?? 'TurboDrop Peer').trim();
      final mode = _decodeSpeed(q['m'] ?? q['mode'] ?? '');
      // TD-003: legacy session tokens in QR codes are no longer accepted;
      // only the 180-second one-use ticket pairs a device.
      final ticket = (q['t'] ?? q['ticket'] ?? '').trim();
      final ssid = (q['s'] ?? q['ssid'] ?? '').trim();
      final pass = (q['w'] ?? q['pass'] ?? '').trim();
      final vault = q['x'] == '1' || q['vault'] == '1';
      return TurboQrPayload(
        ip: ip,
        candidateIps: extra,
        port: parsedPort,
        deviceName: name.isEmpty ? 'TurboDrop Peer' : name,
        role: role,
        speedProfile: mode,
        pairingTicket: ticket,
        hotspotSsid: ssid,
        hotspotPassword: pass,
        vaultToVault: vault,
      );
    }

    if ((uri.scheme == 'http' || uri.scheme == 'https') &&
        uri.host.isNotEmpty) {
      return TurboQrPayload(
        ip: uri.host,
        port: uri.hasPort ? uri.port : 53318,
        deviceName: 'TurboDrop Peer',
        role: 'receive',
        speedProfile: SpeedProfile.hyperTurbo,
        pairingTicket: (uri.queryParameters['ticket'] ?? '').trim(),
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
    SpeedProfile.hyperTurbo => 'h',
    SpeedProfile.turboStandard => 't',
    SpeedProfile.ecoBackground => 'e',
  };

  static SpeedProfile _decodeSpeed(String raw) => switch (raw) {
    't' || 'turboStandard' => SpeedProfile.turboStandard,
    'e' || 'ecoBackground' => SpeedProfile.ecoBackground,
    _ => SpeedProfile.hyperTurbo,
  };
}
