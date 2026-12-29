/// Address rules for QR/discovery pairing between two physical devices.
///
/// Loopback, unspecified, link-local, public, carrier-grade NAT, network and
/// broadcast addresses are never advertised to (or selected for) the other
/// device. In particular, 127.0.0.1 on the scanning phone is that phone
/// itself, not the phone that displayed the QR code.
class PairingAddress {
  PairingAddress._();

  static const List<String> hotspotGateways = [
    '192.168.43.1',
    '192.168.49.1',
    '192.168.137.1',
  ];

  static bool isAdvertisablePeerAddress(String value) {
    final parts = value.trim().split('.');
    if (parts.length != 4) return false;
    final octets = <int>[];
    for (final part in parts) {
      if (part.isEmpty || (part.length > 1 && part.startsWith('0'))) {
        return false;
      }
      final octet = int.tryParse(part);
      if (octet == null || octet < 0 || octet > 255) return false;
      octets.add(octet);
    }
    final a = octets[0];
    final b = octets[1];
    final host = octets[3];
    // .0 is a network address in the /24-style LANs/hotspots TurboDrop uses;
    // .255 is the corresponding directed broadcast. Neither is a peer.
    if (host == 0 || host == 255) return false;
    if (a == 10) return true;
    if (a == 172 && b >= 16 && b <= 31) return true;
    if (a == 192 && b == 168) return true;
    return false;
  }

  static int _rank(String ip, {required bool hotspot}) {
    final gatewayIndex = hotspotGateways.indexOf(ip);
    if (gatewayIndex >= 0) return hotspot ? gatewayIndex : 6 + gatewayIndex;
    if (ip.startsWith('192.168.')) return 3;
    if (ip.startsWith('10.')) return 4;
    return 5; // 172.16.0.0/12
  }

  /// Filters, de-duplicates and ranks candidate peer addresses.
  ///
  /// With hotspot credentials, the SoftAP gateway is tried first. On an
  /// ordinary LAN, 192.168/16 and 10/8 addresses outrank a guessed gateway.
  static List<String> rankedCandidates(
    Iterable<String> values, {
    bool hotspot = false,
    int maxCandidates = 4,
  }) {
    final seen = <String>{};
    final candidates = <String>[];
    for (final value in values) {
      final ip = value.trim();
      if (!isAdvertisablePeerAddress(ip) || !seen.add(ip)) continue;
      candidates.add(ip);
    }
    candidates.sort((a, b) {
      final byRank = _rank(
        a,
        hotspot: hotspot,
      ).compareTo(_rank(b, hotspot: hotspot));
      return byRank != 0 ? byRank : a.compareTo(b);
    });
    if (candidates.length <= maxCandidates) return candidates;
    return candidates.sublist(0, maxCandidates);
  }

  /// Candidates carried by a QR payload, plus the standard Android SoftAP
  /// gateways when (and only when) the payload also carries hotspot
  /// credentials. Invalid payload addresses are dropped before any socket
  /// or ticket redemption is attempted.
  static List<String> qrCandidates(
    Iterable<String> payloadAddresses, {
    required bool hasHotspotCredentials,
  }) {
    return rankedCandidates(
      [...payloadAddresses, if (hasHotspotCredentials) ...hotspotGateways],
      hotspot: hasHotspotCredentials,
      maxCandidates: 6,
    );
  }
}
