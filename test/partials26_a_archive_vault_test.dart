import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:turbodrop/engine/archive_manager.dart';
import 'package:turbodrop/engine/resilient_download_manager.dart';
import 'package:turbodrop/engine/vault_engine.dart';

class _ZipFixtureEntry {
  const _ZipFixtureEntry(
    this.name,
    this.data, {
    this.crcOverride,
    this.declaredSizeOverride,
  });

  final String name;
  final List<int> data;
  final int? crcOverride;
  final int? declaredSizeOverride;
}

/// Builds a stored (uncompressed) ZIP by hand so duplicate names, bad
/// CRCs and lying size metadata can be fixture-tested exactly.
Uint8List _buildStoredZip(List<_ZipFixtureEntry> entries) {
  final out = BytesBuilder(copy: false);
  final central = BytesBuilder(copy: false);

  void u16(BytesBuilder b, int v) =>
      b.add([(v & 0xFF), ((v >> 8) & 0xFF)]);
  void u32(BytesBuilder b, int v) => b.add([
        v & 0xFF,
        (v >> 8) & 0xFF,
        (v >> 16) & 0xFF,
        (v >> 24) & 0xFF,
      ]);

  for (final entry in entries) {
    final nameBytes = utf8.encode(entry.name);
    final crc = entry.crcOverride ?? Crc32.compute(entry.data);
    final declared = entry.declaredSizeOverride ?? entry.data.length;
    final offset = out.length;

    u32(out, 0x04034b50);
    u16(out, 20);
    u16(out, 0x0800);
    u16(out, 0);
    u16(out, 0);
    u16(out, 0x21);
    u32(out, crc);
    u32(out, entry.data.length);
    u32(out, declared);
    u16(out, nameBytes.length);
    u16(out, 0);
    out.add(nameBytes);
    out.add(entry.data);

    u32(central, 0x02014b50);
    u16(central, 20);
    u16(central, 20);
    u16(central, 0x0800);
    u16(central, 0);
    u16(central, 0);
    u16(central, 0x21);
    u32(central, crc);
    u32(central, entry.data.length);
    u32(central, declared);
    u16(central, nameBytes.length);
    u16(central, 0);
    u16(central, 0);
    u16(central, 0);
    u16(central, 0);
    u32(central, 0);
    u32(central, offset);
    central.add(nameBytes);
  }

  final centralOffset = out.length;
  final centralBytes = central.takeBytes();
  out.add(centralBytes);
  u32(out, 0x06054b50);
  u16(out, 0);
  u16(out, 0);
  u16(out, entries.length);
  u16(out, entries.length);
  u32(out, centralBytes.length);
  u32(out, centralOffset);
  u16(out, 0);
  return out.takeBytes();
}

