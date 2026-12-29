import 'dart:io';
import 'dart:isolate';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:turbodrop/core/models.dart';
import 'package:turbodrop/core/qr_payload.dart';
import 'package:turbodrop/engine/pairing_candidate_runner.dart';
import 'package:turbodrop/engine/turbo_engine.dart';

/// End-to-end basic-path proof with two separate Dart isolates (separate
/// memory and engine instances), simulating the two phones:
///
/// receiver isolate starts its server and emits the exact compact QR text
/// it would display -> sender parses it as if scanned -> a dead candidate
/// times out without consuming the ticket -> authentication succeeds ->
/// a known file is transferred -> receiver verifies bytes + SHA-256.
///
/// Transport note: this VM/CI has no RFC1918 interface (only loopback and a
/// benchmarking address), so the socket itself uses 127.0.0.1 as the test
/// interface while QR candidate selection is separately asserted to reject
/// loopback and select the advertised LAN address. Radio/hotspot behaviour
/// still requires Ahmed's two real devices.
void _receiverIsolate(Map<String, Object?> args) async {
  final reply = args['reply'] as SendPort;
  final destination = args['destination'] as String;
  final expectedBytes = args['expectedBytes'] as int;
  final mode = args['mode'] as String? ?? 'receive';
  final stagedFile = args['stagedFile'] as String? ?? '';
  final engine = TurboEngine();
  final transferAck = ReceivePort();
  try {
    final status = await engine.startLocalServer(
      deviceName: 'Receiver Phone',
      destinationFolder: destination,
      speedProfile: SpeedProfile.hyperTurbo,
      preferredPort: 0,
    );
    if (mode == 'send') {
      await engine.setSharedSendQueue([stagedFile]);
    } else {
      await engine.setReceiveMode(true);
    }
    final qr = TurboQrPayload(
      ip: '127.0.0.1',
      candidateIps: const ['192.168.99.2'],
      port: status.port,
      deviceName: mode == 'send' ? 'Sender Phone' : 'Receiver Phone',
      role: mode,
      speedProfile: SpeedProfile.hyperTurbo,
      pairingTicket: status.pairingTicket,
    ).encode();
    reply.send({
      'type': 'qr',
      'qr': qr,
      'port': status.port,
      'transferAck': transferAck.sendPort,
    });
    if (mode == 'send') {
      await Future<void>.delayed(const Duration(minutes: 2));
      return;
    }

    final received = File('$destination/e2e_speed.bin');
    final deadline = DateTime.now().add(const Duration(seconds: 30));
    while (DateTime.now().isBefore(deadline)) {
      if (await received.exists() && await received.length() == expectedBytes) {
        final bytes = await received.readAsBytes();
        final hash = await Sha256().hash(bytes);
        // The final file is renamed before commit-upload sends its HTTP
        // acknowledgement. Keep the server alive until the sender has
        // received that acknowledgement; otherwise disposal can close the
        // response socket and make this end-to-end test flaky.
        await transferAck.first.timeout(const Duration(seconds: 20));
        reply.send({
          'type': 'done',
          'bytes': bytes.length,
          'sha256': hash.bytes
              .map((b) => b.toRadixString(16).padLeft(2, '0'))
              .join(),
        });
        await engine.dispose();
        return;
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    reply.send({'type': 'error', 'message': 'receiver timed out'});
  } catch (error) {
    reply.send({'type': 'error', 'message': '$error'});
  } finally {
    transferAck.close();
    await engine.dispose();
  }
}

void main() {
  test(
    'QR -> authenticate -> transfer known file -> hash + speed (2 isolates)',
    () async {
      final root = await Directory.systemTemp.createTemp('td_e2e_isolates');
      addTearDown(() async {
        if (await root.exists()) await root.delete(recursive: true);
      });
      final destination = Directory('${root.path}/receiver');
      await destination.create(recursive: true);
      final payload = List<int>.generate(
        4 * 1024 * 1024,
        (i) => (i * 31 + (i >> 8)) & 0xFF,
      );
      final source = File('${root.path}/e2e_speed.bin');
      await source.writeAsBytes(payload, flush: true);
      final sourceHash = await Sha256().hash(payload);
      final sourceHashHex = sourceHash.bytes
          .map((b) => b.toRadixString(16).padLeft(2, '0'))
          .join();

      final messages = ReceivePort();
      final isolate = await Isolate.spawn(_receiverIsolate, {
        'reply': messages.sendPort,
        'destination': destination.path,
        'expectedBytes': payload.length,
      });
      addTearDown(() {
        isolate.kill(priority: Isolate.immediate);
        messages.close();
      });

      final stream = messages.asBroadcastStream();
      final qrMessage =
          await stream
                  .firstWhere((m) => m is Map && m['type'] == 'qr')
                  .timeout(const Duration(seconds: 15))
              as Map;
      final qrText = qrMessage['qr'] as String;
      final port = qrMessage['port'] as int;
      final receiverTransferAck = qrMessage['transferAck'] as SendPort;
      expect(qrText, isNot(contains('127.0.0.1')));
      final parsed = TurboQrPayload.tryParse(qrText)!;
      expect(parsed.addresses, ['192.168.99.2']);
      expect(parsed.isSenderQr, isFalse);

      final sender = TurboEngine();
      addTearDown(sender.dispose);
      const claim = 'e2eclaim0123456789abcdef0123456789';
      // Dead candidate first (short timeout), then the test interface.
      // The ticket must survive the dead candidate and authenticate once.
      final redeem = await redeemPairingCandidates(
        candidateIps: const ['192.168.99.99', '127.0.0.1'],
        perCandidateTimeout: const Duration(milliseconds: 750),
        totalTimeout: const Duration(seconds: 5),
        attempt: (ip) => sender.redeemPairingTicketDetailed(
          ip,
          port: port,
          ticket: parsed.pairingTicket,
          claimId: claim,
        ),
      );
      expect(redeem.ok, isTrue, reason: '${redeem.attemptedIps}');
      expect(redeem.attemptedIps, ['192.168.99.99', '127.0.0.1']);
      final token = redeem.result!.sessionToken!;

      final peer = await sender.probePeerByIp(
        '127.0.0.1',
        port: port,
        sessionToken: token,
      );
      expect(peer, isNotNull);
      expect(
        await sender.confirmPairingTicket(
          '127.0.0.1',
          port: port,
          ticket: parsed.pairingTicket,
          claimId: claim,
        ),
        isTrue,
      );

      final watch = Stopwatch()..start();
      final result = await sender.sendRealFileToPeer(
        peer: peer!,
        filePath: source.path,
        fileName: 'e2e_speed.bin',
        senderName: 'Sender Phone',
        speedProfile: SpeedProfile.hyperTurbo,
      );
      watch.stop();
      expect(result.success, isTrue, reason: result.errorMessage);
      expect(result.bytesSent, payload.length);
      // Tell the receiver isolate that commit-upload's response was
      // consumed before it shuts down its HTTP server.
      receiverTransferAck.send('commit_acknowledged');
      final mbps =
          payload.length / watch.elapsedMicroseconds * 1000000 / (1024 * 1024);
      // ignore: avoid_print
      print(
        'E2E_TRANSFER bytes=${payload.length} '
        'elapsedMs=${watch.elapsedMilliseconds} '
        'speedMiBps=${mbps.toStringAsFixed(2)} sha256=$sourceHashHex',
      );

      final done =
          await stream
                  .firstWhere(
                    (m) =>
                        m is Map &&
                        (m['type'] == 'done' || m['type'] == 'error'),
                  )
                  .timeout(const Duration(seconds: 15))
              as Map;
      expect(done['type'], 'done', reason: '${done['message']}');
      expect(done['bytes'], payload.length);
      expect(done['sha256'], sourceHashHex);
    },
    timeout: const Timeout(Duration(seconds: 60)),
  );

  test(
    'reverse direction: sender QR -> receiver scans -> pull + hash + speed',
    () async {
      final root = await Directory.systemTemp.createTemp('td_e2e_reverse');
      addTearDown(() async {
        if (await root.exists()) await root.delete(recursive: true);
      });
      final senderDir = Directory('${root.path}/sender');
      final receiverDir = Directory('${root.path}/receiver');
      await senderDir.create(recursive: true);
      await receiverDir.create(recursive: true);
      final payload = List<int>.generate(
        2 * 1024 * 1024,
        (i) => (i * 17 + (i >> 7)) & 0xFF,
      );
      final staged = File('${senderDir.path}/e2e_reverse.bin');
      await staged.writeAsBytes(payload, flush: true);
      final expectedHash = await Sha256().hash(payload);
      final expectedHashHex = expectedHash.bytes
          .map((b) => b.toRadixString(16).padLeft(2, '0'))
          .join();

      final messages = ReceivePort();
      final isolate = await Isolate.spawn(_receiverIsolate, {
        'reply': messages.sendPort,
        'destination': senderDir.path,
        'expectedBytes': payload.length,
        'mode': 'send',
        'stagedFile': staged.path,
      });
      addTearDown(() {
        isolate.kill(priority: Isolate.immediate);
        messages.close();
      });
      final qrMessage =
          await messages
                  .firstWhere((m) => m is Map && m['type'] == 'qr')
                  .timeout(const Duration(seconds: 15))
              as Map;
      final parsed = TurboQrPayload.tryParse(qrMessage['qr'] as String)!;
      expect(parsed.isSenderQr, isTrue);
      expect(parsed.addresses, ['192.168.99.2']);

      final receiver = TurboEngine();
      addTearDown(receiver.dispose);
      await receiver.startLocalServer(
        deviceName: 'Receiver Phone',
        destinationFolder: receiverDir.path,
        speedProfile: SpeedProfile.hyperTurbo,
        preferredPort: 0,
      );
      const claim = 'e2ereverse0123456789abcdef012345';
      final redeem = await receiver.redeemPairingTicketDetailed(
        '127.0.0.1',
        port: parsed.port,
        ticket: parsed.pairingTicket,
        claimId: claim,
      );
      expect(redeem.ok, isTrue, reason: '${redeem.failure}');
      final peer = await receiver.probePeerByIp(
        '127.0.0.1',
        port: parsed.port,
        sessionToken: redeem.sessionToken!,
      );
      expect(peer, isNotNull);
      expect(
        await receiver.confirmPairingTicket(
          '127.0.0.1',
          port: parsed.port,
          ticket: parsed.pairingTicket,
          claimId: claim,
        ),
        isTrue,
      );
      final watch = Stopwatch()..start();
      final pulled = await receiver.pullQueuedFilesFromPeer(
        peer: peer!,
        destinationFolder: receiverDir.path,
        speedProfile: SpeedProfile.hyperTurbo,
      );
      watch.stop();
      expect(pulled, 1);
      final received = File('${receiverDir.path}/e2e_reverse.bin');
      expect(await received.length(), payload.length);
      final receivedHash = await Sha256().hash(await received.readAsBytes());
      expect(
        receivedHash.bytes
            .map((b) => b.toRadixString(16).padLeft(2, '0'))
            .join(),
        expectedHashHex,
      );
      final mbps =
          payload.length / watch.elapsedMicroseconds * 1000000 / (1024 * 1024);
      // ignore: avoid_print
      print(
        'E2E_REVERSE bytes=${payload.length} '
        'elapsedMs=${watch.elapsedMilliseconds} '
        'speedMiBps=${mbps.toStringAsFixed(2)} sha256=$expectedHashHex',
      );
    },
    timeout: const Timeout(Duration(seconds: 60)),
  );
}
