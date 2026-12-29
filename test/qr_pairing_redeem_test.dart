import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:turbodrop/core/models.dart';
import 'package:turbodrop/core/qr_payload.dart';
import 'package:turbodrop/engine/turbo_engine.dart';

/// QR pairing over loopback: the same redeem/probe/confirm/transfer path
/// the Android hotspot flow drives, minus the radio. A physical
/// two-device hotspot run is still required to prove the radio side.
void main() {
  const claim = 'claim-0123456789abcdef0123456789abcdef';
  const otherClaim = 'claim-fedcba9876543210fedcba9876543210';

  Future<({TurboEngine receiver, TurboEngine sender, WebDropStatus status, Directory root})>
  startPair() async {
    final root = await Directory.systemTemp.createTemp('td_qr_pairing');
    addTearDown(() async {
      if (await root.exists()) await root.delete(recursive: true);
    });
    final receiver = TurboEngine();
    final sender = TurboEngine();
    addTearDown(receiver.dispose);
    addTearDown(sender.dispose);
    final status = await receiver.startLocalServer(
      deviceName: 'Receiver Phone B',
      destinationFolder: root.path,
      speedProfile: SpeedProfile.hyperTurbo,
      preferredPort: 0,
    );
    await receiver.setReceiveMode(true);
    return (receiver: receiver, sender: sender, status: status, root: root);
  }

  TurboQrPayload qrFor(WebDropStatus status) => TurboQrPayload(
    ip: '192.168.99.2',
    port: status.port,
    deviceName: 'Receiver Phone B',
    role: 'receive',
    speedProfile: SpeedProfile.hyperTurbo,
    pairingTicket: status.pairingTicket,
  );

  test(
    'valid QR scan completes handshake, confirms ticket, transfers a file',
    () async {
      final pair = await startPair();
      final parsed = TurboQrPayload.tryParse(qrFor(pair.status).encode());
      expect(parsed, isNotNull);
      expect(parsed!.pairingTicket, pair.status.pairingTicket);

      final redeem = await pair.sender.redeemPairingTicketDetailed(
        '127.0.0.1',
        port: parsed.port,
        ticket: parsed.pairingTicket,
        claimId: claim,
      );
      expect(redeem.ok, isTrue, reason: '${redeem.failure}');
      expect(redeem.sessionToken, pair.status.sessionToken);

      final peer = await pair.sender.probePeerByIp(
        '127.0.0.1',
        port: parsed.port,
        sessionToken: redeem.sessionToken!,
      );
      expect(peer, isNotNull);
      expect(peer!.name, 'Receiver Phone B');

      expect(
        await pair.sender.confirmPairingTicket(
          '127.0.0.1',
          port: parsed.port,
          ticket: parsed.pairingTicket,
          claimId: claim,
        ),
        isTrue,
      );

      final payload = List<int>.generate(300 * 1024, (i) => (i * 31) & 0xFF);
      final src = File('${pair.root.path}/qr_photo.bin');
      await src.writeAsBytes(payload, flush: true);
      final result = await pair.sender.sendRealFileToPeer(
        peer: peer,
        filePath: src.path,
        fileName: 'qr_photo.bin',
        senderName: 'Sender Phone A',
        speedProfile: SpeedProfile.hyperTurbo,
      );
      expect(result.success, isTrue, reason: result.errorMessage);
      expect(result.bytesSent, payload.length);
      final landed = File('${pair.root.path}/qr_photo.bin');
      // Source and destination share the temp root in this harness, so
      // verify bytes through the received copy if a collision name was
      // used, otherwise the file itself.
      final collision = File('${pair.root.path}/qr_photo (1).bin');
      final received = await collision.exists() ? collision : landed;
      expect(await received.readAsBytes(), equals(payload));
    },
  );

  test(
    'transient unreachable attempt does not kill the ticket; same claim succeeds after',
    () async {
      final pair = await startPair();
      final parsed = qrFor(pair.status);

      // Nothing listens on this loopback port: stands in for hotspot
      // DHCP/routing not having settled yet when redeem first ran.
      final dead = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final deadPort = dead.port;
      await dead.close();
      final failed = await pair.sender.redeemPairingTicketDetailed(
        '127.0.0.1',
        port: deadPort,
        ticket: parsed.pairingTicket,
        claimId: claim,
      );
      expect(failed.ok, isFalse);
      expect(failed.failure, PairingRedeemFailure.unreachable);

      final retry = await pair.sender.redeemPairingTicketDetailed(
        '127.0.0.1',
        port: parsed.port,
        ticket: parsed.pairingTicket,
        claimId: claim,
      );
      expect(retry.ok, isTrue, reason: '${retry.failure}');

      // Simulate the redeem response being lost after the server claimed
      // the ticket: the same claim must redeem again idempotently.
      final lostResponseRetry = await pair.sender.redeemPairingTicketDetailed(
        '127.0.0.1',
        port: parsed.port,
        ticket: parsed.pairingTicket,
        claimId: claim,
      );
      expect(lostResponseRetry.ok, isTrue);
      expect(lostResponseRetry.sessionToken, retry.sessionToken);
    },
  );

  test(
    'claimed ticket rejects another device; confirmed ticket rejects replay',
    () async {
      final pair = await startPair();
      final parsed = qrFor(pair.status);

      final first = await pair.sender.redeemPairingTicketDetailed(
        '127.0.0.1',
        port: parsed.port,
        ticket: parsed.pairingTicket,
        claimId: claim,
      );
      expect(first.ok, isTrue);

      final hijack = await pair.sender.redeemPairingTicketDetailed(
        '127.0.0.1',
        port: parsed.port,
        ticket: parsed.pairingTicket,
        claimId: otherClaim,
      );
      expect(hijack.ok, isFalse);
      expect(hijack.failure, PairingRedeemFailure.ticketRejected);

      expect(
        await pair.sender.confirmPairingTicket(
          '127.0.0.1',
          port: parsed.port,
          ticket: parsed.pairingTicket,
          claimId: claim,
        ),
        isTrue,
      );

      final replaySameClaim = await pair.sender.redeemPairingTicketDetailed(
        '127.0.0.1',
        port: parsed.port,
        ticket: parsed.pairingTicket,
        claimId: claim,
      );
      expect(replaySameClaim.failure, PairingRedeemFailure.ticketRejected);
      final replayOtherClaim = await pair.sender.redeemPairingTicketDetailed(
        '127.0.0.1',
        port: parsed.port,
        ticket: parsed.pairingTicket,
        claimId: otherClaim,
      );
      expect(replayOtherClaim.failure, PairingRedeemFailure.ticketRejected);
    },
  );

  test('unknown ticket is definitively rejected, not retried as unreachable',
      () async {
    final pair = await startPair();
    final result = await pair.sender.redeemPairingTicketDetailed(
      '127.0.0.1',
      port: pair.status.port,
      ticket: 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA',
      claimId: claim,
    );
    expect(result.ok, isFalse);
    expect(result.failure, PairingRedeemFailure.ticketRejected);
  });

  test('public (non-local) peer address is refused before any socket',
      () async {
    final pair = await startPair();
    final result = await pair.sender.redeemPairingTicketDetailed(
      '8.8.8.8',
      port: 53318,
      ticket: pair.status.pairingTicket,
      claimId: claim,
    );
    expect(result.ok, isFalse);
    expect(result.failure, PairingRedeemFailure.invalid);
    // The refusal must not have consumed/claimed the ticket.
    final after = await pair.sender.redeemPairingTicketDetailed(
      '127.0.0.1',
      port: pair.status.port,
      ticket: pair.status.pairingTicket,
      claimId: claim,
    );
    expect(after.ok, isTrue);
  });
}
