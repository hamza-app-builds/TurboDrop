import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:turbodrop/state/app_controller.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:turbodrop/engine/vault_master_key_store.dart';
import 'package:turbodrop/engine/vault_recovery.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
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


  test('recovery import is blocked in main and decoy unlocked sessions', () async {
    TestWidgetsFlutterBinding.ensureInitialized();

    SharedPreferences.setMockInitialValues({});
    const secureStorageChannel =
        MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
    final secureValues = <String, String>{};
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(secureStorageChannel, (call) async {
      final args = (call.arguments as Map?)?.cast<String, Object?>() ??
          const <String, Object?>{};
      final key = args['key'] as String?;
      switch (call.method) {
        case 'read':
          return key == null ? null : secureValues[key];
        case 'write':
          final value = args['value'];
          if (key == null || value is! String) {
            throw ArgumentError('Invalid secure-storage write arguments.');
          }
          secureValues[key] = value;
          return null;
        case 'delete':
          if (key != null) secureValues.remove(key);
          return null;
        case 'deleteAll':
          secureValues.clear();
          return null;
        case 'readAll':
          return Map<String, String>.from(secureValues);
        case 'containsKey':
          return key != null && secureValues.containsKey(key);
        default:
          return null;
      }
    });
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(secureStorageChannel, null);
    });
    final liveStore = InMemoryVaultMasterKeyStore();
    final controller = AppController(
      autoStartServer: false,
      vaultKeyStore: liveStore,
    );
    addTearDown(controller.dispose);

    await controller.updateVaultPins(
      newMainPin: 'main-pin-1234',
      newDecoyPin: 'decoy-pin-1234',
    );
    final recoverySource = InMemoryVaultMasterKeyStore();
    await recoverySource.writeKey(Uint8List.fromList(List.filled(32, 0x5A)));
    final exported = await VaultRecovery.exportMasterKey(
      keyStore: recoverySource,
      passphrase: 'correct horse battery staple',
    );

    expect(await controller.unlockVaultWithPin('main-pin-1234'), isTrue);
    final mainKeyBefore = await liveStore.readKey();
    await expectLater(
      controller.importVaultRecovery(
        exported: exported,
        passphrase: 'correct horse battery staple',
      ),
      throwsStateError,
    );
    expect(controller.vaultUnlocked, isTrue);
    expect(controller.vaultDecoyActive, isFalse);
    expect(await liveStore.readKey(), mainKeyBefore);

    expect(await controller.unlockVaultWithPin('decoy-pin-1234'), isTrue);
    expect(controller.vaultDecoyActive, isTrue);
    await expectLater(
      controller.importVaultRecovery(
        exported: exported,
        passphrase: 'correct horse battery staple',
      ),
      throwsStateError,
    );
    expect(controller.vaultUnlocked, isTrue);
    expect(controller.vaultDecoyActive, isTrue);
    expect(await liveStore.readKey(), mainKeyBefore);
  });

}
