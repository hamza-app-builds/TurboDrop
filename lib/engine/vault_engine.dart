import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

import 'vault_engine_stub.dart';
import 'vault_master_key_store.dart';

export 'vault_master_key_store.dart';
import 'vault_engine_stub.dart'
    if (dart.library.io) 'vault_engine_io.dart'
    if (dart.library.js_interop) 'vault_engine_web.dart'
    as impl;


/// Pure policy for burn-after-view. A media seek/range request is not a
/// completed viewing session; only a full-body GET is eligible.
class VaultPlaybackPolicy {
  static bool shouldBurnAfterSuccessfulRead({
    required bool enabled,
    required String method,
    required String? rangeHeader,
    required int totalLength,
  }) =>
      enabled &&
      method.toUpperCase() == 'GET' &&
      rangeHeader == null &&
      totalLength > 0;
}

enum VaultMediaKind { image, video, audio, document }

class VaultEntry {
  /// Entry IDs become filesystem paths, so stored metadata must never be
  /// able to smuggle separators or traversal into an ID.
  static bool isValidId(String id) =>
      RegExp(r'^[A-Za-z0-9_-]{1,128}$').hasMatch(id);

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
    required this.maskedAttempt,
    required this.noteAr,
    required this.noteEn,
  });

  final String timestampIso;

  /// Never stores raw PINs in plaintext — only masked length indicator (e.g. "••••").
  final String maskedAttempt;
  final String noteAr;
  final String noteEn;
}

class VaultAuthConfig {
  const VaultAuthConfig({
    required this.isInitialized,
    required this.hasCustomPin,
  });

  final bool isInitialized;
  final bool hasCustomPin;
}

/// Military-grade NIST AES-256-GCM + PBKDF2-HMAC-SHA256 chunked AEAD cipher (`TDV2`).
/// - Derives a unique 256-bit key per file using PBKDF2-HMAC-SHA256 + 16-byte CSPRNG salt.
/// - Authenticates EVERY 256 KB chunk with a 128-bit GCM MAC tag + unique chunk nonce.
/// - Enables O(1) seekable HTTP Range 4K video decryption directly in RAM without ever
///   writing plaintext to disk, while rejecting any single-bit tampering or wrong PIN!
class TurboVaultCipher {
  static const List<int> magicV2 = [0x54, 0x44, 0x56, 0x32]; // "TDV2"
  static const List<int> magicV3 = [0x54, 0x44, 0x56, 0x33]; // "TDV3"
  static const int saltLength = 16;
  static const int baseNonceLength = 8;
  static const int headerLength = 36; // 4 magic + 16 salt + 8 baseNonce + 8 plainLen
  static const int plainChunkSize = 256 * 1024;
  static const int macLength = 16;
  static const int encChunkStride = plainChunkSize + macLength;

  // PBKDF2 iterations: 100,000 for PIN auth verification; 20,000 per file with unique 16B salt
  // for fast responsive multi-file vault imports while remaining GPU-resistant.
  static const int authPbkdf2Iterations = 100000;
  static const int filePbkdf2Iterations = 20000;

  static final AesGcm _aesGcm = AesGcm.with256bits();
  static final Random _rng = Random.secure();

  static Uint8List randomBytes(int length) {
    final out = Uint8List(length);
    for (var i = 0; i < length; i++) {
      out[i] = _rng.nextInt(256);
    }
    return out;
  }

  static Future<SecretKey> deriveKey({
    required String secret,
    required List<int> salt,
    int iterations = filePbkdf2Iterations,
  }) async {
    final pbkdf2 = Pbkdf2(
      macAlgorithm: Hmac.sha256(),
      iterations: iterations,
      bits: 256,
    );
    return pbkdf2.deriveKeyFromPassword(password: secret, nonce: salt);
  }

  static Future<String> hashPin({
    required String pin,
    required List<int> salt,
  }) async {
    final key = await deriveKey(
      secret: pin,
      salt: salt,
      iterations: authPbkdf2Iterations,
    );
    final raw = await key.extractBytes();
    return base64Encode(raw);
  }

  static bool constantTimeEquals(String a, String b) {
    if (a.length != b.length) return false;
    var diff = 0;
    for (var i = 0; i < a.length; i++) {
      diff |= a.codeUnitAt(i) ^ b.codeUnitAt(i);
    }
    return diff == 0;
  }

  static Uint8List chunkNonce(Uint8List baseNonce8, int chunkIndex) {
    final nonce = Uint8List(12);
    nonce.setRange(0, 8, baseNonce8);
    final bd = ByteData.sublistView(nonce, 8, 12);
    bd.setUint32(0, chunkIndex, Endian.big);
    return nonce;
  }

