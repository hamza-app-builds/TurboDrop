import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:turbodrop/core/models.dart';
import 'package:turbodrop/engine/live_coordinator_feed.dart';
import 'package:turbodrop/engine/pre_send_coordinator.dart';
import 'package:turbodrop/engine/receive_open_coordinator.dart';
import 'package:turbodrop/engine/turbo_engine.dart';
import 'package:turbodrop/engine/vault_transfer_mode.dart';
import 'package:turbodrop/platform/native_bridge.dart';
import 'package:turbodrop/state/app_controller.dart';

DeviceFileEntry entry(String name, int size, {String folder = 'صور'}) =>
    DeviceFileEntry(
      name: name,
      path: '/storage/emulated/0/$folder/$name',
      sizeBytes: size,
      dateModifiedSec: 1765000000,
      mimeType: name.endsWith('.jpg') ? 'image/jpeg' : '',
      folder: folder,
      isDirectory: false,
    );

PeerDevice peer() => const PeerDevice(
      id: 'peer-1',
      name: 'جهاز حمزة',
      platform: DevicePlatformKind.android,
      ip: '192.168.1.20',
      port: 53318,
      protocolLabel: 'TurboDrop',
      linkBand: '5GHz',
      estimatedMbps: 866,
      sessionToken: 'SECRET-TOKEN',
      isTrusted: true,
    );

