import 'package:flutter_test/flutter_test.dart';
import 'package:turbodrop/core/models.dart';
import 'package:turbodrop/core/pairing_address.dart';
import 'package:turbodrop/core/qr_payload.dart';
import 'package:turbodrop/state/app_controller.dart';

void main() {
  const ticket = 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA';

  test('loopback and other non-peer addresses are never advertised', () {
    for (final ip in [
      '127.0.0.1',
      '127.5.0.9',
      '0.0.0.0',
      '169.254.10.2',
      '8.8.8.8',
      '100.64.0.1',
      '192.168.1.0',
      '192.168.1.255',
      '172.32.0.1',
    ]) {
      expect(PairingAddress.isAdvertisablePeerAddress(ip), isFalse, reason: ip);
    }
    final encoded = const TurboQrPayload(
      ip: '127.0.0.1',
      candidateIps: ['0.0.0.0', '169.254.1.2', '192.168.1.20'],
      port: 53318,
      deviceName: 'Android 16 (SM-X216B) with a very long device name',
      role: 'send',
      speedProfile: SpeedProfile.hyperTurbo,
      pairingTicket: ticket,
    ).encode();
    expect(encoded, isNot(contains('127.0.0.1')));
    expect(encoded, isNot(contains('169.254')));
    final parsed = TurboQrPayload.tryParse(encoded)!;
    expect(parsed.addresses, ['192.168.1.20']);
    expect(parsed.deviceName.length, lessThanOrEqualTo(24));
  });

  test('real candidate after loopback is selected; hotspot gateway first', () {
    final parsed = TurboQrPayload.tryParse(
      'turbodrop://pair?ip=127.0.0.1&port=53318&name=Peer&role=receive'
      '&ticket=$ticket&ssid=TurboDropHotspot&pass=secret123',
    )!;
    expect(parsed.addresses.first, '192.168.43.1');
    expect(parsed.addresses, isNot(contains('127.0.0.1')));

    expect(
      PairingAddress.rankedCandidates([
        '172.20.0.5',
        '10.0.0.8',
        '192.168.1.20',
        '192.168.43.1',
      ]),
      ['192.168.1.20', '10.0.0.8', '172.20.0.5', '192.168.43.1'],
    );
  });

  test('compact QR round-trips both directions within a camera budget', () {
    for (final role in ['send', 'receive']) {
      final payload = TurboQrPayload(
        ip: '192.168.43.1',
        candidateIps: const ['192.168.1.20', '10.0.0.8'],
        port: 53318,
        deviceName: 'Android 16 (SM-X216B)',
        role: role,
        speedProfile: SpeedProfile.hyperTurbo,
        hotspotSsid: 'AndroidShare_9421',
        hotspotPassword: 'td-secret-pass',
        pairingTicket: ticket,
      );
      final encoded = payload.encode();
      // A dense screen QR was the reverse-direction scan failure. Keep the
      // complete contract (3 candidates + hotspot + 256-bit ticket) short.
      expect(encoded.length, lessThanOrEqualTo(190), reason: encoded);
      final parsed = TurboQrPayload.tryParse(encoded)!;
      expect(parsed.role, role);
      expect(parsed.addresses.first, '192.168.43.1');
      expect(parsed.addresses, containsAll(['192.168.1.20', '10.0.0.8']));
      expect(parsed.pairingTicket, ticket);
      expect(parsed.hotspotSsid, 'AndroidShare_9421');
      expect(parsed.hotspotPassword, 'td-secret-pass');
    }
  });

  test('old verbose QR still parses', () {
    final parsed = TurboQrPayload.tryParse(
      'turbodrop://pair?ip=192.168.1.20&port=53318&name=Old+Phone'
      '&role=send&mode=turboStandard&ticket=$ticket',
    )!;
    expect(parsed.isSenderQr, isTrue);
    expect(parsed.speedProfile, SpeedProfile.turboStandard);
    expect(parsed.addresses, ['192.168.1.20']);
  });

  test('loopback-only QR fails fast without creating a session', () async {
    final controller = AppController(autoStartServer: false);
    addTearDown(controller.dispose);
    final qr = const TurboQrPayload(
      ip: '127.0.0.1',
      port: 53318,
      deviceName: 'Android 16 (SM-X216B)',
      role: 'send',
      speedProfile: SpeedProfile.hyperTurbo,
      pairingTicket: ticket,
    ).encode();
    final result = await controller
        .handleScannedQrPayload(qr, isSendMode: false)
        .timeout(const Duration(seconds: 2));
    expect(result.success, isFalse);
    expect(result.message, contains('عنوان الجهاز في QR غير صالح'));
    expect(controller.activeSession, isNull);
  });
}
