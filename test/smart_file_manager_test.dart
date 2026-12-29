import 'package:flutter_test/flutter_test.dart';
import 'package:turbodrop/engine/smart_file_manager.dart';

ManagedFileEntry entry(
  String path,
  int size, {
  DateTime? modified,
  String? hash,
  int? perceptual,
  String? mime,
}) =>
    ManagedFileEntry(
      path: path,
      sizeBytes: size,
      modifiedAt: modified ?? DateTime(2026, 12, 1),
      contentHash: hash,
      perceptualHash: perceptual,
      mimeType: mime,
    );

void main() {
  final now = DateTime(2026, 12, 28);

  test('classification uses mime first then extension', () {
    expect(classifyEntry(entry('a/photo.bin', 1, mime: 'image/png')),
        ManagedCategory.image);
    expect(classifyEntry(entry('a/movie.mkv', 1)), ManagedCategory.video);
    expect(classifyEntry(entry('a/game.apk', 1)), ManagedCategory.app);
    expect(classifyEntry(entry('a/notes.pdf', 1)), ManagedCategory.document);
    expect(classifyEntry(entry('a/mystery.xyz', 1)), ManagedCategory.other);
  });

  test('exact duplicates keep earliest and count wasted bytes', () {
    final groups = findDuplicates([
      entry('DCIM/a.jpg', 1000, hash: 'h1', modified: DateTime(2026, 1, 1)),
      entry('Download/a.jpg', 1000, hash: 'h1', modified: DateTime(2026, 6, 1)),
      entry('DCIM/b.jpg', 500, hash: 'h2'),
    ]);
    expect(groups, hasLength(1));
    expect(groups.single.exact, isTrue);
    expect(groups.single.keeper.path, 'DCIM/a.jpg');
    expect(groups.single.wastedBytes, 1000);
  });

  test('similar photos group perceptually, distinct ones do not', () {
    final groups = findDuplicates([
      entry('DCIM/a.jpg', 100, perceptual: 0),
      entry('DCIM/a2.jpg', 90, perceptual: 3),
      entry('DCIM/other.jpg', 80, perceptual: 0xFFFF),
    ]);
    expect(groups, hasLength(1));
    expect(groups.single.exact, isFalse);
    expect(groups.single.duplicates, hasLength(1));
  });

  test('storage map slices sum to total with shares', () {
    final map = buildStorageMap([
      entry('DCIM/a.jpg', 300),
      entry('Movies/b.mp4', 700),
    ], now: now);
    expect(map.totalBytes, 1000);
    expect(map.byCategory.first.label, 'فيديو');
    expect(map.byCategory.first.share, closeTo(0.7, 0.001));
    expect(map.byTopFolder.first.label, 'Movies');
    expect(map.largest.first.path, 'Movies/b.mp4');
  });

  test('forgotten large files are surfaced, recent large are not', () {
    final map = buildStorageMap([
      entry('Movies/old.mp4', 200 * 1024 * 1024,
          modified: DateTime(2025, 1, 1)),
      entry('Movies/new.mp4', 200 * 1024 * 1024, modified: now),
      entry('Docs/small.pdf', 10, modified: DateTime(2025, 1, 1)),
    ], now: now);
    expect(map.forgottenLarge.map((e) => e.path), ['Movies/old.mp4']);
  });

  test('empty library maps to zero without invented shares', () {
    final map = buildStorageMap(const [], now: now);
    expect(map.totalBytes, 0);
    expect(map.byCategory, isEmpty);
    expect(map.duplicateWastedBytes, 0);
  });

  test('valid batch plan carries a reverse undo journal', () {
    final plan = planOperations([
      const PlannedOperation(
        kind: PlannedOpKind.move,
        sourcePath: 'Download/a.jpg',
        destinationPath: 'DCIM/a.jpg',
        reasonArabic: 'تنظيم',
      ),
      const PlannedOperation(
        kind: PlannedOpKind.trash,
        sourcePath: 'Download/b.jpg',
        destinationPath: 'TurboDrop/سلة/b.jpg',
        reasonArabic: 'مكرر',
      ),
    ], existingPaths: {'Download/a.jpg', 'Download/b.jpg'});
    expect(plan.isExecutable, isTrue);
    expect(plan.requiresConfirmation, isTrue);
    expect(plan.undoJournal.first.sourcePath, 'TurboDrop/سلة/b.jpg');
    expect(plan.undoJournal.first.destinationPath, 'Download/b.jpg');
    expect(plan.undoJournal.last.destinationPath, 'Download/a.jpg');
  });

  test('occupied destination blocks the whole batch, nothing partial', () {
    final plan = planOperations([
      const PlannedOperation(
        kind: PlannedOpKind.move,
        sourcePath: 'Download/a.jpg',
        destinationPath: 'DCIM/a.jpg',
        reasonArabic: 'تنظيم',
      ),
    ], existingPaths: {'Download/a.jpg', 'DCIM/a.jpg'});
    expect(plan.isExecutable, isFalse);
    expect(plan.operations, isEmpty);
    expect(plan.problemsArabic.single, contains('لن تُستبدل'));
  });

  test('unsafe and duplicate paths are rejected with reasons', () {
    final plan = planOperations([
      const PlannedOperation(
        kind: PlannedOpKind.move,
        sourcePath: '../secret.txt',
        destinationPath: 'Docs/secret.txt',
        reasonArabic: 'x',
      ),
      const PlannedOperation(
        kind: PlannedOpKind.move,
        sourcePath: 'Download/a.jpg',
        destinationPath: 'DCIM/a.jpg',
        reasonArabic: 'x',
      ),
      const PlannedOperation(
        kind: PlannedOpKind.move,
        sourcePath: 'Download/a.jpg',
        destinationPath: 'DCIM/a.jpg',
        reasonArabic: 'x',
      ),
    ], existingPaths: {'../secret.txt', 'Download/a.jpg'});
    expect(plan.isExecutable, isFalse);
    expect(plan.problemsArabic.length, greaterThanOrEqualTo(3));
  });

  test('cleanup suggestions trash duplicates and archive forgotten', () {
    final entries = [
      entry('DCIM/a.jpg', 1000, hash: 'h', modified: DateTime(2026, 1, 1)),
      entry('Download/a.jpg', 1000, hash: 'h', modified: DateTime(2026, 6, 1)),
      entry('Movies/old.mp4', 200 * 1024 * 1024,
          modified: DateTime(2025, 1, 1)),
    ];
    final suggestions = suggestCleanup(entries, now: now);
    expect(suggestions, hasLength(2));
    expect(
        suggestions.any((s) =>
            s.kind == PlannedOpKind.trash &&
            s.sourcePath == 'Download/a.jpg'),
        isTrue);
    expect(
        suggestions.any((s) =>
            s.kind == PlannedOpKind.archive &&
            s.sourcePath == 'Movies/old.mp4'),
        isTrue);
    // Suggestions alone change nothing; planning needs confirmation.
    final plan = planOperations(suggestions,
        existingPaths: entries.map((e) => e.path).toSet());
    expect(plan.isExecutable, isTrue);
    expect(plan.undoJournal, hasLength(2));
  });
}