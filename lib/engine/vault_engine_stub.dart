import 'dart:typed_data';
import 'vault_engine.dart';

abstract class VaultEngineDelegate {
  Future<void> initialize({required String rootDir, required String pin});

  Future<bool> hasPersistedPinConfig();

  Future<void> savePinHashes({
    required String mainPin,
    required String decoyPin,
  });

  Future<String?> verifyPin(String enteredPin);

  Future<List<VaultEntry>> loadEntries({
    required bool decoyMode,
    required String pin,
  });

  Future<VaultEntry?> importRealFile({
    required String sourcePath,
    required String fileName,
    required String pin,
    required bool decoyMode,
    bool burnAfterView = false,
    bool redactedSensitiveData = false,
  });

  Future<VaultEntry> importBytes({
    required Uint8List plainBytes,
    required String fileName,
    required String pin,
    required bool decoyMode,
    bool burnAfterView = false,
    bool redactedSensitiveData = false,
  });

  Future<Uint8List?> decryptBytesInMemory({
    required VaultEntry entry,
    required String pin,
  });

  Future<String?> buildPrivateStreamUrl({
    required VaultEntry entry,
    required String pin,
  });

  Future<String?> restoreEntryToFolder({
    required VaultEntry entry,
    required String pin,
    required String destinationDir,
  });

  Future<void> shredEntry(
    String entryId, {
    required String pin,
    required bool decoyMode,
  });

  Future<void> dispose();
}

VaultEngineDelegate createVaultEngineDelegate({VaultMasterKeyStore? keyStore}) =>
    throw UnsupportedError('VaultEngine requires IO or Web platform.');
