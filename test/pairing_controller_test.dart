import 'package:flutter_test/flutter_test.dart';
import 'package:turbodrop/core/models.dart';
import 'package:turbodrop/core/qr_payload.dart';
import 'package:turbodrop/state/app_controller.dart';

void main() {
  test('rejects a QR role mismatch before creating a transfer session', () async {
    final controller = AppController(autoStartServer: false);
    addTearDown(controller.dispose);
    final qr = const TurboQrPayload(
      ip: '192.168.1.20',
      port: 53318,
      deviceName: 'Sender',
      role: 'send',
      speedProfile: SpeedProfile.hyperTurbo,
      sessionToken: '0123456789abcdef0123456789abcdef',
    ).encode();

    final result = await controller.handleScannedQrPayload(
      qr,
      isSendMode: false,
    );

    expect(result.success, isFalse);
    expect(result.message, contains('QR role mismatch'));
    expect(controller.activeSession, isNull);
  });

  test('does not treat raw IP discovery as authenticated QR pairing', () async {
    final controller = AppController(autoStartServer: false);
    addTearDown(controller.dispose);

    final result = await controller.handleScannedQrPayload(
      '192.168.1.20',
      isSendMode: true,
    );

    expect(result.success, isFalse);
    expect(result.message, contains('Missing or invalid pairing token'));
    expect(controller.activeSession, isNull);
  });
}
