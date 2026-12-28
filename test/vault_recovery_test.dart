import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:turbodrop/engine/vault_master_key_store.dart';
import 'package:turbodrop/engine/vault_recovery.dart';

void main() {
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
}