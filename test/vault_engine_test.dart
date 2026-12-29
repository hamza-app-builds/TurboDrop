import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:turbodrop/engine/vault_engine.dart';
import 'package:turbodrop/state/app_controller.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('burn-after-view does not shred when a player merely seeks to the final byte range', () async {
    final previousOverrides = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = previousOverrides);

    final root = await Directory.systemTemp.createTemp('td_vault_burn_seek');
    addTearDown(() async {
      if (await root.exists()) await root.delete(recursive: true);
    });
    final engine = VaultEngine(keyStore: InMemoryVaultMasterKeyStore());
    addTearDown(engine.dispose);
    await engine.initialize(rootDir: '${root.path}/vault', pin: '7319');
    final entry = await engine.importBytes(
      plainBytes: Uint8List.fromList(
        List<int>.generate(512 * 1024, (i) => i & 0xFF),
      ),
      fileName: 'seek-test.mp4',
      pin: '7319',
      decoyMode: false,
      burnAfterView: true,
    );
    final url = await engine.buildPrivateStreamUrl(entry: entry, pin: '7319');
    expect(url, isNotNull);

    final client = HttpClient();
    addTearDown(() => client.close(force: true));
    final seekRequest = await client.getUrl(Uri.parse(url!));
    seekRequest.headers.set(HttpHeaders.rangeHeader, 'bytes=500000-524287');
    final seekResponse = await seekRequest.close();
    expect(seekResponse.statusCode, HttpStatus.partialContent);
    await seekResponse.drain<void>();
    await Future<void>.delayed(const Duration(milliseconds: 2200));
    expect(await engine.loadEntries(decoyMode: false, pin: '7319'), hasLength(1));

    final fullRequest = await client.getUrl(Uri.parse(url));
    final fullResponse = await fullRequest.close();
    expect(fullResponse.statusCode, HttpStatus.ok);
    await fullResponse.drain<void>();
    // The delayed shred includes asynchronous file overwrite + encrypted
    // index persistence; poll its durable postcondition instead of racing it
    // with a fixed 2.2-second sleep on slower CI runners.
    final burnDeadline = DateTime.now().add(const Duration(seconds: 6));
    var remaining = await engine.loadEntries(decoyMode: false, pin: '7319');
    while (remaining.isNotEmpty && DateTime.now().isBefore(burnDeadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
      remaining = await engine.loadEntries(decoyMode: false, pin: '7319');
    }
    expect(remaining, isEmpty);
  });


  test('burn-after-view only burns after a full-body GET, never a seek/range request', () {
    expect(
      VaultPlaybackPolicy.shouldBurnAfterSuccessfulRead(
        enabled: true,
        method: 'GET',
        rangeHeader: 'bytes=500000-524287',
        totalLength: 512 * 1024,
      ),
      isFalse,
    );
    expect(
      VaultPlaybackPolicy.shouldBurnAfterSuccessfulRead(
        enabled: true,
        method: 'GET',
        rangeHeader: null,
        totalLength: 512 * 1024,
      ),
      isTrue,
    );
    expect(
      VaultPlaybackPolicy.shouldBurnAfterSuccessfulRead(
        enabled: true,
        method: 'HEAD',
        rangeHeader: null,
        totalLength: 512 * 1024,
      ),
      isFalse,
    );
    expect(
      VaultPlaybackPolicy.shouldBurnAfterSuccessfulRead(
        enabled: false,
        method: 'GET',
        rangeHeader: null,
        totalLength: 512 * 1024,
      ),
      isFalse,
    );
  });


  test(
    'AES-256-GCM TDV3 Vault binds new files and index to device key, preserves TDV2 compatibility, rejects tampering, streams, restores, and shreds',
    () async {
      final prevOverrides = HttpOverrides.current;
      HttpOverrides.global = null;
      addTearDown(() => HttpOverrides.global = prevOverrides);

      final tempDir = await Directory.systemTemp.createTemp('td_vault_v3');
      addTearDown(() async {
        if (await tempDir.exists()) await tempDir.delete(recursive: true);
      });

      final vaultDir = '${tempDir.path}/vault';
      final restoreDir = '${tempDir.path}/restored';

      final keyStore = InMemoryVaultMasterKeyStore();
      final engine = VaultEngine(keyStore: keyStore);
      addTearDown(engine.dispose);
      await engine.initialize(rootDir: vaultDir, pin: '2026');
      await engine.savePinHashes(mainPin: '2026', decoyPin: '0000');

      // Verify `.nomedia` exists so Android Gallery NEVER scans Vault files.
      expect(await File('$vaultDir/.nomedia').exists(), isTrue);

      // Verify salted PBKDF2 PIN persistence survives a fresh VaultEngine restart!
      final restartedEngine = VaultEngine(keyStore: keyStore);
      addTearDown(restartedEngine.dispose);
      await restartedEngine.initialize(rootDir: vaultDir, pin: '2026');
      expect(await restartedEngine.hasPersistedPinConfig(), isTrue);
      expect(await restartedEngine.verifyPin('2026'), 'main');
      expect(await restartedEngine.verifyPin('0000'), 'decoy');
      expect(await restartedEngine.verifyPin('9999'), isNull);

      final sampleMedia = Uint8List.fromList(
        List<int>.generate(300 * 1024, (i) => (i * 19 + 3) & 0xFF),
      );
      final entry = await engine.importBytes(
        plainBytes: sampleMedia,
        fileName: 'top_secret_family_video.mp4',
        pin: '2026',
        decoyMode: false,
      );

      // 1. New encrypted files use TDV3 AES-256-GCM plus the device master key.
      final blobFile = File('$vaultDir/${entry.id}.tdv');
      final diskBytes = await blobFile.readAsBytes();
      expect(utf8.decode(diskBytes.sublist(0, 4)), 'TDV3');
      final deviceKey = await keyStore.readKey();
      expect(deviceKey, hasLength(32));
      expect(diskBytes.length, greaterThan(sampleMedia.length));
      expect(diskBytes, isNot(equals(sampleMedia)));

      // 2. Encrypted vault index on disk must NOT expose plaintext filenames!
      final indexBytes =
          await File('$vaultDir/vault_main_index.tdv2').readAsBytes();
      final indexTextLossy = latin1.decode(indexBytes);
      expect(indexTextLossy.contains('top_secret_family_video.mp4'), isFalse);

      // 3. Wrong PIN MUST fail AES-GCM authentication!
      await expectLater(
        () => TurboVaultCipher.decryptBytes(
          containerBytes: diskBytes,
          pin: '1111',
          deviceKey: deviceKey,
        ),
        throwsA(isA<SecretBoxAuthenticationError>()),
      );

      // 4. Flipping a single bit in ciphertext MUST fail AES-GCM MAC verification!
      final tampered = Uint8List.fromList(diskBytes);
      tampered[TurboVaultCipher.headerLength + 10] ^= 0x01;
      await expectLater(
        () => TurboVaultCipher.decryptBytes(
          containerBytes: tampered,
          pin: '2026',
          deviceKey: deviceKey,
        ),
        throwsA(isA<SecretBoxAuthenticationError>()),
      );

      // A different device key must fail even when the PIN is correct.
      await expectLater(
        () => TurboVaultCipher.decryptBytes(
          containerBytes: diskBytes,
          pin: '2026',
          deviceKey: Uint8List(32),
        ),
        throwsA(isA<SecretBoxAuthenticationError>()),
      );

      // TDV2 remains readable for backwards compatibility, but new writes use TDV3.
      final legacyV2 = await TurboVaultCipher.encryptBytes(
        plainBytes: Uint8List.fromList([1, 2, 3]),
        pin: '2026',
      );
      expect(utf8.decode(legacyV2.sublist(0, 4)), 'TDV2');
      expect(
        await TurboVaultCipher.decryptBytes(containerBytes: legacyV2, pin: '2026'),
        equals([1, 2, 3]),
      );

      // 5. In-memory decrypt with correct PIN and device key matches original byte-for-byte.
      final decrypted = await engine.decryptBytesInMemory(
        entry: entry,
        pin: '2026',
      );
      expect(decrypted, equals(sampleMedia));

      // 6. Localhost RAM streaming server supports O(1) seekable HTTP Range across 256KB AES-GCM chunks!
      final streamUrl = await engine.buildPrivateStreamUrl(
        entry: entry,
        pin: '2026',
      );
      expect(streamUrl, isNotNull);

      final client = HttpClient();
      addTearDown(() => client.close(force: true));
      final req = await client.getUrl(Uri.parse(streamUrl!));
      // Cross chunk boundary (chunk 0 ends at 262144, chunk 1 starts at 262144)!
      req.headers.set(HttpHeaders.rangeHeader, 'bytes=260000-270000');
      final res = await req.close();
      expect(res.statusCode, HttpStatus.partialContent);

      final streamed = BytesBuilder();
      await for (final c in res) {
        streamed.add(c);
      }
      expect(
        streamed.takeBytes(),
        equals(sampleMedia.sublist(260000, 270001)),
      );

      // 7. Restore to folder matches original byte-for-byte.
      final restoredPath = await engine.restoreEntryToFolder(
        entry: entry,
        pin: '2026',
        destinationDir: restoreDir,
      );
      expect(restoredPath, isNotNull);
      expect(await File(restoredPath!).readAsBytes(), equals(sampleMedia));

      // 8. Shredding overwrites and removes encrypted blob & index entry.
      await engine.shredEntry(entry.id, pin: '2026', decoyMode: false);
      expect(await blobFile.exists(), isFalse);
      expect(
        await engine.loadEntries(decoyMode: false, pin: '2026'),
        isEmpty,
      );

      // Removing the platform key must never silently create a replacement
      // while a TDV3 index/blob still exists.
      await keyStore.deleteKey();
      final missingKeyEngine = VaultEngine(keyStore: keyStore);
      addTearDown(missingKeyEngine.dispose);
      await expectLater(
        () => missingKeyEngine.initialize(rootDir: vaultDir, pin: '2026'),
        throwsA(isA<StateError>()),
      );
    },
  );

  test('legacy TDV2 vault entries and index are streamed, authenticated, and migrated to TDV3', () async {
    final tempDir = await Directory.systemTemp.createTemp('td_vault_migrate_v2');
    addTearDown(() async {
      if (await tempDir.exists()) await tempDir.delete(recursive: true);
    });
    final vaultDir = Directory('${tempDir.path}/vault');
    await vaultDir.create(recursive: true);
    const pin = '2468';
    final payload = Uint8List.fromList(
      List<int>.generate(420 * 1024, (i) => (i * 7 + 11) & 0xFF),
    );
    final legacyEntry = VaultEntry(
      id: 'legacy_entry',
      fileName: 'legacy-video.mp4',
      originalPath: 'legacy://video',
      sizeBytes: payload.length,
      addedAtIso: DateTime.utc(2025).toIso8601String(),
      mediaKind: VaultMediaKind.video,
      nonceHex: 'legacy',
      isDecoy: false,
    );
    final legacyBlob = await TurboVaultCipher.encryptBytes(
      plainBytes: payload,
      pin: pin,
    );
    final legacyIndex = await TurboVaultCipher.encryptBytes(
      plainBytes: Uint8List.fromList(
        utf8.encode(jsonEncode([legacyEntry.toJson()])),
      ),
      pin: pin,
    );
    final blobFile = File('${vaultDir.path}/legacy_entry.tdv');
    final indexFile = File('${vaultDir.path}/vault_main_index.tdv2');
    await blobFile.writeAsBytes(legacyBlob, flush: true);
    await indexFile.writeAsBytes(legacyIndex, flush: true);

    final keyStore = InMemoryVaultMasterKeyStore();
    final engine = VaultEngine(keyStore: keyStore);
    addTearDown(engine.dispose);
    await engine.initialize(rootDir: vaultDir.path, pin: pin);
    final entries = await engine.loadEntries(decoyMode: false, pin: pin);
    expect(entries.map((entry) => entry.id), ['legacy_entry']);

    final migratedBlob = await blobFile.readAsBytes();
    final migratedIndex = await indexFile.readAsBytes();
    expect(utf8.decode(migratedBlob.sublist(0, 4)), 'TDV3');
    expect(utf8.decode(migratedIndex.sublist(0, 4)), 'TDV3');
    final deviceKey = await keyStore.readKey();
    expect(deviceKey, hasLength(32));
    expect(
      await TurboVaultCipher.decryptBytes(
        containerBytes: migratedBlob,
        pin: pin,
        deviceKey: deviceKey,
      ),
      equals(payload),
    );
    final migratedIndexPlain = await TurboVaultCipher.decryptBytes(
      containerBytes: migratedIndex,
      pin: pin,
      deviceKey: deviceKey,
    );
    expect(
      (jsonDecode(utf8.decode(migratedIndexPlain)) as List).single['id'],
      'legacy_entry',
    );

    final restarted = VaultEngine(keyStore: keyStore);
    addTearDown(restarted.dispose);
    await restarted.initialize(rootDir: vaultDir.path, pin: pin);
    expect(
      (await restarted.loadEntries(decoyMode: false, pin: pin)).single.id,
      'legacy_entry',
    );
    expect(
      await restarted.decryptBytesInMemory(entry: entries.single, pin: pin),
      equals(payload),
    );
  });

  test('truncated legacy TDV2 entry is preserved and migration fails closed', () async {
    final tempDir = await Directory.systemTemp.createTemp('td_vault_migrate_truncated');
    addTearDown(() async {
      if (await tempDir.exists()) await tempDir.delete(recursive: true);
    });
    final vaultDir = Directory('${tempDir.path}/vault');
    await vaultDir.create(recursive: true);
    const pin = '8642';
    final payload = Uint8List.fromList(List<int>.generate(1024, (i) => i & 0xFF));
    final legacyEntry = VaultEntry(
      id: 'truncated_entry',
      fileName: 'legacy.bin',
      originalPath: 'legacy://binary',
      sizeBytes: payload.length,
      addedAtIso: DateTime.utc(2025).toIso8601String(),
      mediaKind: VaultMediaKind.document,
      nonceHex: 'legacy',
      isDecoy: false,
    );
    final completeBlob = await TurboVaultCipher.encryptBytes(
      plainBytes: payload,
      pin: pin,
    );
    final truncatedBlob = Uint8List.fromList(
      completeBlob.sublist(0, TurboVaultCipher.headerLength),
    );
    final blobFile = File('${vaultDir.path}/truncated_entry.tdv');
    await blobFile.writeAsBytes(truncatedBlob, flush: true);
    final indexBytes = await TurboVaultCipher.encryptBytes(
      plainBytes: Uint8List.fromList(
        utf8.encode(jsonEncode([legacyEntry.toJson()])),
      ),
      pin: pin,
    );
    await File('${vaultDir.path}/vault_main_index.tdv2')
        .writeAsBytes(indexBytes, flush: true);

    final engine = VaultEngine(keyStore: InMemoryVaultMasterKeyStore());
    addTearDown(engine.dispose);
    await engine.initialize(rootDir: vaultDir.path, pin: pin);
    await expectLater(
      () => engine.loadEntries(decoyMode: false, pin: pin),
      throwsA(isA<FormatException>()),
    );
    expect(await blobFile.readAsBytes(), equals(truncatedBlob));
    final leftovers = await vaultDir
        .list(followLinks: false)
        .where((entity) => entity.path.endsWith('.tmp'))
        .toList();
    expect(leftovers, isEmpty);
  });

  // TD-006: crash-recovery matrix for interrupted TDV2->TDV3 migration.
  test('migration crash recovery restores or discards backups correctly',
      () async {
    const pin = '1357';
    final deviceKey = Uint8List.fromList(List.filled(32, 0x5A));
    final legacy = await TurboVaultCipher.encryptBytes(
      plainBytes: Uint8List.fromList([1, 2, 3, 4]),
      pin: pin,
    );
    final migrated = await TurboVaultCipher.encryptBytes(
      plainBytes: Uint8List.fromList([1, 2, 3, 4]),
      pin: pin,
      deviceKey: deviceKey,
    );

    Future<Directory> scenario(
      String name,
      Map<String, List<int>> files,
    ) async {
      final root = await Directory.systemTemp.createTemp('td_vault_$name');
      addTearDown(() async {
        if (await root.exists()) await root.delete(recursive: true);
      });
      final vaultDir = Directory('${root.path}/vault');
      await vaultDir.create(recursive: true);
      for (final entry in files.entries) {
        await File('${vaultDir.path}/${entry.key}')
            .writeAsBytes(entry.value, flush: true);
      }
      return vaultDir;
    }

    Future<void> initialize(Directory vaultDir) async {
      final keyStore = InMemoryVaultMasterKeyStore();
      await keyStore.writeKey(deviceKey);
      final engine = VaultEngine(keyStore: keyStore);
      addTearDown(engine.dispose);
      await engine.initialize(rootDir: vaultDir.path, pin: pin);
    }

    // Completed replacement (TDV3 target): obsolete backup is removed,
    // target bytes are untouched.
    var dir = await scenario('done', {
      'entry.tdv': migrated,
      'entry.tdv.tdv2-backup': legacy,
    });
    await initialize(dir);
    expect(await File('${dir.path}/entry.tdv').readAsBytes(), migrated);
    expect(await File('${dir.path}/entry.tdv.tdv2-backup').exists(), isFalse);

    // Incomplete replacement (TDV2 target): the preserved original wins.
    final otherLegacy = await TurboVaultCipher.encryptBytes(
      plainBytes: Uint8List.fromList([9, 9, 9]),
      pin: pin,
    );
    dir = await scenario('incomplete', {
      'entry.tdv': otherLegacy,
      'entry.tdv.tdv2-backup': legacy,
    });
    await initialize(dir);
    expect(await File('${dir.path}/entry.tdv').readAsBytes(), legacy);
    expect(await File('${dir.path}/entry.tdv.tdv2-backup').exists(), isFalse);

    // Target missing entirely: backup is restored into place.
    dir = await scenario('missing', {'entry.tdv.tdv2-backup': legacy});
    await initialize(dir);
    expect(await File('${dir.path}/entry.tdv').readAsBytes(), legacy);

    // Stray migration temp files are cleaned; real files are kept.
    dir = await scenario('stray', {
      'entry.tdv': migrated,
      'entry.tdv.tdv3-migration-deadbeef.tmp': [0, 1, 2],
    });
    await initialize(dir);
    expect(await File('${dir.path}/entry.tdv').readAsBytes(), migrated);
    expect(
      await File('${dir.path}/entry.tdv.tdv3-migration-deadbeef.tmp').exists(),
      isFalse,
    );

    // Unknown target format: fail closed, backup preserved byte-for-byte.
    dir = await scenario('unknown', {
      'entry.tdv': List<int>.filled(64, 0x41),
      'entry.tdv.tdv2-backup': legacy,
    });
    final keyStore = InMemoryVaultMasterKeyStore();
    await keyStore.writeKey(deviceKey);
    final engine = VaultEngine(keyStore: keyStore);
    addTearDown(engine.dispose);
    await expectLater(
      () => engine.initialize(rootDir: dir.path, pin: pin),
      throwsStateError,
    );
    expect(
      await File('${dir.path}/entry.tdv.tdv2-backup').readAsBytes(),
      legacy,
    );
  });

  test('empty legacy TDV2 entry migrates to TDV3 and stays empty', () async {
    final root = await Directory.systemTemp.createTemp('td_vault_empty_v2');
    addTearDown(() async {
      if (await root.exists()) await root.delete(recursive: true);
    });
    final vaultDir = Directory('${root.path}/vault');
    await vaultDir.create(recursive: true);
    const pin = '9753';
    final entry = VaultEntry(
      id: 'empty_entry',
      fileName: 'empty.bin',
      originalPath: 'legacy://empty',
      sizeBytes: 0,
      addedAtIso: DateTime.utc(2025).toIso8601String(),
      mediaKind: VaultMediaKind.document,
      nonceHex: 'legacy',
      isDecoy: false,
    );
    await File('${vaultDir.path}/empty_entry.tdv').writeAsBytes(
      await TurboVaultCipher.encryptBytes(plainBytes: Uint8List(0), pin: pin),
      flush: true,
    );
    await File('${vaultDir.path}/vault_main_index.tdv2').writeAsBytes(
      await TurboVaultCipher.encryptBytes(
        plainBytes: Uint8List.fromList(
          utf8.encode(jsonEncode([entry.toJson()])),
        ),
        pin: pin,
      ),
      flush: true,
    );
    final keyStore = InMemoryVaultMasterKeyStore();
    final engine = VaultEngine(keyStore: keyStore);
    addTearDown(engine.dispose);
    await engine.initialize(rootDir: vaultDir.path, pin: pin);
    final entries = await engine.loadEntries(decoyMode: false, pin: pin);
    expect(entries.single.id, 'empty_entry');
    final blob = await File('${vaultDir.path}/empty_entry.tdv').readAsBytes();
    expect(utf8.decode(blob.sublist(0, 4)), 'TDV3');
    expect(
      await engine.decryptBytesInMemory(entry: entries.single, pin: pin),
      isEmpty,
    );
  });

  test('biometric prompt alone cannot unlock a PIN-derived vault key', () async {
    final controller = AppController(
      autoStartServer: false,
      vaultKeyStore: InMemoryVaultMasterKeyStore(),
    );
    addTearDown(controller.dispose);

    expect(await controller.unlockVaultWithBiometric(), isFalse);
    expect(controller.vaultUnlocked, isFalse);
  });

  test(
    'AppController rejects legacy predictable PIN defaults until explicit vault setup',
    () async {
      final controller = AppController(
        autoStartServer: false,
        vaultKeyStore: InMemoryVaultMasterKeyStore(),
      );
      addTearDown(controller.dispose);

      expect(controller.hasVaultPinSetup, isFalse);

      // Neither historic default PIN may unlock a fresh, unconfigured vault.
      expect(await controller.unlockVaultWithPin('2026'), isFalse);
      expect(await controller.unlockVaultWithPin('0000'), isFalse);
      expect(controller.vaultUnlocked, isFalse);
      expect(controller.intruderLogs, isEmpty);
    },
  );

  test('vault restore never overwrites an existing file or trusts stored path separators', () async {
    final tempDir = await Directory.systemTemp.createTemp('td_vault_restore_collision');
    addTearDown(() async {
      if (await tempDir.exists()) await tempDir.delete(recursive: true);
    });
    final vaultDir = '${tempDir.path}/vault';
    final outputDir = Directory('${tempDir.path}/out')..createSync();
    final engine = VaultEngine(keyStore: InMemoryVaultMasterKeyStore());
    addTearDown(engine.dispose);
    await engine.initialize(rootDir: vaultDir, pin: '7319');
    final entry = await engine.importBytes(
      plainBytes: Uint8List.fromList('vault payload'.codeUnits),
      fileName: 'nested/../report.txt',
      pin: '7319',
      decoyMode: false,
    );
    final existing = File('${outputDir.path}/report.txt')
      ..writeAsStringSync('keep original');
    final restored = await engine.restoreEntryToFolder(
      entry: entry,
      pin: '7319',
      destinationDir: outputDir.path,
    );
    expect(restored, isNotNull);
    expect(restored, isNot(existing.path));
    expect(await existing.readAsString(), 'keep original');
    expect(await File(restored!).readAsString(), 'vault payload');
    expect(File(restored).parent.path, outputDir.path);
  });

}
