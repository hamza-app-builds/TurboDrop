import 'package:flutter_test/flutter_test.dart';
import 'package:turbodrop/engine/swarm_scheduler.dart';

SwarmScheduler threePeers() {
  final s = SwarmScheduler(blockCount: 6);
  // Seed holds all; B holds common blocks; C lacks everything.
  s.addPeer(SwarmPeer(id: 'seed', have: {0, 1, 2, 3, 4, 5}));
  s.addPeer(SwarmPeer(id: 'b', have: {0, 1, 2}));
  s.addPeer(SwarmPeer(id: 'c'));
  return s;
}

void main() {
  test('rarest block is assigned first', () {
    final s = threePeers();
    // Blocks 3,4,5 exist only on seed (availability 1) vs 0,1,2 (2).
    final a = s.nextAssignment('c')!;
    expect(a.availability, 1);
    expect(a.block, 3);
    expect(a.fromPeerId, 'seed');
  });

  test('completed downloader becomes a source', () {
    final s = threePeers();
    // Keep block 3 as B's only missing block so the assertion measures
    // the newly completed source rather than selecting rarer block 4/5.
    s.peer('b')!.have.addAll({4, 5});
    final a = s.nextAssignment('c')!;
    expect(s.completeBlock('c', a.block, hashVerified: true), isTrue);
    expect(s.availability(a.block), 2);
    // B can now fetch block 3 from seed or c.
    final forB = s.nextAssignment('b')!;
    expect(forB.block, 3);
    expect(forB.fromPeerId, 'c');
  });

  test('unverified block is rejected and returns to pool', () {
    final s = threePeers();
    final a = s.nextAssignment('c')!;
    expect(s.completeBlock('c', a.block, hashVerified: false), isFalse);
    expect(s.peer('c')!.have, isEmpty);
    expect(s.nextAssignment('c')!.block, a.block);
  });

  test('in-flight blocks are not double assigned', () {
    final s = threePeers();
    final a = s.nextAssignment('c')!;
    final b = s.nextAssignment('c')!;
    expect(b.block, isNot(a.block));
    expect(s.inFlightCount('c'), 2);
  });

  test('maxInFlight caps outstanding assignments', () {
    final s = threePeers();
    expect(s.nextAssignment('c', maxInFlight: 1), isNotNull);
    expect(s.nextAssignment('c', maxInFlight: 1), isNull);
  });

  test('fastest measured holder is chosen, unmeasured last', () {
    final s = SwarmScheduler(blockCount: 2);
    s.addPeer(SwarmPeer(id: 'slow', have: {0, 1},
        measuredBytesPerSecond: 1000));
    s.addPeer(SwarmPeer(id: 'fast', have: {0, 1},
        measuredBytesPerSecond: 9000));
    s.addPeer(SwarmPeer(id: 'unknown', have: {0, 1}));
    s.addPeer(SwarmPeer(id: 'c'));
    expect(s.nextAssignment('c')!.fromPeerId, 'fast');
  });

  test('departing peer requeues its in-flight blocks', () {
    final s = threePeers();
    final a = s.nextAssignment('c')!;
    s.removePeer('seed');
    expect(s.inFlightCount('c'), 0);
    // Block 3 now unavailable; rarest available is 4? No: 4,5 also
    // seed-only. Next assignment must come from b's blocks.
    final next = s.nextAssignment('c')!;
    expect(next.fromPeerId, 'b');
    expect(s.unavailableBlocks(), containsAll([3, 4, 5]));
    expect(a.block, 3);
  });

  test('endgame allows duplicate of in-flight block', () {
    final s = SwarmScheduler(blockCount: 1);
    s.addPeer(SwarmPeer(id: 'seed', have: {0}));
    s.addPeer(SwarmPeer(id: 'c'));
    final a = s.nextAssignment('c', maxInFlight: 2)!;
    expect(a.endgameDuplicate, isFalse);
    final dup = s.nextAssignment('c', maxInFlight: 2)!;
    expect(dup.block, 0);
    expect(dup.endgameDuplicate, isTrue);
  });

  test('complete peer gets no assignment and progress is 1', () {
    final s = threePeers();
    expect(s.nextAssignment('seed'), isNull);
    expect(s.isComplete('seed'), isTrue);
    expect(s.progressOf('b'), 0.5);
  });

  test('full swarm converges: c completes from seed and b', () {
    final s = threePeers();
    var guard = 0;
    while (!s.isComplete('c') && guard++ < 50) {
      final a = s.nextAssignment('c');
      if (a == null) break;
      s.completeBlock('c', a.block, hashVerified: true);
    }
    expect(s.isComplete('c'), isTrue);
    expect(s.peerCount, 3);
  });

  test('invalid input is rejected', () {
    expect(() => SwarmScheduler(blockCount: 0), throwsArgumentError);
    final s = threePeers();
    expect(() => s.nextAssignment('ghost'), throwsArgumentError);
    expect(() => s.availability(99), throwsArgumentError);
    expect(
      () => s.addPeer(SwarmPeer(id: 'x', have: {99})),
      throwsArgumentError,
    );
  });
}