void main() {
  group('live coordinator feed mappers', () {
    test('peer target never carries the session token', () {
      final target =
          preSendTargetFromPeer(peer(), sessionId: 'live-1', vaultMode: true);
      expect(target.peerId, 'peer-1');
      expect(target.sessionId, 'live-1');
      expect(target.sessionId, isNot(contains('SECRET')));
      expect(target.trusted, isTrue);
      expect(target.vaultMode, isTrue);
      expect(target.freeBytes, isNull);
    });

    test('device file maps to pre-send and library without invention', () {
      final file = entry('الساحل.jpg', 2048);
      final pre = preSendFileFromDevice(file);
      expect(pre.name, 'الساحل.jpg');
      expect(pre.bytes, 2048);
      expect(pre.thumbnailAvailable, isTrue);
      expect(pre.contentHash, isNull);

      final item = libraryItemFromDevice(file);
      expect(item.id, libraryIdForPath(file.path));
      expect(item.tags, ['صور']);
      expect(item.people, isEmpty);
      expect(item.sceneLabels, isEmpty);
      expect(item.ocrText, isEmpty);
    });

    test('received file maps to library and receive request', () {
      const incoming = IncomingWebFile(
        fileName: 'فرح محمد.jpg',
        sizeBytes: 3,
        savedPath: '/storage/emulated/0/Download/TurboDrop/فرح محمد.jpg',
        checksumHex: 'abc123',
        senderName: 'جهاز',
      );
      final item = libraryItemFromReceived(incoming);
      expect(item.contentHash, 'abc123');
      expect(item.tags, contains('مستلم'));
      final request =
          receiveRequestFromIncoming(incoming, bytes: const [1, 2, 3]);
      expect(request.fileName, 'فرح محمد.jpg');
      expect(request.userConfirmedWarnings, isFalse);
    });
  });

  group('LiveFeedTracker', () {
    test('outgoing aggregate is monotonic and capped at total', () {
      final tracker = LiveFeedTracker();
      tracker.beginOutgoing(
          'peer-1', [entry('a.bin', 100), entry('b.bin', 50)]);
      RealTransferProgress prog(String name, int sent, int total) =>
          RealTransferProgress(
            transferId: name,
            fileName: name,
            peerName: 'جهاز',
            transferredBytes: sent,
            totalBytes: total,
            speedMBps: 10,
            activeStreams: 4,
            isOutgoing: true,
            completed: sent >= total,
          );
      expect(tracker.outgoingAggregate('peer-1', prog('a.bin', 40, 100)), 40);
      // Backwards progress never rewinds the aggregate.
      expect(tracker.outgoingAggregate('peer-1', prog('a.bin', 10, 100)), 40);
      expect(tracker.outgoingAggregate('peer-1', prog('b.bin', 50, 50)), 90);
      expect(tracker.outgoingAggregate('peer-1', prog('a.bin', 100, 100)), 150);
      expect(tracker.outgoingAggregate('unknown', prog('a.bin', 1, 100)),
          isNull);
      tracker.endOutgoing('peer-1');
      expect(tracker.isTrackingOutgoing('peer-1'), isFalse);
    });

    test('incoming manifest reconciles completions', () {
      final tracker = LiveFeedTracker();
      tracker.beginIncoming(const IncomingTransferSession(
        sessionId: 's1',
        peerName: 'جهاز',
        files: [
          SessionManifestFile(fileName: 'a.txt', sizeBytes: 2),
          SessionManifestFile(fileName: 'b.txt', sizeBytes: 2),
        ],
      ));
      expect(tracker.incomingSessionFor('a.txt'), 's1');
      const incoming = IncomingWebFile(
        fileName: 'a.txt',
        sizeBytes: 2,
        savedPath: '/tmp/a.txt',
        checksumHex: 'x',
      );
      expect(tracker.completeIncoming('s1', incoming), isTrue);
      expect(tracker.incomingComplete('s1'), isFalse);
      expect(tracker.incomingSessionFor('a.txt'), isNull);
      expect(tracker.incomingSessionFor('b.txt'), 's1');
      const unannounced = IncomingWebFile(
        fileName: 'zzz.txt',
        sizeBytes: 1,
        savedPath: '/tmp/zzz.txt',
        checksumHex: 'y',
      );
      expect(tracker.completeIncoming('s1', unannounced), isFalse);
    });

    test('coordinated receive size limit is explicit', () {
      final tracker = LiveFeedTracker(maxCoordinatedReceiveBytes: 10);
      expect(tracker.shouldCoordinateReceive(10), isTrue);
      expect(tracker.shouldCoordinateReceive(11), isFalse);
      expect(tracker.shouldCoordinateReceive(-1), isFalse);
    });
  });

  group('controller live feed', () {
    test('completed receive is coordinated, adopted once, and indexed',
        () async {
      final dir = await Directory.systemTemp.createTemp('td-feed');
      addTearDown(() => dir.delete(recursive: true));
      final saved = File('${dir.path}/hello.pdf');
      await saved.writeAsBytes([0x25, 0x50, 0x44, 0x46, 0x2D, 0x31, 0x2E, 0x37]);
      final controller = AppController(
        autoStartServer: false,
        receiveOpenCoordinator: ReceiveOpenCoordinator(
          storage: AppReceiveStorage(() => dir.path),
          vaultMode: VaultTransferModeController(),
        ),
      );
      addTearDown(controller.dispose);
      final outcome = await controller.feedCompletedReceive(IncomingWebFile(
        fileName: 'hello.pdf',
        sizeBytes: 8,
        savedPath: saved.path,
        checksumHex: 'abc',
        senderName: 'جهاز',
      ));
      expect(outcome, isNotNull);
      expect(outcome!.status, ReceiveOpenStatus.storedNormal);
      // Adopted, not duplicated: exactly one hello file in the folder.
      final names = await dir
          .list()
          .map((e) => e.path.split('/').last)
          .toList();
      expect(names.where((n) => n.startsWith('hello')), hasLength(1));
      expect(controller.libraryItems, hasLength(1));
      expect(controller.searchLibrary('hello'), isNotEmpty);
    });

    test('pre-send coordinator accepts live peer and selection', () {
      final coordinator = PreSendCoordinator();
      final plan = coordinator.prepare(
        selection: [preSendFileFromDevice(entry('a.jpg', 1000))],
        targets: [preSendTargetFromPeer(peer(), sessionId: 'live-9')],
      );
      expect(plan.canSend, isTrue);
      final started =
          coordinator.start(confirmedFingerprint: plan.fingerprint);
      expect(started.started, isTrue);
      coordinator.recordProgress('peer-1', sentBytes: 1000);
      expect(coordinator.state.phase, PreSendPhase.completed);
    });
  });
}