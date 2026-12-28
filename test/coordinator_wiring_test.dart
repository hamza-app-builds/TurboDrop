import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:turbodrop/engine/library_media_coordinator.dart';
import 'package:turbodrop/engine/pre_send_coordinator.dart';
import 'package:turbodrop/engine/receive_open_coordinator.dart';
import 'package:turbodrop/engine/vault_transfer_mode.dart';
import 'package:turbodrop/state/app_controller.dart';

void main() {
  group('AppController coordinator wiring', () {
    test('owns all four coordinators and notifies on pre-send', () {
      final controller = AppController(autoStartServer: false);
      addTearDown(controller.dispose);
      var notifications = 0;
      controller.addListener(() => notifications++);

      final plan = controller.preparePreSend(
        selection: const [PreSendFile(name: 'a.txt', bytes: 100)],
        targets: const [
          PreSendTarget(peerId: 'p1', sessionId: 's1', name: 'جهاز'),
        ],
      );
      expect(plan.canSend, isTrue);
      expect(controller.preSendState.plan, same(plan));
      expect(notifications, greaterThan(0));

      final started = controller.confirmPreSend(plan.fingerprint);
      expect(started.started, isTrue);
      expect(controller.preSendState.phase, PreSendPhase.dispatching);

      controller.pausePreSendPeer('p1');
      expect(controller.preSendCoordinator.statusOf('p1').state.name,
          isNot('active'));
      controller.cancelPreSendPeer('p1');
    });

    test('library ingest then smart search through controller', () {
      final controller = AppController(autoStartServer: false);
      addTearDown(controller.dispose);
      controller.ingestLibraryItem(LibraryItem(
        id: '1',
        path: '/photos/beach.jpg',
        sizeBytes: 1000,
        modifiedAt: DateTime(2026, 12, 1),
        title: 'صور الساحل',
        tags: const ['ساحل'],
      ));
      expect(controller.libraryItems, hasLength(1));
      final hits = controller.searchLibrary('صور الساحل');
      expect(hits, isNotEmpty);
      expect(controller.libraryCleanupPlan().storageMap.totalBytes, 1000);
      expect(controller.libraryCapabilityReportAr, isNotEmpty);
    });

    test('receive through coordinator stores via real storage port',
        () async {
      final dir = await Directory.systemTemp.createTemp('td-wiring');
      addTearDown(() => dir.delete(recursive: true));
      final storage = AppReceiveStorage(() => dir.path);
      final controller = AppController(
        autoStartServer: false,
        receiveOpenCoordinator: ReceiveOpenCoordinator(
          storage: storage,
          vaultMode: VaultTransferModeController(),
        ),
      );
      addTearDown(controller.dispose);
      final outcome = await controller.receiveCoordinated(
        const ReceiveOpenRequest(
          fileName: '../hello.txt',
          bytes: [104, 105],
          userConfirmedWarnings: true,
        ),
      );
      expect(outcome.storedNames, isNotEmpty);
      expect(controller.lastReceiveOutcome, same(outcome));
      // Path traversal in the name never escapes the destination.
      final stored = File('${dir.path}/hello.txt');
      expect(await stored.exists(), isTrue);
      expect(await stored.readAsBytes(), [104, 105]);
    });

    test('vault blob storage writes .nomedia guard', () async {
      final dir = await Directory.systemTemp.createTemp('td-vault');
      addTearDown(() => dir.delete(recursive: true));
      final storage = AppReceiveStorage(() => dir.path);
      await storage.storeVaultBlob('blob1', Uint8List.fromList([1, 2, 3]));
      expect(
          await File('${dir.path}/.vault-blobs/.nomedia').exists(), isTrue);
      expect(
          await File('${dir.path}/.vault-blobs/blob1.blob').exists(),
          isTrue);
    });
  });
}