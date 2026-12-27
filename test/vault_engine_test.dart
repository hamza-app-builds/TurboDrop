import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:turbodrop/engine/vault_engine.dart';
import 'package:turbodrop/state/app_controller.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'TurboVaultCipher encrypts, streams via localhost HTTP Range from RAM, restores, and shreds cleanly',
    () async {
      final prevOverrides = HttpOverrides.current;
      HttpOverrides.global = null;
      addTearDown(() => HttpOverrides.global = prevOverrides);

      final tempDir = await Directory.systemTemp.createTemp('td_vault_test');
      addTearDown(() async {
        if (await tempDir.exists()) await tempDir.delete(recursive: true);
      });

      final vaultDir = '${tempDir.path}/vault';
      final restoreDir = '${tempDir.path}/restored';

      final engine = VaultEngine();
      addTearDown(engine.dispose);
      await engine.initialize(rootDir: vaultDir, pin: '2026');

      // Verify `.nomedia` exists so Android Gallery NEVER scans Vault files.
      expect(await File('$vaultDir/.nomedia').exists(), isTrue);

      final sampleMedia = Uint8List.fromList(
        List<int>.generate(120 * 1024, (i) => (i * 19 + 3) & 0xFF),
      );
      final entry = await engine.importBytes(
        plainBytes: sampleMedia,
        fileName: 'private_clip.mp4',
        pin: '2026',
        decoyMode: false,
      );

      // Encrypted file on disk must NOT equal plaintext!
      final diskBytes = await File('$vaultDir/${entry.id}.tdv').readAsBytes();
      expect(diskBytes.length, sampleMedia.length);
      expect(diskBytes, isNot(equals(sampleMedia)));

      // In-memory decrypt must match original byte-for-byte.
      final decrypted = await engine.decryptBytesInMemory(
        entry: entry,
        pin: '2026',
      );
      expect(decrypted, equals(sampleMedia));

      // Localhost RAM streaming server must support HTTP Range seeking cleanly!
      final streamUrl = await engine.buildPrivateStreamUrl(
        entry: entry,
        pin: '2026',
      );
      expect(streamUrl, isNotNull);

      final client = HttpClient();
      addTearDown(() => client.close(force: true));
      final req = await client.getUrl(Uri.parse(streamUrl!));
      req.headers.set(HttpHeaders.rangeHeader, 'bytes=1000-4999');
      final res = await req.close();
      expect(res.statusCode, HttpStatus.partialContent);

      final streamed = BytesBuilder();
      await for (final c in res) {
        streamed.add(c);
      }
      expect(streamed.takeBytes(), equals(sampleMedia.sublist(1000, 5000)));

      // Restore to folder must match original byte-for-byte.
      final restoredPath = await engine.restoreEntryToFolder(
        entry: entry,
        pin: '2026',
        destinationDir: restoreDir,
      );
      expect(restoredPath, isNotNull);
      expect(await File(restoredPath!).readAsBytes(), equals(sampleMedia));

      // Shredding must remove encrypted blob and index entry.
      await engine.shredEntry(entry.id);
      expect(await File('$vaultDir/${entry.id}.tdv').exists(), isFalse);
      expect(await engine.loadEntries(decoyMode: false), isEmpty);
    },
  );

  test(
    'AppController supports Main PIN, Decoy Ghost PIN (0000), and Intruder Log',
    () async {
      final controller = AppController(autoStartServer: false);
      addTearDown(controller.dispose);

      // Wrong PIN logs intruder alert and keeps vault locked.
      final wrong = await controller.unlockVaultWithPin('9999');
      expect(wrong, isFalse);
      expect(controller.vaultUnlocked, isFalse);
      expect(controller.intruderLogs.length, 1);

      // Decoy PIN opens Ghost Vault mode cleanly.
      final decoy = await controller.unlockVaultWithPin('0000');
      expect(decoy, isTrue);
      expect(controller.vaultUnlocked, isTrue);
      expect(controller.vaultDecoyActive, isTrue);

      await controller.lockVault();
      expect(controller.vaultUnlocked, isFalse);

      // Main PIN opens Real Vault.
      final real = await controller.unlockVaultWithPin('2026');
      expect(real, isTrue);
      expect(controller.vaultDecoyActive, isFalse);
    },
  );
}
