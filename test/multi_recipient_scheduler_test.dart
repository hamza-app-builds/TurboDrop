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
