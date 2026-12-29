import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:turbodrop/engine/network_qos_probe.dart';

void main() {
  test('UDP probe measures real loopback RTT and zero echo loss', () async {
    final server = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(server.close);
    final subscription = server.listen((event) {
      if (event != RawSocketEvent.read) return;
      final datagram = server.receive();
      if (datagram == null) return;
      final decoded = jsonDecode(utf8.decode(datagram.data));
      if (decoded is Map<String, dynamic> && decoded['qosProbe'] is String) {
        server.send(
          utf8.encode(jsonEncode({'qosProbeReply': decoded['qosProbe']})),
          datagram.address,
          datagram.port,
        );
      }
    });
    addTearDown(subscription.cancel);

    final result = await UdpQosProbe.measure(
      host: '127.0.0.1',
      port: server.port,
      attempts: 4,
      timeout: const Duration(milliseconds: 200),
    );
    expect(result.attempts, 4);
    expect(result.responses, 4);
    expect(result.probeLossPercent, 0);
    expect(result.averageRoundTripMs, isNotNull);
    expect(result.minRoundTripMs, lessThanOrEqualTo(result.maxRoundTripMs!));
  });

  test('UDP probe reports missing replies as probe loss, not invented RTT', () async {
    final unused = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = unused.port;
    unused.close();

    final result = await UdpQosProbe.measure(
      host: '127.0.0.1',
      port: port,
      attempts: 2,
      timeout: const Duration(milliseconds: 40),
    );
    expect(result.responses, 0);
    expect(result.probeLossPercent, 100);
    expect(result.averageRoundTripMs, isNull);
  });

  test('invalid probe limits are rejected before opening a socket', () async {
    await expectLater(
      UdpQosProbe.measure(host: '127.0.0.1', attempts: 21),
      throwsArgumentError,
    );
  });
}
