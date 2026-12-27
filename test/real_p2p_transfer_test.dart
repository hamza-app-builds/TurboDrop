import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:turbodrop/core/models.dart';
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
      final receiverNewFolder = Directory('${tempRoot.path}/receiver/My_New_Folder')
        ..createSync(recursive: true);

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
}
