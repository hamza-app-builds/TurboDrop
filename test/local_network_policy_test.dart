import 'package:flutter_test/flutter_test.dart';
import 'package:turbodrop/engine/local_network_policy.dart';

void main() {
  test('allows RFC1918 LAN peers and link-local hotspot peers', () {
    for (final ip in [
      '10.0.0.8',
      '10.255.255.254',
      '172.16.0.1',
      '172.31.255.254',
      '192.168.1.20',
      '192.168.43.1',
      '169.254.10.2',
      '127.0.0.1',
    ]) {
      expect(LocalNetworkPolicy.isLocalTransferAddress(ip), isTrue, reason: ip);
    }
  });

  test('refuses public Internet and carrier-grade NAT addresses', () {
    for (final ip in [
      '8.8.8.8',
      '1.1.1.1',
      '100.64.0.1',
      '100.127.255.254',
      '203.0.113.5',
      '198.51.100.8',
    ]) {
      expect(LocalNetworkPolicy.isLocalTransferAddress(ip), isFalse, reason: ip);
    }
  });

  test('refuses malformed, multicast, broadcast, unspecified and IPv6 targets', () {
    for (final ip in [
      '',
      'not-an-ip',
      '0.0.0.0',
      '255.255.255.255',
      '192.168.1.255',
      '10.0.0.255',
      '172.16.4.255',
      '169.254.1.255',
      '224.0.0.1',
      '239.1.2.3',
      '::1',
      '2001:4860:4860::8888',
    ]) {
      expect(LocalNetworkPolicy.isLocalTransferAddress(ip), isFalse, reason: ip);
    }
  });
}
