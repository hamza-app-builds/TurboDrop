import 'dart:typed_data';

import 'vault_engine.dart';
import 'vault_engine_stub.dart';

VaultEngineDelegate createVaultEngineDelegate() => _WebVaultEngine();

class _WebVaultEngine implements VaultEngineDelegate {
  final List<VaultEntry> _entries = [];
  final Map<String, Uint8List> _memStore = {};

  @override
  Future<void> initialize({required String rootDir, required String pin}) async {}

  @override
  Future<List<VaultEntry>> loadEntries({required bool decoyMode}) async =>
      _entries.where((e) => e.isDecoy == decoyMode).toList();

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
    final id = 'vw_${DateTime.now().millisecondsSinceEpoch}';
    final nonce = 'WEBVAULT';
    _memStore[id] = TurboVaultCipher.transform(
      plainBytes,
      pin: pin,
      nonceHex: nonce,
    );
    final e = VaultEntry(
      id: id,
      fileName: fileName,
      originalPath: 'web://$fileName',
      sizeBytes: plainBytes.length,
      addedAtIso: DateTime.now().toIso8601String(),
      mediaKind: TurboVaultCipher.detectKind(fileName),
      nonceHex: nonce,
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
    return TurboVaultCipher.transform(
      enc,
      pin: pin,
      nonceHex: entry.nonceHex,
    );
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
  }) async => '$destinationDir/${entry.fileName}';

  @override
  Future<void> shredEntry(String entryId) async {
    _memStore.remove(entryId);
    _entries.removeWhere((e) => e.id == entryId);
  }

  @override
  Future<void> dispose() async {}
}