  static Uint8List buildHeader({
    required Uint8List salt,
    required Uint8List baseNonce8,
    required int plainLength,
    int formatVersion = 2,
  }) {
    final magic = switch (formatVersion) {
      2 => magicV2,
      3 => magicV3,
      _ => throw ArgumentError.value(formatVersion, 'formatVersion'),
    };
    final header = Uint8List(headerLength);
    header.setRange(0, 4, magic);
    header.setRange(4, 20, salt);
    header.setRange(20, 28, baseNonce8);
    ByteData.sublistView(header, 28, 36).setUint64(0, plainLength, Endian.big);
    return header;
  }

  static bool _matchesMagic(Uint8List header, List<int> magic) {
    if (header.length < magic.length) return false;
    for (var i = 0; i < magic.length; i++) {
      if (header[i] != magic[i]) return false;
    }
    return true;
  }

  static bool isV3Header(Uint8List header) => _matchesMagic(header, magicV3);

  static ({int formatVersion, Uint8List salt, Uint8List baseNonce8, int plainLength}) parseHeader(
    Uint8List header,
  ) {
    if (header.length < headerLength) {
      throw const FormatException('Invalid vault header (too short)');
    }
    final isV2 = _matchesMagic(header, magicV2);
    final isV3 = _matchesMagic(header, magicV3);
    if (!isV2 && !isV3) {
      throw const FormatException('Invalid vault magic bytes');
    }
    final salt = Uint8List.fromList(header.sublist(4, 20));
    final baseNonce8 = Uint8List.fromList(header.sublist(20, 28));
    final plainLen = ByteData.sublistView(header, 28, 36).getUint64(0, Endian.big);
    return (
      formatVersion: isV3 ? 3 : 2,
      salt: salt,
      baseNonce8: baseNonce8,
      plainLength: plainLen,
    );
  }

  /// Combines the user PIN with a random 256-bit platform-protected device key.
  /// TDV2 remains PIN-only for backwards compatibility; TDV3 requires both.
  static String vaultSecret({
    required String pin,
    required int formatVersion,
    Uint8List? deviceKey,
  }) {
    if (formatVersion == 2) return pin;
    if (formatVersion != 3 || deviceKey == null || deviceKey.length != 32) {
      throw StateError('TDV3 requires the original platform vault master key.');
    }
    return 'TurboDropVault/v3\u0000$pin\u0000${base64Encode(deviceKey)}';
  }

  /// Encrypts one plaintext chunk with AES-256-GCM + chunk index AAD binding
  /// (prevents chunk reordering or truncation attacks!).
  static Future<Uint8List> encryptChunk({
    required Uint8List plainChunk,
    required SecretKey key,
    required Uint8List baseNonce8,
    required int chunkIndex,
  }) async {
    final nonce = chunkNonce(baseNonce8, chunkIndex);
    final aad = Uint8List(4);
    ByteData.sublistView(aad).setUint32(0, chunkIndex, Endian.big);
    final box = await _aesGcm.encrypt(
      plainChunk,
      secretKey: key,
      nonce: nonce,
      aad: aad,
    );
    final out = Uint8List(box.cipherText.length + macLength);
    out.setRange(0, box.cipherText.length, box.cipherText);
    out.setRange(box.cipherText.length, out.length, box.mac.bytes);
    return out;
  }

  /// Decrypts & authenticates one chunk; throws [SecretBoxAuthenticationError]
  /// immediately if wrong PIN OR any bit in ciphertext/MAC was tampered!
  static Future<Uint8List> decryptChunk({
    required Uint8List encChunkWithMac,
    required SecretKey key,
    required Uint8List baseNonce8,
    required int chunkIndex,
  }) async {
    if (encChunkWithMac.length < macLength) {
      throw const FormatException('Corrupted encrypted vault chunk');
    }
    final ctLen = encChunkWithMac.length - macLength;
    final cipherText = encChunkWithMac.sublist(0, ctLen);
    final macBytes = encChunkWithMac.sublist(ctLen);
    final nonce = chunkNonce(baseNonce8, chunkIndex);
    final aad = Uint8List(4);
    ByteData.sublistView(aad).setUint32(0, chunkIndex, Endian.big);
    final box = SecretBox(cipherText, nonce: nonce, mac: Mac(macBytes));
    final plain = await _aesGcm.decrypt(box, secretKey: key, aad: aad);
    return Uint8List.fromList(plain);
  }

