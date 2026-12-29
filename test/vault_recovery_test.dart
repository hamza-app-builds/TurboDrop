import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:turbodrop/state/app_controller.dart';
import 'package:turbodrop/engine/vault_master_key_store.dart';
import 'package:turbodrop/engine/vault_recovery.dart';

class _TrackingVaultKeyStore implements VaultMasterKeyStore {
  Uint8List? storedKey;
  Uint8List? lastReadBuffer;

  @override
  Future<Uint8List?> readKey() async {
    final stored = storedKey;
    if (stored == null) return null;
    lastReadBuffer = Uint8List.fromList(stored);
    return lastReadBuffer;
  }

  @override
  Future<void> writeKey(Uint8List key) async {
    storedKey = Uint8List.fromList(key);
  }

  @override
  Future<void> deleteKey() async {
    storedKey?.fillRange(0, storedKey!.length, 0);
    storedKey = null;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('recovery export zeroizes its temporary key buffer', () async {
    final store = _TrackingVaultKeyStore();
    final key = Uint8List.fromList(List.generate(32, (i) => i + 3));
    await store.writeKey(key);

    await VaultRecovery.exportMasterKey(
      keyStore: store,
      passphrase: 'correct horse battery staple',
    );

    expect(store.lastReadBuffer, everyElement(0));
    expect(store.storedKey, key);
  });

  test('recovery import zeroizes the temporary existing-key read buffer', () async {
    final source = InMemoryVaultMasterKeyStore();
    final key = Uint8List.fromList(List.generate(32, (i) => 255 - i));
    await source.writeKey(key);
    final exported = await VaultRecovery.exportMasterKey(
      keyStore: source,
      passphrase: 'correct horse battery staple',
    );
    final target = _TrackingVaultKeyStore();
    await target.writeKey(key);

    await VaultRecovery.importMasterKey(
      keyStore: target,
      exported: exported,
      passphrase: 'correct horse battery staple',
    );

    expect(target.lastReadBuffer, everyElement(0));
    expect(target.storedKey, key);
  });

  test('recovery export/import restores the exact master key', () async {
    final source = InMemoryVaultMasterKeyStore();
    final key = Uint8List.fromList(List.generate(32, (i) => i * 7 % 256));
    await source.writeKey(key);
    final exported = await VaultRecovery.exportMasterKey(
      keyStore: source,
      passphrase: 'correct horse battery staple',
    );
    expect(exported.contains(String.fromCharCodes(key)), isFalse);

    final restored = InMemoryVaultMasterKeyStore();
    await VaultRecovery.importMasterKey(
      keyStore: restored,
      exported: exported,
      passphrase: 'correct horse battery staple',
    );
    expect(await restored.readKey(), key);
  });

  test('recovery import is idempotent for the same key and refuses replacement', () async {
    final source = InMemoryVaultMasterKeyStore();
    final originalKey = Uint8List.fromList(List.generate(32, (i) => i + 1));
    await source.writeKey(originalKey);
    final exported = await VaultRecovery.exportMasterKey(
      keyStore: source,
      passphrase: 'correct horse battery staple',
    );

    final sameKeyStore = InMemoryVaultMasterKeyStore();
    await sameKeyStore.writeKey(originalKey);
    await VaultRecovery.importMasterKey(
      keyStore: sameKeyStore,
      exported: exported,
      passphrase: 'correct horse battery staple',
    );
    expect(await sameKeyStore.readKey(), originalKey);

    final differentKeyStore = InMemoryVaultMasterKeyStore();
    final liveKey = Uint8List.fromList(List.filled(32, 0xA5));
    await differentKeyStore.writeKey(liveKey);
    await expectLater(
      VaultRecovery.importMasterKey(
        keyStore: differentKeyStore,
        exported: exported,
        passphrase: 'correct horse battery staple',
      ),
      throwsStateError,
    );
    expect(await differentKeyStore.readKey(), liveKey);
  });

  test('wrong passphrase and tampering fail without writing a key', () async {
    final source = InMemoryVaultMasterKeyStore();
    await source.writeKey(Uint8List.fromList(List.filled(32, 9)));
    final exported = await VaultRecovery.exportMasterKey(
      keyStore: source,
      passphrase: 'correct horse battery staple',
    );
    final target = InMemoryVaultMasterKeyStore();
    await expectLater(
      VaultRecovery.importMasterKey(
        keyStore: target,
        exported: exported,
        passphrase: 'wrong horse battery staple!',
      ),
      throwsFormatException,
    );
    expect(await target.readKey(), isNull);
    await expectLater(
      VaultRecovery.importMasterKey(
        keyStore: target,
        exported: 'not-a-recovery-export',
        passphrase: 'correct horse battery staple',
      ),
      throwsFormatException,
    );
    expect(await target.readKey(), isNull);
  });

  test('short passphrases and missing keys are rejected', () async {
    final empty = InMemoryVaultMasterKeyStore();
    await expectLater(
      VaultRecovery.exportMasterKey(keyStore: empty, passphrase: 'short'),
      throwsArgumentError,
    );
    await expectLater(
      VaultRecovery.exportMasterKey(
        keyStore: empty,
        passphrase: 'long enough passphrase',
      ),
      throwsStateError,
    );
  });

  test('AppController restores the live vault key store and stays locked', () async {
    final source = InMemoryVaultMasterKeyStore();
    final originalKey = Uint8List.fromList(List.generate(32, (i) => 255 - i));
    await source.writeKey(originalKey);
    final exported = await VaultRecovery.exportMasterKey(
      keyStore: source,
      passphrase: 'correct horse battery staple',
    );

    final liveStore = InMemoryVaultMasterKeyStore();
    final controller = AppController(
      autoStartServer: false,
      vaultKeyStore: liveStore,
    );
    addTearDown(controller.dispose);

    await controller.importVaultRecovery(
      exported: exported,
      passphrase: 'correct horse battery staple',
    );

    expect(await liveStore.readKey(), originalKey);
    expect(controller.vaultUnlocked, isFalse);
  });

  test('recovery import guard blocks main and decoy unlocked sessions', () {
    expect(
      () => VaultRecovery.requireImportAllowed(
        vaultUnlocked: true,
        decoyActive: false,
      ),
      throwsStateError,
    );
    expect(
      () => VaultRecovery.requireImportAllowed(
        vaultUnlocked: true,
        decoyActive: true,
      ),
      throwsStateError,
    );
    expect(
      () => VaultRecovery.requireImportAllowed(
        vaultUnlocked: false,
        decoyActive: false,
      ),
      returnsNormally,
    );
  });


  test('concurrent recovery imports cannot overwrite the first installed key', () async {
    final sourceA = InMemoryVaultMasterKeyStore();
    final sourceB = InMemoryVaultMasterKeyStore();
    final keyA = Uint8List.fromList(List.filled(32, 0x31));
    final keyB = Uint8List.fromList(List.filled(32, 0x72));
    await sourceA.writeKey(keyA);
    await sourceB.writeKey(keyB);
    const passphrase = 'correct horse battery staple';
    final exportA = await VaultRecovery.exportMasterKey(
      keyStore: sourceA,
      passphrase: passphrase,
    );
    final exportB = await VaultRecovery.exportMasterKey(
      keyStore: sourceB,
      passphrase: passphrase,
    );
    final target = InMemoryVaultMasterKeyStore();

    Future<Object?> attempt(String exported) async {
      try {
        await VaultRecovery.importMasterKey(
          keyStore: target,
          exported: exported,
          passphrase: passphrase,
        );
        return null;
      } catch (error) {
        return error;
      }
    }

    final outcomes = await Future.wait<Object?>([
      attempt(exportA),
      attempt(exportB),
    ]);
    expect(outcomes.where((result) => result == null), hasLength(1));
    expect(outcomes.whereType<StateError>(), hasLength(1));
    final installed = await target.readKey();
    expect(installed, anyOf(equals(keyA), equals(keyB)));
  });

  test('malformed recovery envelopes are rejected before key derivation', () async {
    final source = InMemoryVaultMasterKeyStore();
    await source.writeKey(Uint8List.fromList(List.filled(32, 0x4D)));
    final exported = await VaultRecovery.exportMasterKey(
      keyStore: source,
      passphrase: 'correct horse battery staple',
    );
    final target = InMemoryVaultMasterKeyStore();

    Future<String> envelope(Map<String, dynamic> changes) async {
      final decoded = jsonDecode(utf8.decode(base64Decode(exported)))
          as Map<String, dynamic>;
      decoded.addAll(changes);
      return base64Encode(utf8.encode(jsonEncode(decoded)));
    }

    await expectLater(
      VaultRecovery.importMasterKey(
        keyStore: target,
        exported: base64Encode(utf8.encode('[]')),
        passphrase: 'correct horse battery staple',
      ),
      throwsFormatException,
    );
    await expectLater(
      VaultRecovery.importMasterKey(
        keyStore: target,
        exported: await envelope({'unexpected': true}),
        passphrase: 'correct horse battery staple',
      ),
      throwsFormatException,
    );
    await expectLater(
      VaultRecovery.importMasterKey(
        keyStore: target,
        exported: await envelope({'iterations': 210000.5}),
        passphrase: 'correct horse battery staple',
      ),
      throwsFormatException,
    );
    await expectLater(
      VaultRecovery.importMasterKey(
        keyStore: target,
        exported: List<String>.filled(8193, 'A').join(),
        passphrase: 'correct horse battery staple',
      ),
      throwsFormatException,
    );
    expect(await target.readKey(), isNull);
  });

  // TD-006: AEAD tampering and KDF-downgrade attempts must not import.
  test('tampered ciphertext/MAC and downgraded KDF are rejected', () async {
    final source = InMemoryVaultMasterKeyStore();
    await source.writeKey(Uint8List.fromList(List.filled(32, 0x2B)));
    const passphrase = 'correct horse battery staple';
    final exported = await VaultRecovery.exportMasterKey(
      keyStore: source,
      passphrase: passphrase,
    );
    final target = InMemoryVaultMasterKeyStore();

    String mutated(void Function(Map<String, dynamic>) change) {
      final decoded = jsonDecode(utf8.decode(base64Decode(exported)))
          as Map<String, dynamic>;
      change(decoded);
      return base64Encode(utf8.encode(jsonEncode(decoded)));
    }

    String flipFirstByte(String encoded) {
      final bytes = base64Decode(encoded);
      bytes[0] ^= 0x01;
      return base64Encode(bytes);
    }

    for (final bad in [
      mutated((j) => j['cipherText'] = flipFirstByte(j['cipherText'] as String)),
      mutated((j) => j['mac'] = flipFirstByte(j['mac'] as String)),
      mutated((j) => j['salt'] = flipFirstByte(j['salt'] as String)),
      mutated((j) => j['iterations'] = 1000),
      mutated((j) => j['v'] = 2),
      mutated((j) => j['kdf'] = 'none'),
    ]) {
      await expectLater(
        VaultRecovery.importMasterKey(
          keyStore: target,
          exported: bad,
          passphrase: passphrase,
        ),
        throwsFormatException,
      );
      expect(await target.readKey(), isNull);
    }

    // The untouched export still imports after the rejected attempts,
    // and a re-export from the restored store round-trips the same key.
    await VaultRecovery.importMasterKey(
      keyStore: target,
      exported: exported,
      passphrase: passphrase,
    );
    final reExported = await VaultRecovery.exportMasterKey(
      keyStore: target,
      passphrase: passphrase,
    );
    final third = InMemoryVaultMasterKeyStore();
    await VaultRecovery.importMasterKey(
      keyStore: third,
      exported: reExported,
      passphrase: passphrase,
    );
    expect(await third.readKey(), Uint8List.fromList(List.filled(32, 0x2B)));
  });
}
