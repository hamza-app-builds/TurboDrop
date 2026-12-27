import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:turbodrop/core/models.dart';
import 'package:turbodrop/core/qr_payload.dart';
import 'package:turbodrop/engine/turbo_engine.dart';

void main() {
  test(
    'Two real TurboEngine devices discover via IP probe and transfer a real 320KB file byte-for-byte with live progress on both sides',
    () async {
      final tempRoot = await Directory.systemTemp.createTemp('td_real_p2p');
      addTearDown(() async {
        if (await tempRoot.exists()) await tempRoot.delete(recursive: true);
      });

      final senderDir = Directory('${tempRoot.path}/sender')..createSync();
      // Simulate creating a brand-new destination folder on Receiver!
      final receiverNewFolder = Directory(
        '${tempRoot.path}/receiver/My_New_Folder',
      )..createSync(recursive: true);

      // Real 320 KB binary payload on Sender
      final payload = Uint8List.fromList(
        List<int>.generate(320 * 1024, (i) => (i * 41 + 13) & 0xFF),
      );
      final srcFile = File('${senderDir.path}/real_family_photo.jpg');
      await srcFile.writeAsBytes(payload, flush: true);

      // Start Receiver & Sender real TurboEngine instances on dynamic ports
      final receiver = TurboEngine();
      final sender = TurboEngine();
      addTearDown(receiver.dispose);
      addTearDown(sender.dispose);

      final recvStatus = await receiver.startLocalServer(
        deviceName: 'Receiver Phone B',
        destinationFolder: receiverNewFolder.path,
        speedProfile: SpeedProfile.hyperTurbo,
        preferredPort: 0,
      );
      await receiver.setReceiveMode(true);

      await sender.startLocalServer(
        deviceName: 'Sender Phone A',
        destinationFolder: senderDir.path,
        speedProfile: SpeedProfile.hyperTurbo,
        preferredPort: 0,
      );

      // Listen for real incoming progress & file commit on Receiver!
      final recvProgressEvents = <RealTransferProgress>[];
      final recvFiles = <IncomingWebFile>[];
      receiver.onIncomingProgress.listen(recvProgressEvents.add);
      receiver.onIncomingWebFile.listen(recvFiles.add);

      // Sender probes Receiver's real IP:Port (just like Send Radar / IP pairing!)
      final discoveredPeer = await sender.probePeerByIp(
        '127.0.0.1',
        port: recvStatus.port,
      );
      expect(discoveredPeer, isNotNull);
      expect(discoveredPeer!.name, 'Receiver Phone B');
      expect(discoveredPeer.protocolLabel, contains('مستعد للاستقبال'));

      // Sender transfers REAL file bytes to Receiver!
      final sendProgressEvents = <RealTransferProgress>[];
      final result = await sender.sendRealFileToPeer(
        peer: discoveredPeer,
        filePath: srcFile.path,
        fileName: 'real_family_photo.jpg',
        senderName: 'Sender Phone A',
        speedProfile: SpeedProfile.hyperTurbo,
        onProgress: sendProgressEvents.add,
      );

      expect(result.success, isTrue, reason: result.errorMessage);
      expect(result.bytesSent, payload.length);
      expect(sendProgressEvents.any((e) => e.completed), isTrue);

      // Give broadcast streams a tiny tick to deliver final event
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(recvProgressEvents.any((e) => e.completed), isTrue);
      expect(recvFiles.length, 1);

      // Verify REAL received file landed inside Receiver's newly created folder
      // and matches every single byte 100%!
      final landedFile = File('${receiverNewFolder.path}/real_family_photo.jpg');
      expect(await landedFile.exists(), isTrue);
      expect(await landedFile.readAsBytes(), equals(payload));
    },
  );

  test(
    'TurboQrPayload encodes and decodes Hotspot SSID, password, role, speed mode, and fallbacks',
    () {
      const original = TurboQrPayload(
        ip: '192.168.43.1',
        port: 53318,
        deviceName: 'Galaxy S25 Ultra',
        role: 'send',
        speedProfile: SpeedProfile.hyperTurbo,
        hotspotSsid: 'AndroidShare_9421',
        hotspotPassword: 'td-secret-pass',
        vaultToVault: true,
      );
      final encoded = original.encode();
      expect(encoded, startsWith('turbodrop://pair?'));

      final parsed = TurboQrPayload.tryParse(encoded);
      expect(parsed, isNotNull);
      expect(parsed!.ip, '192.168.43.1');
      expect(parsed.port, 53318);
      expect(parsed.deviceName, 'Galaxy S25 Ultra');
      expect(parsed.isSenderQr, isTrue);
      expect(parsed.speedProfile, SpeedProfile.hyperTurbo);
      expect(parsed.hasHotspotCredentials, isTrue);
      expect(parsed.hotspotSsid, 'AndroidShare_9421');
      expect(parsed.hotspotPassword, 'td-secret-pass');
      expect(parsed.vaultToVault, isTrue);

      final httpFallback = TurboQrPayload.tryParse('http://192.168.1.55:53318');
      expect(httpFallback, isNotNull);
      expect(httpFallback!.ip, '192.168.1.55');
      expect(httpFallback.port, 53318);

      final rawIpFallback = TurboQrPayload.tryParse('192.168.49.1:53318');
      expect(rawIpFallback, isNotNull);
      expect(rawIpFallback!.ip, '192.168.49.1');
    },
  );

  test(
    'Bi-directional QR Pull: Receiver scans Sender QR and pulls queued real file byte-for-byte with CRC32 verification',
    () async {
      final tempRoot = await Directory.systemTemp.createTemp('td_qr_pull');
      addTearDown(() async {
        if (await tempRoot.exists()) await tempRoot.delete(recursive: true);
      });

      final senderDir = Directory('${tempRoot.path}/sender')..createSync();
      final receiverDir = Directory('${tempRoot.path}/receiver')..createSync();

      // Write a real 600 KB file on Sender and stage it in Sender's send queue.
      final payload = Uint8List.fromList(
        List<int>.generate(600 * 1024, (i) => (i * 73 + 9) & 0xFF),
      );
      final srcFile = File('${senderDir.path}/vacation_clip.mp4');
      await srcFile.writeAsBytes(payload, flush: true);

      final sender = TurboEngine();
      final receiver = TurboEngine();
      addTearDown(sender.dispose);
      addTearDown(receiver.dispose);

      final senderStatus = await sender.startLocalServer(
        deviceName: 'Sender Phone A',
        destinationFolder: senderDir.path,
        speedProfile: SpeedProfile.turboStandard,
        preferredPort: 0,
      );
      await sender.setSharedSendQueue([srcFile.path]);

      await receiver.startLocalServer(
        deviceName: 'Receiver Phone B',
        destinationFolder: receiverDir.path,
        speedProfile: SpeedProfile.turboStandard,
        preferredPort: 0,
      );

      // Sender displays QR -> Receiver scans and parses it!
      final qrStr = TurboQrPayload(
        ip: '127.0.0.1',
        port: senderStatus.port,
        deviceName: 'Sender Phone A',
        role: 'send',
        speedProfile: SpeedProfile.turboStandard,
      ).encode();
      final parsed = TurboQrPayload.tryParse(qrStr)!;
      expect(parsed.isSenderQr, isTrue);

      final peer = await receiver.probePeerByIp(parsed.ip, port: parsed.port);
      expect(peer, isNotNull);

      final pullProgress = <RealTransferProgress>[];
      final incomingFiles = <IncomingWebFile>[];
      receiver.onIncomingWebFile.listen(incomingFiles.add);

      final pulledCount = await receiver.pullQueuedFilesFromPeer(
        peer: peer!,
        destinationFolder: receiverDir.path,
        speedProfile: parsed.speedProfile,
        onProgress: pullProgress.add,
      );

      expect(pulledCount, 1);
      expect(pullProgress.any((p) => p.completed), isTrue);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(incomingFiles.length, 1);

      final savedFile = File('${receiverDir.path}/vacation_clip.mp4');
      expect(await savedFile.exists(), isTrue);
      expect(await savedFile.readAsBytes(), equals(payload));
    },
  );
}
