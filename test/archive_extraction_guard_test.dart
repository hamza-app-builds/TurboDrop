import 'package:flutter_test/flutter_test.dart';
import 'package:turbodrop/engine/archive_extraction_guard.dart';

void main() {
  const guard = ArchiveExtractionGuard();
  const zipHead = [0x50, 0x4B, 0x03, 0x04, 0, 0];
  ArchiveEntryPlan entry({
    String path = 'a.txt',
    int declared = 100,
    int? compressed = 50,
    bool? checksum = true,
    int? actual,
    bool encrypted = false,
    bool symlink = false,
  }) =>
      ArchiveEntryPlan(
        path: path,
        declaredBytes: declared,
        compressedBytes: compressed,
        checksumOk: checksum,
        actualBytes: actual,
        isEncrypted: encrypted,
        isSymlink: symlink,
      );

  test('sniffs formats by magic, not extension', () {
    expect(guard.sniff(zipHead), ArchiveFormat.zip);
    expect(guard.sniff(const [0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C]),
        ArchiveFormat.sevenZip);
    expect(guard.sniff(const [0x52, 0x61, 0x72, 0x21, 0x1A, 0x07, 0x01]),
        ArchiveFormat.rar);
    expect(guard.sniff(const [0x1F, 0x8B, 8]), ArchiveFormat.gzip);
    expect(guard.sniff(const [0xFD, 0x37, 0x7A, 0x58, 0x5A, 0]),
        ArchiveFormat.xz);
    expect(guard.sniff(const [1, 2, 3]), ArchiveFormat.unknown);
  });

  test('clean archive allows extraction', () {
    final plan = guard.plan(
      headBytes: zipHead,
      entries: [entry()],
      freeSpaceBytes: 1000000,
    );
    expect(plan.decision, ExtractionDecision.allow);
    expect(plan.canExtract, isTrue);
  });

  test('unknown or unsupported format blocks, no false claim', () {
    final unknown = guard.plan(
      headBytes: const [1, 2, 3],
      entries: [entry()],
      freeSpaceBytes: 1000,
    );
    expect(unknown.decision, ExtractionDecision.block);
    final zstd = guard.plan(
      headBytes: const [0x28, 0xB5, 0x2F, 0xFD],
      entries: [entry()],
      freeSpaceBytes: 1000,
    );
    expect(zstd.decision, ExtractionDecision.block);
  });

  test('corrupt checksum quarantines and blocks', () {
    final plan = guard.plan(
      headBytes: zipHead,
      entries: [entry(checksum: false)],
      freeSpaceBytes: 1000,
    );
    expect(plan.decision, ExtractionDecision.block);
    expect(plan.quarantinePaths, contains('a.txt'));
  });

  test('actual size mismatch is corruption', () {
    final plan = guard.plan(
      headBytes: zipHead,
      entries: [entry(actual: 90)],
      freeSpaceBytes: 1000,
    );
    expect(plan.decision, ExtractionDecision.block);
  });

  test('hostile path and symlink block', () {
    final plan = guard.plan(
      headBytes: zipHead,
      entries: [entry(path: '../evil'), entry(path: 'link', symlink: true)],
      freeSpaceBytes: 1000,
    );
    expect(plan.decision, ExtractionDecision.block);
    expect(plan.quarantinePaths.length, 2);
  });

  test('zip bomb ratio blocks', () {
    final plan = guard.plan(
      headBytes: zipHead,
      entries: [entry(declared: 1000000, compressed: 100)],
      freeSpaceBytes: 10000000,
    );
    expect(plan.decision, ExtractionDecision.block);
  });

  test('encrypted archive needs password warning', () {
    final plan = guard.plan(
      headBytes: zipHead,
      entries: [entry(encrypted: true)],
      freeSpaceBytes: 1000,
    );
    expect(plan.needsPassword, isTrue);
    expect(plan.decision, ExtractionDecision.warn);
  });

  test('insufficient free space blocks', () {
    final plan = guard.plan(
      headBytes: zipHead,
      entries: [entry(declared: 5000, compressed: 4000)],
      freeSpaceBytes: 100,
    );
    expect(plan.decision, ExtractionDecision.block);
  });

  test('commit only when size and checksum verify', () {
    expect(guard.canCommitEntry(entry(actual: 100)), isTrue);
    expect(guard.canCommitEntry(entry(actual: 99)), isFalse);
    expect(guard.canCommitEntry(entry(actual: 100, checksum: null)), isFalse);
  });
}