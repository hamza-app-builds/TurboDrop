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
}
