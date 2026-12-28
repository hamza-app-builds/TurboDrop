import 'dart:typed_data';

import 'vault_engine.dart';
import 'vault_engine_stub.dart';

VaultEngineDelegate createVaultEngineDelegate({VaultMasterKeyStore? keyStore}) => _WebVaultEngine();

class _WebVaultEngine implements VaultEngineDelegate {
  final List<VaultEntry> _entries = [];
  final Map<String, Uint8List> _memStore = {};
  String? _mainHash;
  String? _decoyHash;
  Uint8List _mainSalt = Uint8List(16);
  Uint8List _decoySalt = Uint8List(16);

  @override
  Future<void> initialize({required String rootDir, required String pin}) async {}

  @override
  Future<bool> hasPersistedPinConfig() async => _mainHash != null;

  @override
  Future<void> savePinHashes({
    required String mainPin,
    required String decoyPin,
  }) async {
    _mainSalt = TurboVaultCipher.randomBytes(16);
    _decoySalt = TurboVaultCipher.randomBytes(16);
    _mainHash = await TurboVaultCipher.hashPin(pin: mainPin, salt: _mainSalt);
    _decoyHash = await TurboVaultCipher.hashPin(
      pin: decoyPin,
      salt: _decoySalt,
    );
  }

  @override
  Future<String?> verifyPin(String enteredPin) async {
    if (_mainHash == null || _decoyHash == null) return null;
    final mh = await TurboVaultCipher.hashPin(pin: enteredPin, salt: _mainSalt);
    if (TurboVaultCipher.constantTimeEquals(mh, _mainHash!)) return 'main';
    final dh = await TurboVaultCipher.hashPin(
      pin: enteredPin,
      salt: _decoySalt,
    );
    if (TurboVaultCipher.constantTimeEquals(dh, _decoyHash!)) return 'decoy';
    return null;
  }

  @override
  Future<List<VaultEntry>> loadEntries({
    required bool decoyMode,
    required String pin,
  }) async => _entries.where((e) => e.isDecoy == decoyMode).toList();

  @override
  Future<VaultEntry?> importRealFile({
    required String sourcePath,
    required String fileName,
    required String pin,
    required bool decoyMode,
    bool burnAfterView = false,
    bool redactedSensitiveData = false,
  }) async {
    return importBytes(
      plainBytes: Uint8List.fromList(fileName.codeUnits),
      fileName: fileName,
      pin: pin,
      decoyMode: decoyMode,
      burnAfterView: burnAfterView,
      redactedSensitiveData: redactedSensitiveData,
    );
  }

  @override
  Future<VaultEntry> importBytes({
    required Uint8List plainBytes,
    required String fileName,
    required String pin,
    required bool decoyMode,
    bool burnAfterView = false,
    bool redactedSensitiveData = false,
  }) async {
    final id =
        'vw_${TurboVaultCipher.randomBytes(16).map((b) => b.toRadixString(16).padLeft(2, '0')).join()}';
    _memStore[id] = await TurboVaultCipher.encryptBytes(
      plainBytes: plainBytes,
      pin: pin,
    );
    final e = VaultEntry(
      id: id,
      fileName: fileName,
      originalPath: 'web://$fileName',
      sizeBytes: plainBytes.length,
      addedAtIso: DateTime.now().toIso8601String(),
      mediaKind: TurboVaultCipher.detectKind(fileName),
      nonceHex: 'AES256GCM',
      isDecoy: decoyMode,
      redactedSensitiveData: redactedSensitiveData,
      burnAfterView: burnAfterView,
    );
    _entries.insert(0, e);
    return e;
  }

  @override
  Future<Uint8List?> decryptBytesInMemory({
    required VaultEntry entry,
    required String pin,
  }) async {
    final enc = _memStore[entry.id];
    if (enc == null) return null;
    try {
      return await TurboVaultCipher.decryptBytes(containerBytes: enc, pin: pin);
    } catch (_) {
      return null;
    }
  }

  @override
  Future<String?> buildPrivateStreamUrl({
    required VaultEntry entry,
    required String pin,
  }) async => null;

  @override
  Future<String?> restoreEntryToFolder({
    required VaultEntry entry,
    required String pin,
    required String destinationDir,
  }) async {
    // The web delegate has no filesystem restore; never fabricate a
    // path (and never let stored metadata traverse one).
    if (!VaultEntry.isValidId(entry.id)) return null;
    return null;
  }

  @override
  Future<void> shredEntry(
    String entryId, {
    required String pin,
    required bool decoyMode,
  }) async {
    _memStore.remove(entryId);
    _entries.removeWhere((e) => e.id == entryId);
  }

  @override
  Future<void> dispose() async {}
}
