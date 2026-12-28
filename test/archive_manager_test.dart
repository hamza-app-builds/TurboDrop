import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:koni_archive/io.dart';
import 'package:turbodrop/engine/archive_manager.dart';
import 'package:turbodrop/engine/archive_manager_io.dart' show ArchiveExtractionBounds;

void main() {
  test('archive extraction guard enforces the actual per-entry byte ceiling', () {
    expect(
      () => ArchiveExtractionBounds.validateActualEntryBytes(
        ArchiveExtractionBounds.maxEntryBytes,
      ),
      returnsNormally,
    );
    expect(
      () => ArchiveExtractionBounds.validateActualEntryBytes(
        ArchiveExtractionBounds.maxEntryBytes + 1,
        path: 'expanded.bin',
      ),
      throwsFormatException,
    );
    expect(
      () => ArchiveExtractionBounds.validateActualEntryBytes(-1),
      throwsFormatException,
    );
  });
  test('creates a ZIP and safely extracts its original file bytes', () async {
    final root = await Directory.systemTemp.createTemp('turbodrop_archive_');
    addTearDown(() => root.delete(recursive: true));

    final source = File(p.join(root.path, 'hello.txt'));
    await source.writeAsString('TurboDrop archive round trip');

    final zipPath = await ArchiveManagerService.createZip(
      sourcePaths: [source.path],
      destinationDirectory: root.path,
      archiveName: 'round_trip',
    );

    expect(await File(zipPath).exists(), isTrue);
    final entries = await ArchiveManagerService.listArchive(zipPath);
    expect(entries, hasLength(1));
    expect(entries.single.path, 'hello.txt');

    final output = Directory(p.join(root.path, 'extracted'));
    final count = await ArchiveManagerService.extractArchive(
      archivePath: zipPath,
      destinationDirectory: output.path,
    );

    expect(count, 1);
    expect(
      await File(p.join(output.path, 'hello.txt')).readAsString(),
      'TurboDrop archive round trip',
    );
  });

  test('does not overwrite an existing extracted file', () async {
    final root = await Directory.systemTemp.createTemp('turbodrop_archive_');
    addTearDown(() => root.delete(recursive: true));

    final source = File(p.join(root.path, 'same.txt'));
    await source.writeAsString('new bytes');
    final zipPath = await ArchiveManagerService.createZip(
      sourcePaths: [source.path],
      destinationDirectory: root.path,
      archiveName: 'collision',
    );

    final output = Directory(p.join(root.path, 'out'));
    await output.create();
    await File(p.join(output.path, 'same.txt')).writeAsString('keep me');

    await ArchiveManagerService.extractArchive(
      archivePath: zipPath,
      destinationDirectory: output.path,
    );

    expect(await File(p.join(output.path, 'same.txt')).readAsString(), 'keep me');
    expect(
      await File(p.join(output.path, 'same (2).txt')).readAsString(),
      'new bytes',
    );
  });
  test('rejects archive entries that attempt path traversal', () async {
    final root = await Directory.systemTemp.createTemp('turbodrop_archive_');
    addTearDown(() => root.delete(recursive: true));
    final maliciousPath = p.join(root.path, 'hostile.zip');
    final writer = await createArchiveFile(
      maliciousPath,
      format: const ZipWriteFormat(),
      options: const ArchiveWriteOptions(allowUnsafePaths: true),
    );
    await writer.addBytes(
      ArchiveEntrySpec(path: '../escape.txt'),
      Uint8List.fromList('do not write outside'.codeUnits),
    );
    await writer.close();

    final output = Directory(p.join(root.path, 'out'));
    await expectLater(
      ArchiveManagerService.extractArchive(
        archivePath: maliciousPath,
        destinationDirectory: output.path,
      ),
      throwsA(isA<FormatException>()),
    );
    expect(await File(p.join(root.path, 'escape.txt')).exists(), isFalse);
  });

  test('rejects absolute, drive-qualified, and backslash traversal archive paths', () async {
    final root = await Directory.systemTemp.createTemp('turbodrop_hostile_paths_');
    addTearDown(() => root.delete(recursive: true));

    final hostilePaths = <String>[
      '/absolute/escape.txt',
      r'C:\\Windows\\escape.txt',
      r'..\\..\\escape.txt',
    ];

    for (var index = 0; index < hostilePaths.length; index++) {
      final archivePath = p.join(root.path, 'hostile_$index.zip');
      final writer = await createArchiveFile(
        archivePath,
        format: const ZipWriteFormat(),
        options: const ArchiveWriteOptions(allowUnsafePaths: true),
      );
      await writer.addBytes(
        ArchiveEntrySpec(path: hostilePaths[index]),
        Uint8List.fromList('blocked'.codeUnits),
      );
      await writer.close();

      // Some archive readers canonicalize absolute/drive-qualified names
      // before exposing entries. The security contract is that extraction
      // never writes outside the selected destination, not that every
      // canonicalizable hostile spelling must throw.
      final output = Directory(p.join(root.path, 'out_$index'));
      try {
        await ArchiveManagerService.extractArchive(
          archivePath: archivePath,
          destinationDirectory: output.path,
        );
      } on FormatException {
        // Rejecting a hostile entry is also a valid safe outcome.
      }
      expect(await output.exists(), isTrue);
      final resolvedOutput = await output.resolveSymbolicLinks();
      final extractedFiles = await output
          .list(recursive: true, followLinks: false)
          .where((entity) => entity is File)
          .toList();
      for (final entity in extractedFiles) {
        final resolvedFile = await entity.resolveSymbolicLinks();
        expect(p.isWithin(resolvedOutput, resolvedFile), isTrue);
      }
    }

    expect(await File(p.join(root.path, 'absolute', 'escape.txt')).exists(), isFalse);
    expect(await File(p.join(root.path, 'escape.txt')).exists(), isFalse);
  });

  test('rejects extraction through an existing symlink directory', () async {
    final root = await Directory.systemTemp.createTemp('turbodrop_archive_');
    addTearDown(() => root.delete(recursive: true));

    final archivePath = p.join(root.path, 'symlink.zip');
    final writer = await createArchiveFile(
      archivePath,
      format: const ZipWriteFormat(),
      options: const ArchiveWriteOptions(),
    );
    await writer.addBytes(
      ArchiveEntrySpec(path: 'linked/escape.txt'),
      Uint8List.fromList('must stay outside'.codeUnits),
    );
    await writer.close();

    final output = Directory(p.join(root.path, 'out'));
    final outside = Directory(p.join(root.path, 'outside'));
    await output.create();
    await outside.create();
    await Link(p.join(output.path, 'linked')).create(outside.path);

    await expectLater(
      ArchiveManagerService.extractArchive(
        archivePath: archivePath,
        destinationDirectory: output.path,
      ),
      throwsA(isA<FormatException>()),
    );
    expect(await File(p.join(outside.path, 'escape.txt')).exists(), isFalse);
  }, skip: Platform.isWindows ? 'Symlink creation needs Windows privileges' : false);

  test('removes an incomplete ZIP when no source file can be archived', () async {
    final root = await Directory.systemTemp.createTemp('turbodrop_archive_');
    addTearDown(() => root.delete(recursive: true));

    await expectLater(
      ArchiveManagerService.createZip(
        sourcePaths: [p.join(root.path, 'missing.txt')],
        destinationDirectory: root.path,
        archiveName: 'incomplete',
      ),
      throwsA(isA<FormatException>()),
    );
    expect(
      Directory(root.path)
          .listSync()
          .whereType<File>()
          .where((file) => file.path.endsWith('.zip')),
      isEmpty,
    );
  });

}
