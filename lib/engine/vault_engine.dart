import 'dart:typed_data';

import 'vault_engine_stub.dart';
import 'vault_engine_stub.dart'
    if (dart.library.io) 'vault_engine_io.dart'
    if (dart.library.js_interop) 'vault_engine_web.dart'
    as impl;

enum VaultMediaKind { image, video, audio, document }

class VaultEntry {
  const VaultEntry({
    required this.id,
    required this.fileName,
    required this.originalPath,
    required this.sizeBytes,
    required this.addedAtIso,
    required this.mediaKind,
    required this.nonceHex,
    required this.isDecoy,
    this.redactedSensitiveData = false,
    this.burnAfterView = false,
    this.hiddenFromGallery = true,
  });

  final String id;
  final String fileName;
  final String originalPath;
  final int sizeBytes;
  final String addedAtIso;
  final VaultMediaKind mediaKind;
  final String nonceHex;
  final bool isDecoy;
  final bool redactedSensitiveData;
  final bool burnAfterView;
  final bool hiddenFromGallery;

  Map<String, dynamic> toJson() => {
    'id': id,
    'fileName': fileName,
    'originalPath': originalPath,
    'sizeBytes': sizeBytes,
    'addedAtIso': addedAtIso,
    'mediaKind': mediaKind.name,
    'nonceHex': nonceHex,
    'isDecoy': isDecoy,
    'redactedSensitiveData': redactedSensitiveData,
    'burnAfterView': burnAfterView,
    'hiddenFromGallery': hiddenFromGallery,
  };

  static VaultEntry fromJson(Map<String, dynamic> j) => VaultEntry(
    id: (j['id'] ?? '').toString(),
    fileName: (j['fileName'] ?? '').toString(),
    originalPath: (j['originalPath'] ?? '').toString(),
    sizeBytes: (j['sizeBytes'] as num?)?.toInt() ?? 0,
    addedAtIso: (j['addedAtIso'] ?? '').toString(),
    mediaKind: VaultMediaKind.values.firstWhere(
      (k) => k.name == j['mediaKind'],
      orElse: () => VaultMediaKind.document,
    ),
    nonceHex: (j['nonceHex'] ?? '00000000').toString(),
    isDecoy: j['isDecoy'] == true,
    redactedSensitiveData: j['redactedSensitiveData'] == true,
    burnAfterView: j['burnAfterView'] == true,
    hiddenFromGallery: j['hiddenFromGallery'] != false,
  );
}

class IntruderLogEntry {
  const IntruderLogEntry({
    required this.timestampIso,
    required this.enteredPin,
    required this.noteAr,
    required this.noteEn,
  });

  final String timestampIso;
  final String enteredPin;
  final String noteAr;
  final String noteEn;
}

/// Fast seekable stream cipher (position-indexed keystream) enabling O(1)
/// HTTP Range random-access decryption for smooth 4K private video streaming
/// directly from RAM without ever writing plaintext to disk!
class TurboVaultCipher {
  static Uint8List transform(
    Uint8List input, {
    required String pin,
    required String nonceHex,
    int byteOffset = 0,
  }) {
    final seedBytes = ('$pin::$nonceHex::TurboVaultV2').codeUnits;
    var state = 0x811C9DC5;
    for (final b in seedBytes) {
      state ^= b;
      state = (state * 0x01000193) & 0xFFFFFFFF;
    }

    final out = Uint8List(input.length);
    for (var i = 0; i < input.length; i++) {
      final pos = byteOffset + i;
      var k = state ^ ((pos * 0x9E3779B1) & 0xFFFFFFFF);
      k ^= (k >>> 15);
      k = (k * 0x85EBCA6B) & 0xFFFFFFFF;
      k ^= (k >>> 13);
      out[i] = input[i] ^ (k & 0xFF);
    }
    return out;
  }

  static VaultMediaKind detectKind(String fileName) {
    final l = fileName.toLowerCase();
    if (l.endsWith('.jpg') ||
        l.endsWith('.jpeg') ||
        l.endsWith('.png') ||
        l.endsWith('.webp') ||
        l.endsWith('.gif') ||
        l.endsWith('.heic')) {
      return VaultMediaKind.image;
    }
    if (l.endsWith('.mp4') ||
        l.endsWith('.mkv') ||
        l.endsWith('.mov') ||
        l.endsWith('.webm') ||
        l.endsWith('.avi')) {
      return VaultMediaKind.video;
    }
    if (l.endsWith('.mp3') ||
        l.endsWith('.wav') ||
        l.endsWith('.m4a') ||
        l.endsWith('.aac') ||
        l.endsWith('.ogg') ||
        l.endsWith('.flac')) {
      return VaultMediaKind.audio;
    }
    return VaultMediaKind.document;
  }
}

class VaultEngine {
  VaultEngine() : _delegate = impl.createVaultEngineDelegate();

  final VaultEngineDelegate _delegate;

  Future<void> initialize({required String rootDir, required String pin}) =>
      _delegate.initialize(rootDir: rootDir, pin: pin);

  Future<List<VaultEntry>> loadEntries({required bool decoyMode}) =>
      _delegate.loadEntries(decoyMode: decoyMode);

  Future<VaultEntry?> importRealFile({
    required String sourcePath,
    required String fileName,
    required String pin,
    required bool decoyMode,
    bool burnAfterView = false,
    bool redactedSensitiveData = false,
  }) => _delegate.importRealFile(
    sourcePath: sourcePath,
    fileName: fileName,
    pin: pin,
    decoyMode: decoyMode,
    burnAfterView: burnAfterView,
    redactedSensitiveData: redactedSensitiveData,
  );

  Future<VaultEntry> importBytes({
    required Uint8List plainBytes,
    required String fileName,
    required String pin,
    required bool decoyMode,
    bool burnAfterView = false,
    bool redactedSensitiveData = false,
  }) => _delegate.importBytes(
    plainBytes: plainBytes,
    fileName: fileName,
    pin: pin,
    decoyMode: decoyMode,
    burnAfterView: burnAfterView,
    redactedSensitiveData: redactedSensitiveData,
  );

  Future<Uint8List?> decryptBytesInMemory({
    required VaultEntry entry,
    required String pin,
  }) => _delegate.decryptBytesInMemory(entry: entry, pin: pin);

  /// Returns a localhost-only RAM-decrypted HTTP Range stream URL for playing
  /// private videos and audio inside PrivateMediaActivity without disk exposure!
  Future<String?> buildPrivateStreamUrl({
    required VaultEntry entry,
    required String pin,
  }) => _delegate.buildPrivateStreamUrl(entry: entry, pin: pin);

  Future<String?> restoreEntryToFolder({
    required VaultEntry entry,
    required String pin,
    required String destinationDir,
  }) => _delegate.restoreEntryToFolder(
    entry: entry,
    pin: pin,
    destinationDir: destinationDir,
  );

  /// Securely shreds (overwrites with zeros) and deletes an entry from the Vault.
  Future<void> shredEntry(String entryId) => _delegate.shredEntry(entryId);

  Future<void> dispose() => _delegate.dispose();
}
