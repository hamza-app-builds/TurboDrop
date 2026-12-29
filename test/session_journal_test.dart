import 'package:flutter_test/flutter_test.dart';
import 'package:turbodrop/engine/session_journal.dart';

String root(int seed) => seed.toRadixString(16).padLeft(64, '0');

TransferSessionJournal journal({int blocks = 100}) {
  return TransferSessionJournal(
    sessionId: 's1',
    peerFingerprint: 'peer-abc',
    files: [
      JournalFile(
        fileId: 'f1',
        name: 'game.obb',
        totalBytes: blocks * 1024,
        blockSize: 1024,
        merkleRootHex: root(1),
      ),
    ],
    createdAt: DateTime.utc(2026, 12, 28, 9),
  );
}

ResumePlan plan(TransferSessionJournal j) => j.resumePlan(
  peerFingerprint: 'peer-abc',
  merkleRootsHex: {'f1': root(1)},
  now: DateTime.utc(2026, 12, 28, 10),
);

void main() {
  test('cut at 37% resumes with only the missing 63 blocks', () {
    final j = journal();
    for (var i = 0; i < 37; i++) {
      j.markBlockVerified('f1', i);
    }
    j.interrupt('wifi lost');
    final p = plan(j);
    expect(p.missingByFile['f1']!.length, 63);
    expect(p.missingByFile['f1']!.first, 37);
    expect(p.bytesVerified, 37 * 1024);
    expect(p.verifiedFraction, closeTo(0.37, 0.001));
  });

  test('cut at 73% resumes with only the missing 27 blocks', () {
    final j = journal();
    for (var i = 0; i < 73; i++) {
      j.markBlockVerified('f1', i);
    }
    final p = plan(j);
    expect(p.missingByFile['f1']!.length, 27);
    expect(p.bytesRemaining, 27 * 1024);
  });

  test('duplicate verified blocks never double-count', () {
    final j = journal();
    expect(j.markBlockVerified('f1', 5), isTrue);
    expect(j.markBlockVerified('f1', 5), isFalse);
    expect(plan(j).bytesVerified, 1024);
  });

  test('one damaged block is re-requested alone', () {
    final j = journal(blocks: 4);
    for (var i = 0; i < 4; i++) {
      j.markBlockVerified('f1', i);
    }
    expect(j.tryComplete(), isTrue);
    j.invalidateBlock('f1', 2);
    expect(j.state, SessionState.interrupted);
    expect(plan(j).missingByFile['f1'], [2]);
  });

  test('resume refuses a different peer or a swapped file', () {
    final j = journal();
    j.markBlockVerified('f1', 0);
    expect(
      () => j.resumePlan(
        peerFingerprint: 'stranger',
        merkleRootsHex: {'f1': root(1)},
        now: DateTime.utc(2026, 12, 28, 10),
      ),
      throwsStateError,
    );
    expect(
      () => j.resumePlan(
        peerFingerprint: 'peer-abc',
        merkleRootsHex: {'f1': root(2)},
        now: DateTime.utc(2026, 12, 28, 10),
      ),
      throwsStateError,
    );
  });

  test('checkpoint survives a round trip with progress intact', () async {
    final j = journal();
    for (var i = 0; i < 37; i++) {
      j.markBlockVerified('f1', i);
    }
    j.interrupt('app killed');
    final restored = await TransferSessionJournal.decodeCheckpoint(
      await j.encodeCheckpoint(),
    );
    expect(restored.state, SessionState.interrupted);
    expect(restored.interruptReason, 'app killed');
    expect(restored.generation, j.generation);
    expect(plan(restored).missingByFile['f1']!.length, 63);
  });

  test('tampered or torn checkpoint is rejected whole', () async {
    final j = journal();
    j.markBlockVerified('f1', 0);
    final encoded = await j.encodeCheckpoint();
    final tampered = encoded.replaceFirst('peer-abc', 'peer-xyz');
    await expectLater(
      TransferSessionJournal.decodeCheckpoint(tampered),
      throwsFormatException,
    );
    await expectLater(
      TransferSessionJournal.decodeCheckpoint(encoded.substring(0, 40)),
      throwsA(anything),
    );
  });

  test('expired or cancelled journal cannot resume', () {
    final j = journal();
    j.markBlockVerified('f1', 0, now: DateTime.utc(2026, 12, 28));
    expect(
      () => j.resumePlan(
        peerFingerprint: 'peer-abc',
        merkleRootsHex: {'f1': root(1)},
        now: DateTime.utc(2027, 1, 20),
      ),
      throwsStateError,
    );
    j.cancel();
    expect(() => plan(j), throwsStateError);
  });

  test('completion needs every block of every file', () {
    final j = TransferSessionJournal(
      sessionId: 's2',
      peerFingerprint: 'peer-abc',
      files: [
        JournalFile(
          fileId: 'a',
          name: 'a.bin',
          totalBytes: 2048,
          blockSize: 1024,
          merkleRootHex: root(3),
        ),
        JournalFile(
          fileId: 'b',
          name: 'b.bin',
          totalBytes: 0,
          blockSize: 1024,
          merkleRootHex: root(4),
        ),
      ],
      createdAt: DateTime.utc(2026, 12, 28),
    );
    j.markBlockVerified('a', 0);
    expect(j.tryComplete(), isFalse);
    j.markBlockVerified('a', 1);
    expect(j.tryComplete(), isTrue);
    expect(j.isFileComplete('b'), isTrue);
  });

  test('out-of-range and unknown blocks are refused', () {
    final j = journal(blocks: 2);
    expect(() => j.markBlockVerified('f1', 2), throwsRangeError);
    expect(() => j.markBlockVerified('nope', 0), throwsArgumentError);
  });
}