  /// Encrypts a full byte buffer (e.g. vault index or small file) into TDV2 AES-256-GCM container.
  static Future<Uint8List> encryptBytes({
    required Uint8List plainBytes,
    required String pin,
    Uint8List? deviceKey,
  }) async {
    final formatVersion = deviceKey == null ? 2 : 3;
    final salt = randomBytes(saltLength);
    final baseNonce8 = randomBytes(baseNonceLength);
    final secret = vaultSecret(
      pin: pin,
      formatVersion: formatVersion,
      deviceKey: deviceKey,
    );
    final key = await deriveKey(secret: secret, salt: salt);
    final header = buildHeader(
      salt: salt,
      baseNonce8: baseNonce8,
      plainLength: plainBytes.length,
      formatVersion: formatVersion,
    );
    final builder = BytesBuilder(copy: false)..add(header);
    if (plainBytes.isEmpty) {
      builder.add(
        await encryptChunk(
          plainChunk: Uint8List(0),
          key: key,
          baseNonce8: baseNonce8,
          chunkIndex: 0,
        ),
      );
    } else {
      var offset = 0;
      var chunkIdx = 0;
      while (offset < plainBytes.length) {
        final end = min(offset + plainChunkSize, plainBytes.length);
        final slice = Uint8List.sublistView(plainBytes, offset, end);
        builder.add(
          await encryptChunk(
            plainChunk: slice,
            key: key,
            baseNonce8: baseNonce8,
            chunkIndex: chunkIdx,
          ),
        );
        offset = end;
        chunkIdx++;
      }
    }
    return builder.takeBytes();
  }

  /// Decrypts & authenticates a full TDV2 AES-256-GCM byte container.
  /// Throws [SecretBoxAuthenticationError] on wrong PIN or tampering!
  static Future<Uint8List> decryptBytes({
    required Uint8List containerBytes,
    required String pin,
    Uint8List? deviceKey,
  }) async {
    final meta = parseHeader(containerBytes);
    // TD-015: reject truncated containers and trailing bytes exactly;
    // a zero-length plaintext still carries one authenticated chunk.
    final chunkCount = meta.plainLength == 0
        ? 1
        : (meta.plainLength + plainChunkSize - 1) ~/ plainChunkSize;
    final expectedLength =
        headerLength + meta.plainLength + chunkCount * macLength;
    if (containerBytes.length != expectedLength) {
      throw const FormatException(
        'Vault container is truncated or has trailing bytes',
      );
    }
    final secret = vaultSecret(
      pin: pin,
      formatVersion: meta.formatVersion,
      deviceKey: deviceKey,
    );
    final key = await deriveKey(secret: secret, salt: meta.salt);
    final builder = BytesBuilder(copy: false);
    var offset = headerLength;
    var chunkIdx = 0;
    if (meta.plainLength == 0) {
      final encChunk = containerBytes.sublist(offset);
      builder.add(
        await decryptChunk(
          encChunkWithMac: encChunk,
          key: key,
          baseNonce8: meta.baseNonce8,
          chunkIndex: 0,
        ),
      );
      return builder.takeBytes();
    }
    var plainRead = 0;
    while (plainRead < meta.plainLength) {
      final expectedPlain = min(plainChunkSize, meta.plainLength - plainRead);
      final expectedEnc = expectedPlain + macLength;
      if (offset + expectedEnc > containerBytes.length) {
        throw const FormatException('Truncated TDV2 encrypted container');
      }
      final encChunk = Uint8List.sublistView(
        containerBytes,
        offset,
        offset + expectedEnc,
      );
      final plain = await decryptChunk(
        encChunkWithMac: encChunk,
        key: key,
        baseNonce8: meta.baseNonce8,
        chunkIndex: chunkIdx,
      );
      builder.add(plain);
      offset += expectedEnc;
      plainRead += plain.length;
      chunkIdx++;
    }
    return builder.takeBytes();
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
  VaultEngine({VaultMasterKeyStore? keyStore})
      : _delegate = impl.createVaultEngineDelegate(keyStore: keyStore);

  final VaultEngineDelegate _delegate;

  Future<void> initialize({required String rootDir, required String pin}) =>
      _delegate.initialize(rootDir: rootDir, pin: pin);

  Future<bool> hasPersistedPinConfig() => _delegate.hasPersistedPinConfig();

  Future<void> savePinHashes({
    required String mainPin,
    required String decoyPin,
  }) => _delegate.savePinHashes(mainPin: mainPin, decoyPin: decoyPin);

  /// Returns `'main'`, `'decoy'`, or `null` if PIN is invalid!
  Future<String?> verifyPin(String enteredPin) =>
      _delegate.verifyPin(enteredPin);

  Future<List<VaultEntry>> loadEntries({
    required bool decoyMode,
    required String pin,
  }) => _delegate.loadEntries(decoyMode: decoyMode, pin: pin);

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

  /// Securely shreds (full-file random + zero overwrite) and deletes an entry.
  Future<void> shredEntry(
    String entryId, {
    required String pin,
    required bool decoyMode,
  }) => _delegate.shredEntry(entryId, pin: pin, decoyMode: decoyMode);

  Future<void> dispose() => _delegate.dispose();
}
