import 'dart:io';

/// Enforces TurboDrop's local-network-only transfer boundary.
///
/// Public Internet, multicast, broadcast, unspecified, and non-IPv4 targets
/// are refused before a socket is opened. Loopback is allowed for tests and
/// same-process diagnostics; production QR/discovery supplies RFC1918 LAN IPs.
class LocalNetworkPolicy {
  LocalNetworkPolicy._();

  static bool isLocalTransferAddress(String value) {
    final address = InternetAddress.tryParse(value.trim());
    if (address == null || address.type != InternetAddressType.IPv4) {
      return false;
    }
    final b = address.rawAddress;
    if (b.length != 4) return false;
    final a = b[0], second = b[1], third = b[2], fourth = b[3];

    // A host address alone does not reveal its subnet prefix. Conservatively
    // reject .255 endpoints rather than accidentally treating a common /24
    // directed-broadcast address as a unicast peer.
    if (fourth == 255) return false;

    if (a == 127) return true; // loopback for local tests
    if (a == 10) return true;
    if (a == 172 && second >= 16 && second <= 31) return true;
    if (a == 192 && second == 168) return true;
    if (a == 169 && second == 254) return true; // link-local direct link

    // Explicitly reject unspecified, multicast, broadcast, and public ranges.
    if (a == 0 || a >= 224 || (a == 255 && second == 255)) return false;
    if (a == 100 && second >= 64 && second <= 127) return false; // CGNAT is not a LAN peer
    if (a == 192 && second == 0) return false; // IETF protocol assignments
    if (a == 198 && (second == 18 || second == 19)) return false; // benchmarking
    if (a == 192 && second == 0 && third == 2) return false; // TEST-NET-1
    if (a == 198 && second == 51 && third == 100) return false; // TEST-NET-2
    if (a == 203 && second == 0 && third == 113) return false; // TEST-NET-3
    return false;
  }
}
