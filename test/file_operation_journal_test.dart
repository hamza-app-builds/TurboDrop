import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:turbodrop/engine/file_operation_journal.dart';

void main() {
  late Directory root;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('td_file_journal_');
  });
  tearDown(() async {
    if (await root.exists()) await root.delete(recursive: true);
  });

  test('rename is journaled and undo survives reopening the journal', () async {
    final source = File('${root.path}/before.txt')..writeAsStringSync('payload');
    final journal = await FileOperationJournal.open(root.path);
    final moved = await journal.renameFile(
      sourcePath: source.path,
      destinationPath: '${root.path}/folder/after.txt',
    );
    expect(await File(moved).readAsString(), 'payload');
    expect(journal.undoCount, 1);

    final reopened = await FileOperationJournal.open(root.path);
    expect(reopened.undoCount, 1);
    expect(await reopened.undoLast(), isTrue);
    expect(await source.readAsString(), 'payload');
    expect(await File(moved).exists(), isFalse);
    expect(reopened.undoCount, 0);
  });

  test('rejects path traversal and existing destination without overwriting', () async {
    final source = File('${root.path}/source.txt')..writeAsStringSync('source');
    final outside = '${root.parent.path}/outside-${DateTime.now().microsecondsSinceEpoch}.txt';
    final journal = await FileOperationJournal.open(root.path);
    expect(() => journal.renameFile(
      sourcePath: source.path, destinationPath: outside,
    ), throwsArgumentError);
    final occupied = File('${root.path}/occupied.txt')..writeAsStringSync('keep');
    await expectLater(journal.renameFile(
      sourcePath: source.path, destinationPath: occupied.path,
    ), throwsA(isA<FileSystemException>()));
    expect(await occupied.readAsString(), 'keep');
    expect(await source.readAsString(), 'source');
  });

  test('undo refuses to overwrite a newly created original path', () async {
    final source = File('${root.path}/source.txt')..writeAsStringSync('original');
    final journal = await FileOperationJournal.open(root.path);
    final moved = await journal.renameFile(
      sourcePath: source.path, destinationPath: '${root.path}/renamed.txt',
    );
    source.writeAsStringSync('new data');
    await expectLater(journal.undoLast(), throwsA(isA<FileSystemException>()));
    expect(await File(moved).readAsString(), 'original');
    expect(await source.readAsString(), 'new data');
  });

  test('empty history has nothing to undo', () async {
    final journal = await FileOperationJournal.open(root.path);
    expect(await journal.undoLast(), isFalse);
  });

  test('copy is hash-verified, journaled and undoable across reopen',
      () async {
    final source = File('${root.path}/a.bin')
      ..writeAsBytesSync(List<int>.generate(5000, (i) => i % 253));
    final journal = await FileOperationJournal.open(root.path);
    final copy = await journal.copyFile(
      sourcePath: source.path,
      destinationPath: '${root.path}/sub/b.bin',
    );
    expect(await File(copy).readAsBytes(), await source.readAsBytes());
    expect(journal.undoCount, 1);
    final history = await journal.history();
    expect(history.single['operation'], 'copy');
    expect(history.single['sha256Hex'], hasLength(64));

    final reopened = await FileOperationJournal.open(root.path);
    expect(await reopened.undoLast(), isTrue);
    expect(await File(copy).exists(), isFalse);
    expect(await source.exists(), isTrue);
  });

  test('undo copy refuses when the copy was modified after creation',
      () async {
    final source = File('${root.path}/a.txt')..writeAsStringSync('original');
    final journal = await FileOperationJournal.open(root.path);
    final copy = await journal.copyFile(
      sourcePath: source.path,
      destinationPath: '${root.path}/b.txt',
    );
    await File(copy).writeAsString('user edited this');
    await expectLater(journal.undoLast(), throwsA(isA<FileSystemException>()));
    expect(await File(copy).readAsString(), 'user edited this');
    expect(journal.undoCount, 1);
  });

  test('delete-to-trash moves, journals and undo restores byte-exact',
      () async {
    final source = File('${root.path}/keep/photo.jpg')
      ..createSync(recursive: true)
      ..writeAsBytesSync([1, 2, 3, 4, 5]);
    final journal = await FileOperationJournal.open(root.path);
    final trashed = await journal.deleteToTrash(sourcePath: source.path);
    expect(await source.exists(), isFalse);
    expect(trashed, contains('.turbodrop-trash'));
    expect(await File(trashed).readAsBytes(), [1, 2, 3, 4, 5]);

    final reopened = await FileOperationJournal.open(root.path);
    expect(await reopened.undoLast(), isTrue);
    expect(await source.readAsBytes(), [1, 2, 3, 4, 5]);
    expect(await File(trashed).exists(), isFalse);
  });

  test('mixed operations undo in LIFO order; reserved paths are refused',
      () async {
    final a = File('${root.path}/a.txt')..writeAsStringSync('a');
    final journal = await FileOperationJournal.open(root.path);
    await journal.copyFile(
      sourcePath: a.path,
      destinationPath: '${root.path}/b.txt',
    );
    await journal.deleteToTrash(sourcePath: a.path);
    expect(journal.undoCount, 2);
    expect(await journal.undoLast(), isTrue); // restore a.txt
    expect(await a.readAsString(), 'a');
    expect(await journal.undoLast(), isTrue); // remove b.txt copy
    expect(await File('${root.path}/b.txt').exists(), isFalse);

    await expectLater(
      journal.copyFile(
        sourcePath: a.path,
        destinationPath: '${root.path}/.turbodrop-trash/evil.txt',
      ),
      throwsArgumentError,
    );
    await expectLater(
      journal.deleteToTrash(
        sourcePath: '${root.path}/.turbodrop-operations.json',
      ),
      throwsArgumentError,
    );
    await expectLater(
      journal.copyFile(
        sourcePath: a.path,
        destinationPath: '${root.parent.path}/escape.txt',
      ),
      throwsArgumentError,
    );
  });

  test('duplicate detection groups by content hash, not name or size alone',
      () async {
    File('${root.path}/one.bin').writeAsBytesSync(List<int>.filled(2048, 7));
    File('${root.path}/sub/two.bin')
      ..createSync(recursive: true)
      ..writeAsBytesSync(List<int>.filled(2048, 7));
    // Same size, different content: must not group with the pair.
    File('${root.path}/three.bin').writeAsBytesSync(List<int>.filled(2048, 9));
    File('${root.path}/unique.txt').writeAsStringSync('unique');

    final journal = await FileOperationJournal.open(root.path);
    final result = await journal.duplicateGroups();
    expect(result.groups, hasLength(1));
    final group = result.groups.single;
    expect(group.sizeBytes, 2048);
    expect(group.paths, hasLength(2));
    expect(group.wastedBytes, 2048);
    expect(group.sha256Hex, hasLength(64));
    expect(result.truncated, isFalse);
    expect(result.hashedFiles, 3); // only same-size candidates hashed
  });

  test('storage map totals, slices, largest, trash and truncation',
      () async {
    File('${root.path}/a.jpg').writeAsBytesSync(List<int>.filled(1000, 1));
    File('${root.path}/docs/b.pdf')
      ..createSync(recursive: true)
      ..writeAsBytesSync(List<int>.filled(3000, 2));
    File('${root.path}/docs/c.pdf').writeAsBytesSync(List<int>.filled(500, 3));
    final journal = await FileOperationJournal.open(root.path);
    final gone = File('${root.path}/gone.bin')
      ..writeAsBytesSync(List<int>.filled(700, 4));
    await journal.deleteToTrash(sourcePath: gone.path);

    final map = await journal.storageMap();
    expect(map.totalBytes, 4500);
    expect(map.fileCount, 3);
    expect(map.trashBytes, 700);
    expect(map.byExtension['.pdf'], 3500);
    expect(map.byExtension['.jpg'], 1000);
    expect(map.byTopFolder['docs'], 3500);
    expect(map.byTopFolder['(root)'], 1000);
    expect(map.largestFiles.first.sizeBytes, 3000);
    expect(map.truncated, isFalse);

    final bounded = await journal.storageMap(maxFiles: 2);
    expect(bounded.truncated, isTrue);
    expect(bounded.fileCount, 2);
  });

  test('legacy rename-only journal still loads and undoes', () async {
    final source = File('${root.path}/before.txt')..writeAsStringSync('x');
    final journal = await FileOperationJournal.open(root.path);
    final moved = await journal.renameFile(
      sourcePath: source.path,
      destinationPath: '${root.path}/after.txt',
    );
    // Rewrite the journal in the pre-copy/trash format (no operation key).
    final journalFile = File('${root.path}/.turbodrop-operations.json');
    final legacy = (await journal.history())
        .map((r) => {
              'sourcePath': r['sourcePath'],
              'destinationPath': r['destinationPath'],
              'timestampUtc': r['timestampUtc'],
            })
        .toList();
    await journalFile.writeAsString(jsonEncode(legacy));
    final reopened = await FileOperationJournal.open(root.path);
    expect(reopened.undoCount, 1);
    expect(await reopened.undoLast(), isTrue);
    expect(await source.readAsString(), 'x');
    expect(await File(moved).exists(), isFalse);
  });
}
