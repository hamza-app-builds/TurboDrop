import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:koni_archive/io.dart';
import 'package:turbodrop/engine/archive_manager.dart';

void main() {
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
      const ArchiveEntrySpec(path: '../escape.txt'),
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

}
