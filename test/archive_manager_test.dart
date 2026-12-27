import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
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
}
