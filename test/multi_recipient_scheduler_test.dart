import 'package:flutter_test/flutter_test.dart';
import 'package:turbodrop/engine/multi_recipient_scheduler.dart';

void main() {
  test('round-robin gives each ready recipient a fair first slot', () {
    final scheduler = MultiRecipientFairScheduler(maxConcurrentChunks: 6);
    for (var i = 0; i < 6; i++) {
      scheduler.enqueue(RecipientChunkTask(
        peerId: 'peer-A', sessionId: 'session-A',
        payloadId: 'private-A', chunkIndex: i,
      ));
      scheduler.enqueue(RecipientChunkTask(
        peerId: 'peer-B', sessionId: 'session-B',
        payloadId: 'private-B', chunkIndex: i,
      ));
      scheduler.enqueue(RecipientChunkTask(
        peerId: 'peer-C', sessionId: 'session-C',
        payloadId: 'private-C', chunkIndex: i,
      ));
    }

    final batch = scheduler.takeBatch();
    expect(batch.map((e) => e.peerId).toList(), [
      'peer-A', 'peer-B', 'peer-C', 'peer-A', 'peer-B', 'peer-C',
    ]);
    expect(batch.where((e) => e.peerId == 'peer-A').every(
      (e) => e.payloadId == 'private-A' && e.sessionId == 'session-A',
    ), isTrue);
    expect(batch.where((e) => e.peerId == 'peer-B').every(
      (e) => e.payloadId == 'private-B' && e.sessionId == 'session-B',
    ), isTrue);
    expect(batch.where((e) => e.peerId == 'peer-C').every(
      (e) => e.payloadId == 'private-C' && e.sessionId == 'session-C',
    ), isTrue);
  });

  test('rejects session reuse across recipients and session changes mid-queue', () {
    final scheduler = MultiRecipientFairScheduler();
    scheduler.enqueue(const RecipientChunkTask(
      peerId: 'peer-A', sessionId: 'session-A',
      payloadId: 'file-A', chunkIndex: 0,
    ));
    expect(() => scheduler.enqueue(const RecipientChunkTask(
      peerId: 'peer-B', sessionId: 'session-A',
      payloadId: 'file-B', chunkIndex: 0,
    )), throwsStateError);
    expect(() => scheduler.enqueue(const RecipientChunkTask(
      peerId: 'peer-A', sessionId: 'session-A2',
      payloadId: 'file-A', chunkIndex: 1,
    )), throwsStateError);
  });

  test('cancelling one peer does not cancel other recipients', () {
    final scheduler = MultiRecipientFairScheduler();
    for (final peer in ['A', 'B', 'C']) {
      scheduler.enqueue(RecipientChunkTask(
        peerId: peer, sessionId: 'session-$peer',
        payloadId: 'payload-$peer', chunkIndex: 0,
      ));
    }
    scheduler.cancelPeer('B');
    final remaining = scheduler.takeBatch();
    expect(remaining.map((e) => e.peerId).toSet(), {'A', 'C'});
    expect(scheduler.pendingCount, 0);
  });

  test('coordinator executes real chunk actions fairly with a global bound', () async {
    final coordinator = MultiRecipientChunkCoordinator(
      expectedPeerIds: {'peer-A', 'peer-B'},
      maxConcurrentChunks: 2,
    );
    final order = <String>[];
    var active = 0;
    var peak = 0;

    Future<void> enqueue(String peerId, int index) {
      return coordinator.schedule(
        RecipientChunkTask(
          peerId: peerId,
          sessionId: 'session-$peerId',
          payloadId: 'payload-$peerId',
          chunkIndex: index,
        ),
        () async {
          active++;
          if (active > peak) peak = active;
          order.add('$peerId:$index');
          await Future<void>.delayed(const Duration(milliseconds: 15));
          active--;
        },
      );
    }

    await Future.wait([
      enqueue('peer-A', 0),
      enqueue('peer-B', 0),
      enqueue('peer-A', 1),
      enqueue('peer-B', 1),
      enqueue('peer-A', 2),
      enqueue('peer-B', 2),
    ]);

    expect(peak, 2);
    expect(order.take(2).map((entry) => entry.split(':').first).toList(),
        ['peer-A', 'peer-B']);
    expect(order, hasLength(6));
    expect(coordinator.pendingCount, 0);
  });

  test('5,000 small-file chunks apply bounded admission backpressure', () async {
    const maxOutstanding = 48;
    const maxConcurrent = 12;
    final coordinator = MultiRecipientChunkCoordinator(
      expectedPeerIds: {'peer-A', 'peer-B'},
      maxConcurrentChunks: maxConcurrent,
      maxOutstandingChunks: maxOutstanding,
    );
    var active = 0;
    var peakActive = 0;
    var peakOutstanding = 0;
    var completed = 0;

    final futures = List<Future<void>>.generate(5000, (index) {
      final peer = index.isEven ? 'peer-A' : 'peer-B';
      return coordinator.schedule(
        RecipientChunkTask(
          peerId: peer,
          sessionId: 'session-$peer',
          payloadId: 'small-file-$index',
          chunkIndex: 0,
        ),
        () async {
          active++;
          if (active > peakActive) peakActive = active;
          if (coordinator.outstandingCount > peakOutstanding) {
            peakOutstanding = coordinator.outstandingCount;
          }
          await Future<void>.delayed(Duration.zero);
          active--;
          completed++;
        },
      );
    });

    await Future.wait(futures);
    expect(completed, 5000);
    expect(peakActive, lessThanOrEqualTo(maxConcurrent));
    expect(peakOutstanding, lessThanOrEqualTo(maxOutstanding));
    expect(coordinator.outstandingCount, 0);
    expect(coordinator.pendingCount, 0);
  });

  test('already-complete recipient releases admission for resumed peers', () async {
    final coordinator = MultiRecipientChunkCoordinator(
      expectedPeerIds: {'peer-A', 'peer-B'},
      maxConcurrentChunks: 1,
    );
    coordinator.markPeerComplete('peer-A');
    var executed = false;
    await coordinator.schedule(
      const RecipientChunkTask(
        peerId: 'peer-B',
        sessionId: 'session-B',
        payloadId: 'payload-B',
        chunkIndex: 0,
      ),
      () async {
        executed = true;
      },
    );
    expect(executed, isTrue);
  });

  test('failed recipient releases the admission gate for healthy peers', () async {
    final coordinator = MultiRecipientChunkCoordinator(
      expectedPeerIds: {'peer-A', 'peer-B'},
      maxConcurrentChunks: 1,
    );
    coordinator.markPeerFailed('peer-B');
    var executed = false;
    await coordinator.schedule(
      const RecipientChunkTask(
        peerId: 'peer-A',
        sessionId: 'session-A',
        payloadId: 'payload-A',
        chunkIndex: 0,
      ),
      () async {
        executed = true;
      },
    );
    expect(executed, isTrue);
  });

  test('enforces concurrency bound and rejects invalid configuration', () {
    expect(() => MultiRecipientFairScheduler(maxConcurrentChunks: 0),
        throwsArgumentError);
    expect(() => MultiRecipientFairScheduler(maxConcurrentChunks: 21),
        throwsArgumentError);
    final scheduler = MultiRecipientFairScheduler(maxConcurrentChunks: 2);
    for (var i = 0; i < 4; i++) {
      scheduler.enqueue(RecipientChunkTask(
        peerId: 'A', sessionId: 'session-A',
        payloadId: 'payload-A', chunkIndex: i,
      ));
    }
    expect(scheduler.takeBatch(), hasLength(2));
    expect(scheduler.pendingCount, 2);
  });
}
