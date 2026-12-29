import 'package:flutter_test/flutter_test.dart';
import 'package:turbodrop/core/models.dart';
import 'package:turbodrop/core/qr_payload.dart';

void main() {
  test('encodes and parses sender and receiver QR roles', () {
    const receiver = TurboQrPayload(
      ip: '192.168.1.20',
      port: 53318,
      deviceName: 'Receiver',
      role: 'receive',
      speedProfile: SpeedProfile.turboStandard,
      pairingTicket: 'rrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrrr',
    );
    const sender = TurboQrPayload(
      ip: '192.168.1.21',
      port: 53318,
      deviceName: 'Sender',
      role: 'send',
      speedProfile: SpeedProfile.hyperTurbo,
      pairingTicket: 'sssssssssssssssssssssssssssssssssssssssssss',
    );

    expect(receiver.encode(), isNot(contains('tok=')));
    expect(sender.encode(), isNot(contains('tok=')));
    expect(receiver.encode(), contains('t='));
    final iphoneUrl = TurboQrPayload.buildIphoneBridgeUrl(
      ip: receiver.ip,
      port: receiver.port,
      ticket: receiver.pairingTicket,
    );
    expect(iphoneUrl, contains('t='));
    expect(iphoneUrl, isNot(contains('token=')));

    final parsedReceiver = TurboQrPayload.tryParse(receiver.encode());
    final parsedSender = TurboQrPayload.tryParse(sender.encode());

    expect(parsedReceiver?.isSenderQr, isFalse);
    expect(parsedReceiver?.ip, receiver.ip);
    expect(parsedReceiver?.port, receiver.port);
    expect(parsedReceiver?.pairingTicket, receiver.pairingTicket);
    expect(receiver.encode(), isNot(contains('tok=')));
    expect(receiver.encode(), contains('t='));
    expect(parsedSender?.isSenderQr, isTrue);
    expect(parsedSender?.ip, sender.ip);
    expect(parsedSender?.pairingTicket, sender.pairingTicket);
    expect(sender.encode(), isNot(contains('tok=')));
  });

  test('rejects invalid role, IPv4 address, and port', () {
    expect(
      TurboQrPayload.tryParse(
        'turbodrop://pair?ip=192.168.1.2&port=53318&role=unknown',
      ),
      isNull,
    );
    expect(
      TurboQrPayload.tryParse(
        'turbodrop://pair?ip=not-an-ip&port=53318&role=send',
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
  test(
    'accepts a valid raw IPv4 address and rejects invalid raw addresses',
    () {
      final parsed = TurboQrPayload.tryParse('192.168.1.20');
      expect(parsed, isNotNull);
      expect(parsed!.role, 'receive');
      expect(parsed.port, 53318);
      expect(TurboQrPayload.tryParse('300.168.1.20'), isNull);
    },
  );

  test('legacy tok/token QR credentials are no longer accepted (TD-003)', () {
    final legacy = TurboQrPayload.tryParse(
      'turbodrop://pair?ip=192.168.1.20&port=53318&name=Old&role=receive'
      '&tok=0123456789abcdef0123456789abcdef',
    );
    expect(legacy, isNotNull);
    expect(legacy!.sessionToken, isEmpty);
    expect(legacy.pairingTicket, isEmpty);

    final legacyUrl = TurboQrPayload.tryParse(
      'http://192.168.1.20:53318/ios?token=0123456789abcdef0123456789abcdef',
    );
    expect(legacyUrl, isNotNull);
    expect(legacyUrl!.sessionToken, isEmpty);
    expect(legacyUrl.pairingTicket, isEmpty);
  });
}
