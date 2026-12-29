import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:turbodrop/engine/archive_integrity.dart';

class FakeSink implements ArchiveTempSink {
  final List<String> calls = [];
  List<int>? tempBytes;
  List<int> destination = utf8.encode('original-archive');
  bool failOnSync = false;

  @override
  Future<void> writeTemp(List<int> bytes) async {
    calls.add('writeTemp');
    tempBytes = List<int>.from(bytes);
  }

  @override
  Future<void> syncTemp() async {
    calls.add('syncTemp');
    if (failOnSync) throw StateError('disk full');
  }

  @override
  Future<void> renameTempOverDestination() async {
    calls.add('rename');
    destination = tempBytes!;
    tempBytes = null;
  }

  @override
  Future<void> discardTemp() async {
    calls.add('discardTemp');
    tempBytes = null;
  }
}

void main() {
  const integrity = ArchiveIntegrity();
  // 10 bytes, 4-byte blocks -> blocks of 4, 4, 2.
  final archiveBytes = utf8.encode('0123456789');

  Future<ArchiveManifest> manifest() => integrity.buildManifest(
    fileName: 'backup.zip',
    bytes: archiveBytes,
    blockSize: 4,
  );

  Map<int, List<int>> allBlocks() => {
    0: archiveBytes.sublist(0, 4),
    1: archiveBytes.sublist(4, 8),
    2: archiveBytes.sublist(8),
  };

  test('manifest splits blocks and is self-consistent', () async {
    final m = await manifest();
    expect(m.blockCount, 3);
    expect(m.blockLength(2), 2);
    expect(await manifestIsSelfConsistent(m), isTrue);
    final roundTrip = decodeArchiveManifest(encodeArchiveManifest(m));
    expect(roundTrip.merkleRootHex, m.merkleRootHex);
    expect(roundTrip.blockHashesHex, m.blockHashesHex);
  });

  test('tampered manifest root is not self-consistent', () async {
    final m = await manifest();
    final forged = ArchiveManifest(
      fileName: m.fileName,
      totalBytes: m.totalBytes,
      blockSize: m.blockSize,
      blockHashesHex: m.blockHashesHex,
      merkleRootHex: '0' * 64,
    );
    expect(await manifestIsSelfConsistent(forged), isFalse);
    final v = await integrity.verifyReceived(
      manifest: forged,
      received: allBlocks(),
    );
    expect(v.isComplete, isFalse);
  });

  test('damaged and missing blocks are named exactly', () async {
    final m = await manifest();
    final received = allBlocks()
      ..[1] = utf8.encode('XXXX')
      ..remove(2);
    final v = await integrity.verifyReceived(
      manifest: m,
      received: received,
    );
    expect(v.validBlocks, [0]);
    expect(v.damagedBlocks, [1]);
    expect(v.missingBlocks, [2]);
    expect(v.repairRequest, [1, 2]);
    expect(v.isComplete, isFalse);
  });

  test('a valid block replayed at the wrong offset is damaged', () async {
    final m = await manifest();
    final received = allBlocks()..[1] = archiveBytes.sublist(0, 4);
    final v = await integrity.verifyReceived(
      manifest: m,
      received: received,
    );
    expect(v.damagedBlocks, [1]);
  });

  test('repair accepts only wanted, hash-valid blocks', () async {
    final m = await manifest();
    final received = allBlocks()
      ..[1] = utf8.encode('XXXX')
      ..remove(2);
    final result = await integrity.applyRepair(
      manifest: m,
      received: received,
      repairBlocks: {
        0: utf8.encode('EVIL'), // not wanted: ignored
        1: archiveBytes.sublist(4, 8),
        2: utf8.encode('ZZ'), // wanted but wrong: rejected
      },
    );
    expect(result.blocks[0], archiveBytes.sublist(0, 4));
    expect(result.verification.damagedBlocks, isEmpty);
    expect(result.verification.missingBlocks, [2]);

    final finished = await integrity.applyRepair(
      manifest: m,
      received: result.blocks,
      repairBlocks: {2: archiveBytes.sublist(8)},
    );
    expect(finished.verification.isComplete, isTrue);
    expect(
      integrity.reassemble(
        manifest: m,
        received: finished.blocks,
        verification: finished.verification,
      ),
      archiveBytes,
    );
  });

  test('merkle proof verifies one block and rejects a changed one',
      () async {
    final m = await manifest();
    final proof = await integrity.proofFor(m, 1);
    expect(
      await integrity.verifyBlockProof(
        manifest: m,
        index: 1,
        block: archiveBytes.sublist(4, 8),
        proof: proof,
      ),
      isTrue,
    );
    expect(
      await integrity.verifyBlockProof(
        manifest: m,
        index: 1,
        block: utf8.encode('456X'),
        proof: proof,
      ),
      isFalse,
    );
  });

  test('empty archive verifies and reassembles to nothing', () async {
    final m = await integrity.buildManifest(
      fileName: 'empty.zip',
      bytes: const [],
      blockSize: 4,
    );
    final v = await integrity.verifyReceived(manifest: m, received: {});
    expect(v.isComplete, isTrue);
    expect(
      integrity.reassemble(manifest: m, received: {}, verification: v),
      isEmpty,
    );
  });

  test('atomic commit renames only after verify and structure check',
      () async {
    final m = await manifest();
    final sink = FakeSink();
    const committer = ArchiveAtomicCommitter();
    final result = await committer.commit(
      manifest: m,
      received: allBlocks(),
      sink: sink,
      structureCheck: (_) async => true,
    );
    expect(result.committed, isTrue);
    expect(sink.calls, ['writeTemp', 'syncTemp', 'rename']);
    expect(sink.destination, archiveBytes);
  });

  test('damaged archive never touches the original', () async {
    final m = await manifest();
    final sink = FakeSink();
    const committer = ArchiveAtomicCommitter();
    final received = allBlocks()..[0] = utf8.encode('XXXX');
    final result = await committer.commit(
      manifest: m,
      received: received,
      sink: sink,
      structureCheck: (_) async => true,
    );
    expect(result.committed, isFalse);
    expect(sink.calls, isEmpty);
    expect(utf8.decode(sink.destination), 'original-archive');
  });

  test('broken archive structure blocks commit despite good hashes',
      () async {
    final m = await manifest();
    final sink = FakeSink();
    const committer = ArchiveAtomicCommitter();
    final result = await committer.commit(
      manifest: m,
      received: allBlocks(),
      sink: sink,
      structureCheck: (_) async => false,
    );
    expect(result.committed, isFalse);
    expect(sink.calls, isEmpty);
    expect(utf8.decode(sink.destination), 'original-archive');
  });

  test('write failure discards temp and keeps the original', () async {
    final m = await manifest();
    final sink = FakeSink()..failOnSync = true;
    const committer = ArchiveAtomicCommitter();
    final result = await committer.commit(
      manifest: m,
      received: allBlocks(),
      sink: sink,
      structureCheck: (_) async => true,
    );
    expect(result.committed, isFalse);
    expect(sink.calls, ['writeTemp', 'syncTemp', 'discardTemp']);
    expect(utf8.decode(sink.destination), 'original-archive');
  });

  test('manifest decoder rejects path names and bad counts', () async {
    final m = await manifest();
    final json = m.toJson()..['fileName'] = '../evil.zip';
    expect(
      () => ArchiveManifest.fromJson(json),
      throwsFormatException,
    );
    final badCount = m.toJson()..['totalBytes'] = 999;
    expect(
      () => ArchiveManifest.fromJson(badCount),
      throwsFormatException,
    );
  });
}