Future<List<File>> _filesUnder(Directory dir) async {
  if (!await dir.exists()) return [];
  return dir
      .list(recursive: true, followLinks: false)
      .where((entity) => entity is File)
      .cast<File>()
      .toList();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('TD-020/021 archive fixtures', () {
    late Directory root;
    setUp(() async {
      root = await Directory.systemTemp.createTemp('td_archive_a_');
    });
    tearDown(() async {
      if (await root.exists()) await root.delete(recursive: true);
    });

    test('RAR creation is refused explicitly and touches no file', () async {
      final source = File(p.join(root.path, 'a.txt'))
        ..writeAsStringSync('data');
      final destination = Directory(p.join(root.path, 'out'));
      await expectLater(
        ArchiveManagerService.createArchive(
          format: ArchiveCreationFormat.rar,
          sourcePaths: [source.path],
          destinationDirectory: destination.path,
          archiveName: 'refused',
        ),
        throwsA(isA<UnsupportedError>()),
      );
      expect(await destination.exists(), isFalse);

      // A .rar archive *name* still produces a ZIP, never RAR bytes.
      final zipPath = await ArchiveManagerService.createArchive(
        format: ArchiveCreationFormat.zip,
        sourcePaths: [source.path],
        destinationDirectory: root.path,
        archiveName: 'named.rar',
      );
      expect(zipPath, endsWith('.zip'));
      final head = await File(zipPath).openRead(0, 4).first;
      expect(head, [0x50, 0x4B, 0x03, 0x04]);
    });

    test('ZIP fixture: duplicate basenames, empty and unicode files',
        () async {
      final firstDir = Directory(p.join(root.path, 'one'))..createSync();
      final secondDir = Directory(p.join(root.path, 'two'))..createSync();
      final first = File(p.join(firstDir.path, 'photo.txt'))
        ..writeAsStringSync('first');
      final second = File(p.join(secondDir.path, 'photo.txt'))
        ..writeAsStringSync('second');
      final empty = File(p.join(root.path, 'empty.bin'))..writeAsBytesSync([]);
      final unicode = File(p.join(root.path, 'ملف.txt'))
        ..writeAsStringSync('unicode');

      final zipPath = await ArchiveManagerService.createZip(
        sourcePaths: [first.path, second.path, empty.path, unicode.path],
        destinationDirectory: root.path,
        archiveName: 'fixture',
      );
      final entries = await ArchiveManagerService.listArchive(zipPath);
      expect(entries.map((e) => e.path).toSet(), {
        'photo.txt',
        'photo (2).txt',
        'empty.bin',
        'ملف.txt',
      });

      final output = Directory(p.join(root.path, 'extracted'));
      expect(
        await ArchiveManagerService.extractArchive(
          archivePath: zipPath,
          destinationDirectory: output.path,
        ),
        4,
      );
      expect(
        await File(p.join(output.path, 'photo.txt')).readAsString(),
        'first',
      );
      expect(
        await File(p.join(output.path, 'photo (2).txt')).readAsString(),
        'second',
      );
      expect(await File(p.join(output.path, 'empty.bin')).length(), 0);
      expect(
        await File(p.join(output.path, 'ملف.txt')).readAsString(),
        'unicode',
      );
    });

    test('duplicate entry names extract side by side, never overwrite',
        () async {
      final archivePath = p.join(root.path, 'duplicates.zip');
      await File(archivePath).writeAsBytes(_buildStoredZip([
        _ZipFixtureEntry('same.txt', utf8.encode('alpha')),
        _ZipFixtureEntry('same.txt', utf8.encode('beta!')),
      ]));
      final output = Directory(p.join(root.path, 'out'));
      expect(
        await ArchiveManagerService.extractArchive(
          archivePath: archivePath,
          destinationDirectory: output.path,
        ),
        2,
      );
      final contents = <String>{
        await File(p.join(output.path, 'same.txt')).readAsString(),
        await File(p.join(output.path, 'same (2).txt')).readAsString(),
      };
      expect(contents, {'alpha', 'beta!'});
    });

    test('hostile late entry is preflight-rejected with no partial output',
        () async {
      final archivePath = p.join(root.path, 'hostile.zip');
      await File(archivePath).writeAsBytes(_buildStoredZip([
        _ZipFixtureEntry('good.txt', utf8.encode('good')),
        _ZipFixtureEntry('../escape.txt', utf8.encode('evil')),
      ]));
      final output = Directory(p.join(root.path, 'out'));
      await expectLater(
        ArchiveManagerService.extractArchive(
          archivePath: archivePath,
          destinationDirectory: output.path,
        ),
        throwsA(anything),
      );
      expect(await _filesUnder(output), isEmpty);
      expect(await File(p.join(root.path, 'escape.txt')).exists(), isFalse);
    });

    test('corrupt late entry removes the extracted prefix', () async {
      final archivePath = p.join(root.path, 'corrupt.zip');
      await File(archivePath).writeAsBytes(_buildStoredZip([
        _ZipFixtureEntry('nested/good.txt', utf8.encode('good')),
        _ZipFixtureEntry(
          'bad.txt',
          utf8.encode('corrupt'),
          crcOverride: 0xDEADBEEF,
        ),
      ]));
      final output = Directory(p.join(root.path, 'out'));
      await expectLater(
        ArchiveManagerService.extractArchive(
          archivePath: archivePath,
          destinationDirectory: output.path,
        ),
        throwsA(anything),
      );
      expect(await _filesUnder(output), isEmpty);
      expect(
        await Directory(p.join(output.path, 'nested')).exists(),
        isFalse,
      );
    });

    test('declared-size bomb and size lies are rejected without output',
        () async {
      for (final (name, entry) in <(String, _ZipFixtureEntry)>[
        (
          'bomb.zip',
          _ZipFixtureEntry(
            'bomb.bin',
            utf8.encode('tiny'),
            declaredSizeOverride: 600 * 1024 * 1024,
          ),
        ),
        (
          'lie.zip',
          _ZipFixtureEntry(
            'lie.bin',
            utf8.encode('tiny'),
            declaredSizeOverride: 4096,
          ),
        ),
      ]) {
        final archivePath = p.join(root.path, name);
        await File(archivePath).writeAsBytes(_buildStoredZip([entry]));
        final output = Directory(p.join(root.path, 'out_$name'));
        await expectLater(
          ArchiveManagerService.extractArchive(
            archivePath: archivePath,
            destinationDirectory: output.path,
          ),
          throwsA(anything),
          reason: name,
        );
        expect(await _filesUnder(output), isEmpty, reason: name);
      }
    });

    test('highly compressible payload within absolute caps extracts',
        () async {
      final zeros = File(p.join(root.path, 'zeros.bin'))
        ..writeAsBytesSync(Uint8List(4 * 1024 * 1024));
      final zipPath = await ArchiveManagerService.createZip(
        sourcePaths: [zeros.path],
        destinationDirectory: root.path,
        archiveName: 'zeros',
      );
      final output = Directory(p.join(root.path, 'out'));
      expect(
        await ArchiveManagerService.extractArchive(
          archivePath: zipPath,
          destinationDirectory: output.path,
        ),
        1,
      );
      expect(
        await File(p.join(output.path, 'zeros.bin')).length(),
        4 * 1024 * 1024,
      );
    });

    test('truncated archive fails with no partial files', () async {
      final source = File(p.join(root.path, 'data.txt'))
        ..writeAsStringSync('x' * 5000);
      final zipPath = await ArchiveManagerService.createZip(
        sourcePaths: [source.path],
        destinationDirectory: root.path,
        archiveName: 'truncated',
      );
      final bytes = await File(zipPath).readAsBytes();
      await File(zipPath)
          .writeAsBytes(bytes.sublist(0, bytes.length ~/ 2), flush: true);
      final output = Directory(p.join(root.path, 'out'));
      await expectLater(
        ArchiveManagerService.extractArchive(
          archivePath: zipPath,
          destinationDirectory: output.path,
        ),
        throwsA(anything),
      );
      expect(await _filesUnder(output), isEmpty);
    });

    test('password ZIP needs the password and leaves no partial output',
        () async {
      final source = File(p.join(root.path, 'secret.txt'))
        ..writeAsStringSync('classified');
      final zipPath = await ArchiveManagerService.createZip(
        sourcePaths: [source.path],
        destinationDirectory: root.path,
        archiveName: 'secret',
        password: 'correct horse battery',
      );
      final output = Directory(p.join(root.path, 'out'));
      await expectLater(
        ArchiveManagerService.extractArchive(
          archivePath: zipPath,
          destinationDirectory: output.path,
        ),
        throwsA(anything),
      );
      expect(await _filesUnder(output), isEmpty);
      await expectLater(
        ArchiveManagerService.extractArchive(
          archivePath: zipPath,
          destinationDirectory: output.path,
          password: 'wrong password',
        ),
        throwsA(anything),
      );
      expect(await _filesUnder(output), isEmpty);
      expect(
        await ArchiveManagerService.extractArchive(
          archivePath: zipPath,
          destinationDirectory: output.path,
          password: 'correct horse battery',
        ),
        1,
      );
      expect(
        await File(p.join(output.path, 'secret.txt')).readAsString(),
        'classified',
      );
    });
  });

  group('TD-015 vault traversal, truncation and collision', () {
    late Directory root;
    late VaultEngine engine;
    const pin = '7319';

    setUp(() async {
      root = await Directory.systemTemp.createTemp('td_vault_a_');
      engine = VaultEngine(keyStore: InMemoryVaultMasterKeyStore());
      await engine.initialize(
        rootDir: p.join(root.path, 'vault'),
        pin: pin,
      );
    });

    tearDown(() async {
      await engine.dispose();
      if (await root.exists()) await root.delete(recursive: true);
    });

    VaultEntry entryWith({
      required String id,
      String fileName = 'file.txt',
      int sizeBytes = 0,
    }) =>
        VaultEntry(
          id: id,
          fileName: fileName,
          originalPath: 'test://fixture',
          sizeBytes: sizeBytes,
          addedAtIso: DateTime.utc(2026).toIso8601String(),
          mediaKind: VaultMediaKind.document,
          nonceHex: 'fixture',
          isDecoy: false,
        );

    test('crafted entry IDs cannot address files outside the vault',
        () async {
      final outside = File(p.join(root.path, 'outside.tdv'))
        ..writeAsStringSync('do not touch');
      final crafted = entryWith(id: '../outside', sizeBytes: 12);
      expect(
        await engine.restoreEntryToFolder(
          entry: crafted,
          pin: pin,
          destinationDir: p.join(root.path, 'out'),
        ),
        isNull,
      );
      expect(await engine.decryptBytesInMemory(entry: crafted, pin: pin),
          isNull);
      expect(await engine.buildPrivateStreamUrl(entry: crafted, pin: pin),
          isNull);
      await engine.shredEntry('../outside', pin: pin, decoyMode: false);
      expect(await outside.readAsString(), 'do not touch');
      expect(VaultEntry.isValidId('../outside'), isFalse);
      expect(VaultEntry.isValidId('v_0123456789abcdef'), isTrue);
    });

    test('zero-length entry restores; truncated/trailing blobs do not',
        () async {
      final empty = await engine.importBytes(
        plainBytes: Uint8List(0),
        fileName: 'empty.bin',
        pin: pin,
        decoyMode: false,
      );
      final output = Directory(p.join(root.path, 'out'));
      final restored = await engine.restoreEntryToFolder(
        entry: empty,
        pin: pin,
        destinationDir: output.path,
      );
      expect(restored, isNotNull);
      expect(await File(restored!).length(), 0);

      final blob = File(p.join(root.path, 'vault', '${empty.id}.tdv'));
      final complete = await blob.readAsBytes();

      // Header only: the authenticated empty chunk is missing.
      await blob.writeAsBytes(
        complete.sublist(0, TurboVaultCipher.headerLength),
        flush: true,
      );
      expect(
        await engine.restoreEntryToFolder(
          entry: empty,
          pin: pin,
          destinationDir: output.path,
        ),
        isNull,
      );

      // Trailing byte after a complete container.
      await blob.writeAsBytes([...complete, 0xFF], flush: true);
      expect(
        await engine.restoreEntryToFolder(
          entry: empty,
          pin: pin,
          destinationDir: output.path,
        ),
        isNull,
      );

      // No placeholder or partial restore remains behind.
      expect(await _filesUnder(output), hasLength(1));
    });

    test('container decoder rejects truncation and trailing bytes', () async {
      final container = await TurboVaultCipher.encryptBytes(
        plainBytes: Uint8List.fromList([1, 2, 3]),
        pin: pin,
      );
      await expectLater(
        TurboVaultCipher.decryptBytes(
          containerBytes: Uint8List.fromList([...container, 0]),
          pin: pin,
        ),
        throwsA(isA<FormatException>()),
      );
      await expectLater(
        TurboVaultCipher.decryptBytes(
          containerBytes: container.sublist(0, container.length - 1),
          pin: pin,
        ),
        throwsA(isA<FormatException>()),
      );
    });

    test('concurrent restores of one entry never overwrite each other',
        () async {
      final payload = Uint8List.fromList(
        List<int>.generate(100000, (i) => (i * 13) & 0xFF),
      );
      final entry = await engine.importBytes(
        plainBytes: payload,
        fileName: 'report.bin',
        pin: pin,
        decoyMode: false,
      );
      final output = Directory(p.join(root.path, 'out'));
      final restored = await Future.wait([
        engine.restoreEntryToFolder(
          entry: entry,
          pin: pin,
          destinationDir: output.path,
        ),
        engine.restoreEntryToFolder(
          entry: entry,
          pin: pin,
          destinationDir: output.path,
        ),
        engine.restoreEntryToFolder(
          entry: entry,
          pin: pin,
          destinationDir: output.path,
        ),
      ]);
      expect(restored, everyElement(isNotNull));
      expect(restored.toSet(), hasLength(3));
      for (final path in restored) {
        expect(await File(path!).readAsBytes(), payload);
      }
    });

    test('duplicate imports get distinct IDs; names truncate safely',
        () async {
      final first = await engine.importBytes(
        plainBytes: Uint8List.fromList([1]),
        fileName: 'same.txt',
        pin: pin,
        decoyMode: false,
      );
      final second = await engine.importBytes(
        plainBytes: Uint8List.fromList([2]),
        fileName: 'same.txt',
        pin: pin,
        decoyMode: false,
      );
      expect(first.id, isNot(second.id));

      final longName = '${'a' * 300}.txt';
      final longEntry = await engine.importBytes(
        plainBytes: Uint8List.fromList([3]),
        fileName: longName,
        pin: pin,
        decoyMode: false,
      );
      final output = Directory(p.join(root.path, 'out'));
      final restoredLong = await engine.restoreEntryToFolder(
        entry: longEntry,
        pin: pin,
        destinationDir: output.path,
      );
      expect(restoredLong, isNotNull);
      final restoredName = p.basename(restoredLong!);
      expect(restoredName.length, lessThanOrEqualTo(180));
      expect(restoredName, endsWith('.txt'));

      final reserved = await engine.importBytes(
        plainBytes: Uint8List.fromList([4]),
        fileName: 'CON.txt',
        pin: pin,
        decoyMode: false,
      );
      final restoredReserved = await engine.restoreEntryToFolder(
        entry: reserved,
        pin: pin,
        destinationDir: output.path,
      );
      expect(p.basename(restoredReserved!), 'CON_.txt');
    });
  });
}
