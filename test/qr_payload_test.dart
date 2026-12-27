import 'package:flutter_test/flutter_test.dart';
import 'package:turbodrop/core/models.dart';
import 'package:turbodrop/core/qr_payload.dart';

void main() {
  group('TurboDrop QR payload validation', () {
    test('round trips a valid sender payload', () {
      const payload = TurboQrPayload(
        ip: '192.168.49.1',
        port: 53318,
        deviceName: 'Sender',
        role: 'send',
        speedProfile: SpeedProfile.turboStandard,
        sessionToken: 'session-token',
      );
      final parsed = TurboQrPayload.tryParse(payload.encode());
      expect(parsed, isNotNull);
      expect(parsed!.role, 'send');
      expect(parsed.ip, '192.168.49.1');
      expect(parsed.port, 53318);
      expect(parsed.speedProfile, SpeedProfile.turboStandard);
      expect(parsed.sessionToken, 'session-token');
    });

    test('rejects missing or unknown roles', () {
      expect(
        TurboQrPayload.tryParse('turbodrop://pair?ip=192.168.1.2&port=53318'),
        isNull,
      );
      expect(
        TurboQrPayload.tryParse(
          'turbodrop://pair?ip=192.168.1.2&port=53318&role=admin',
        ),
        isNull,
      );
    });

    test('rejects malformed IP and out-of-range port', () {
      expect(
        TurboQrPayload.tryParse(
          'turbodrop://pair?ip=999.1.1.1&port=53318&role=send',
        ),
        isNull,
      );
      expect(
        TurboQrPayload.tryParse(
          'turbodrop://pair?ip=192.168.1.2&port=70000&role=send',
        ),
        isNull,
      );
    });

    test('accepts a valid raw IPv4 address with default port', () {
      final parsed = TurboQrPayload.tryParse('192.168.1.20');
      expect(parsed, isNotNull);
      expect(parsed!.role, 'receive');
      expect(parsed.port, 53318);
    });

    test('rejects invalid raw IPv4 address', () {
      expect(TurboQrPayload.tryParse('300.168.1.20'), isNull);
    });
  });
}
