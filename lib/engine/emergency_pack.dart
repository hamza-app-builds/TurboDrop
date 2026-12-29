import 'dart:convert';
import 'dart:math';

import 'package:cryptography/cryptography.dart';

import 'pairing_crypto.dart';

/// One document the user preselected for the family emergency pack
/// (passport scan, ID, insurance, medical record, ...).
class EmergencyDocument {
  EmergencyDocument({
    required this.name,
    required List<int> bytes,
    this.mimeType,
  }) : bytes = List<int>.unmodifiable(bytes);

  /// Display/file name only. Path separators and traversal are rejected by
  /// [EmergencyPackBuilder.seal] so a pack can never write outside the
  /// receiver's chosen folder.
  final String name;
  final List<int> bytes;
  final String? mimeType;
}

/// A document recovered from a verified pack.
class OpenedEmergencyDocument {
  const OpenedEmergencyDocument({
    required this.name,
    required this.bytes,
    required this.sha256Hex,
    this.mimeType,
  });

  final String name;
  final List<int> bytes;
  final String sha256Hex;
  final String? mimeType;
}

/// Authenticated proof that the trusted device received the whole pack
/// intact. The sender verifies it with [EmergencyPackProtocol.verifyReceipt]
/// before telling the user "وصلت وسليمة".
class EmergencyReceipt {
  const EmergencyReceipt({
    required this.packId,
    required this.recipientIdentity,
    required this.receivedAt,
    required this.manifestSha256Hex,
    required this.documentCount,
    required this.totalBytes,
    required this.macBase64,
  });

  final String packId;
  final String recipientIdentity;
  final DateTime receivedAt;
  final String manifestSha256Hex;
  final int documentCount;
  final int totalBytes;

  /// HMAC-SHA256 over the fields above, keyed with the pairing session key.
  final String macBase64;

  Map<String, Object?> toJson() => {
    'packId': packId,
    'recipientIdentity': recipientIdentity,
    'receivedAt': receivedAt.toUtc().toIso8601String(),
    'manifestSha256Hex': manifestSha256Hex,
    'documentCount': documentCount,
    'totalBytes': totalBytes,
    'macBase64': macBase64,
  };

  factory EmergencyReceipt.fromJson(Map<String, Object?> json) {
    return EmergencyReceipt(
      packId: _string(json, 'packId'),
      recipientIdentity: _string(json, 'recipientIdentity'),
      receivedAt: DateTime.parse(_string(json, 'receivedAt')),
      manifestSha256Hex: _string(json, 'manifestSha256Hex'),
      documentCount: _int(json, 'documentCount'),
      totalBytes: _int(json, 'totalBytes'),
      macBase64: _string(json, 'macBase64'),
    );
  }
}

/// Result of opening a pack: every document, or nothing. Opening fails
/// closed — a single tampered or missing document rejects the whole pack,
/// so the receiver never acts on a partial emergency set.
class OpenedEmergencyPack {
  const OpenedEmergencyPack({
    required this.packId,
    required this.senderIdentity,
    required this.documents,
    required this.receipt,
  });

  final String packId;
  final String senderIdentity;
  final List<OpenedEmergencyDocument> documents;
  final EmergencyReceipt receipt;
}

/// Wire form of a sealed pack. Safe to send over any transport: document
/// names, sizes and hashes live inside the encrypted manifest, so an
/// observer sees only ciphertext lengths.
class SealedEmergencyPack {
  const SealedEmergencyPack({
    required this.packId,
    required this.senderIdentity,
    required this.recipientIdentity,
    required this.createdAt,
    required this.expiresAt,
    required this.manifestChunk,
    required this.documentChunks,
  });

  static const int wireVersion = 1;

  final String packId;
  final String senderIdentity;
  final String recipientIdentity;
  final DateTime createdAt;
  final DateTime expiresAt;
  final EncryptedTransferChunk manifestChunk;
  final List<EncryptedTransferChunk> documentChunks;

  Map<String, Object?> toJson() => {
    'version': wireVersion,
    'packId': packId,
    'senderIdentity': senderIdentity,
    'recipientIdentity': recipientIdentity,
    'createdAt': createdAt.toUtc().toIso8601String(),
    'expiresAt': expiresAt.toUtc().toIso8601String(),
    'manifest': _chunkToJson(manifestChunk),
    'documents': [for (final chunk in documentChunks) _chunkToJson(chunk)],
  };

  factory SealedEmergencyPack.fromJson(Map<String, Object?> json) {
    if (json['version'] != wireVersion) {
      throw const FormatException('Unsupported emergency pack version.');
    }
    final documents = json['documents'];
    if (documents is! List ||
        documents.isEmpty ||
        documents.length > EmergencyPackProtocol.maxDocuments) {
      throw const FormatException('Invalid emergency pack document list.');
    }
    return SealedEmergencyPack(
      packId: _string(json, 'packId'),
      senderIdentity: _string(json, 'senderIdentity'),
      recipientIdentity: _string(json, 'recipientIdentity'),
      createdAt: DateTime.parse(_string(json, 'createdAt')),
      expiresAt: DateTime.parse(_string(json, 'expiresAt')),
      manifestChunk: _chunkFromJson(json['manifest']),
      documentChunks: [for (final chunk in documents) _chunkFromJson(chunk)],
    );
  }

  static Map<String, Object?> _chunkToJson(EncryptedTransferChunk chunk) => {
    'nonce': base64Encode(chunk.nonce),
    'cipherText': base64Encode(chunk.cipherText),
    'mac': base64Encode(chunk.mac),
  };

  static EncryptedTransferChunk _chunkFromJson(Object? value) {
    if (value is! Map) {
      throw const FormatException('Invalid encrypted chunk.');
    }
    final json = value.cast<String, Object?>();
    return EncryptedTransferChunk(
      nonce: base64Decode(_string(json, 'nonce')),
      cipherText: base64Decode(_string(json, 'cipherText')),
      mac: base64Decode(_string(json, 'mac')),
    );
  }
}

/// Protocol unit for point 23: one-tap family emergency pack.
///
/// The user preselects the documents once; sending is then a single action
/// to an already-trusted device. This unit owns sealing, opening and the
/// authenticated receipt. It deliberately does not own transport or UI:
/// callers must pass a [SecretKey] derived from the authenticated pairing
/// with that trusted device (see pairing_crypto.dart) and must have
/// verified [recipientIdentity] against the saved trust list. A pack is
/// bound to one recipient and a short lifetime, every document is
/// AEAD-encrypted and SHA-256-checked, and the receiver returns an
/// HMAC-authenticated receipt the sender verifies before confirming.
class EmergencyPackProtocol {
  EmergencyPackProtocol({DateTime Function()? clock, Random? random})
    : _clock = clock ?? DateTime.now,
      _random = random ?? Random.secure();

  static const int maxDocuments = 32;
  static const int maxDocumentBytes = 32 * 1024 * 1024;
  static const int maxTotalBytes = 64 * 1024 * 1024;
  static const Duration defaultLifetime = Duration(hours: 24);
  static const Duration maxLifetime = Duration(days: 7);

  final DateTime Function() _clock;
  final Random _random;

  /// Seals [documents] for [recipientIdentity] under the pairing
  /// [sessionKey]. Throws [ArgumentError] on any invalid input; never
  /// produces a partial pack.
  Future<SealedEmergencyPack> seal({
    required List<EmergencyDocument> documents,
    required String senderIdentity,
    required String recipientIdentity,
    required SecretKey sessionKey,
    Duration lifetime = defaultLifetime,
  }) async {
    _validateIdentity(senderIdentity, 'senderIdentity');
    _validateIdentity(recipientIdentity, 'recipientIdentity');
    if (lifetime <= Duration.zero || lifetime > maxLifetime) {
      throw ArgumentError.value(lifetime, 'lifetime');
    }
    if (documents.isEmpty || documents.length > maxDocuments) {
      throw ArgumentError.value(documents.length, 'documents.length');
    }
    final names = <String>{};
    var totalBytes = 0;
    for (final document in documents) {
      _validateDocumentName(document.name);
      if (!names.add(document.name)) {
        throw ArgumentError('Duplicate document name: ${document.name}');
      }
      if (document.bytes.isEmpty ||
          document.bytes.length > maxDocumentBytes) {
        throw ArgumentError('Invalid size for ${document.name}');
      }
      totalBytes += document.bytes.length;
    }
    if (totalBytes > maxTotalBytes) {
      throw ArgumentError('Emergency pack exceeds $maxTotalBytes bytes.');
    }

    final packId = _newPackId();
    final createdAt = _clock().toUtc();
    final manifest = <String, Object?>{
      'packId': packId,
      'senderIdentity': senderIdentity,
      'recipientIdentity': recipientIdentity,
      'documents': [
        for (final document in documents)
          {
            'name': document.name,
            'mimeType': document.mimeType,
            'size': document.bytes.length,
            'sha256Hex': await _sha256Hex(document.bytes),
          },
      ],
    };
    final manifestChunk = await TurboDropPairingCrypto.encryptChunk(
      sessionKey: sessionKey,
      plaintext: utf8.encode(jsonEncode(manifest)),
      transferId: packId,
      chunkIndex: documents.length,
    );
    final documentChunks = <EncryptedTransferChunk>[];
    for (var i = 0; i < documents.length; i++) {
      documentChunks.add(
        await TurboDropPairingCrypto.encryptChunk(
          sessionKey: sessionKey,
          plaintext: documents[i].bytes,
          transferId: packId,
          chunkIndex: i,
        ),
      );
    }
    return SealedEmergencyPack(
      packId: packId,
      senderIdentity: senderIdentity,
      recipientIdentity: recipientIdentity,
      createdAt: createdAt,
      expiresAt: createdAt.add(lifetime),
      manifestChunk: manifestChunk,
      documentChunks: List.unmodifiable(documentChunks),
    );
  }

  /// Opens [pack] on the recipient device. [ownIdentity] must be this
  /// device's trusted identity; a pack addressed to anyone else, expired,
  /// or with any document failing AEAD or SHA-256 verification is rejected
  /// whole with [FormatException]/[SecretBoxAuthenticationError].
  Future<OpenedEmergencyPack> open({
    required SealedEmergencyPack pack,
    required String ownIdentity,
    required SecretKey sessionKey,
  }) async {
    _validateIdentity(ownIdentity, 'ownIdentity');
    if (pack.recipientIdentity != ownIdentity) {
      throw const FormatException('Pack is addressed to another device.');
    }
    if (!_clock().toUtc().isBefore(pack.expiresAt.toUtc())) {
      throw const FormatException('Emergency pack has expired.');
    }
    final manifestBytes = await TurboDropPairingCrypto.decryptChunk(
      sessionKey: sessionKey,
      encrypted: pack.manifestChunk,
      transferId: pack.packId,
      chunkIndex: pack.documentChunks.length,
    );
    final manifest = jsonDecode(utf8.decode(manifestBytes));
    if (manifest is! Map) {
      throw const FormatException('Invalid emergency manifest.');
    }
    final manifestJson = manifest.cast<String, Object?>();
    if (manifestJson['packId'] != pack.packId ||
        manifestJson['senderIdentity'] != pack.senderIdentity ||
        manifestJson['recipientIdentity'] != pack.recipientIdentity) {
      throw const FormatException('Manifest does not match pack envelope.');
    }
    final entries = manifestJson['documents'];
    if (entries is! List || entries.length != pack.documentChunks.length) {
      throw const FormatException('Manifest document count mismatch.');
    }

    final opened = <OpenedEmergencyDocument>[];
    var totalBytes = 0;
    for (var i = 0; i < entries.length; i++) {
      final entry = entries[i];
      if (entry is! Map) {
        throw const FormatException('Invalid manifest entry.');
      }
      final entryJson = entry.cast<String, Object?>();
      final name = _string(entryJson, 'name');
      _validateDocumentName(name);
      final bytes = await TurboDropPairingCrypto.decryptChunk(
        sessionKey: sessionKey,
        encrypted: pack.documentChunks[i],
        transferId: pack.packId,
        chunkIndex: i,
      );
      final sha256Hex = await _sha256Hex(bytes);
      if (bytes.length != _int(entryJson, 'size') ||
          sha256Hex != _string(entryJson, 'sha256Hex')) {
        throw FormatException('Integrity check failed for $name.');
      }
      totalBytes += bytes.length;
      final mimeType = entryJson['mimeType'];
      opened.add(
        OpenedEmergencyDocument(
          name: name,
          bytes: List<int>.unmodifiable(bytes),
          sha256Hex: sha256Hex,
          mimeType: mimeType is String ? mimeType : null,
        ),
      );
    }

    final receipt = await _buildReceipt(
      packId: pack.packId,
      recipientIdentity: ownIdentity,
      manifestSha256Hex: await _sha256Hex(manifestBytes),
      documentCount: opened.length,
      totalBytes: totalBytes,
      sessionKey: sessionKey,
    );
    return OpenedEmergencyPack(
      packId: pack.packId,
      senderIdentity: pack.senderIdentity,
      documents: List.unmodifiable(opened),
      receipt: receipt,
    );
  }

  /// Sender-side check of the receiver's receipt: right pack, right
  /// trusted recipient, and a valid HMAC under the pairing session key.
  Future<bool> verifyReceipt({
    required EmergencyReceipt receipt,
    required String expectedPackId,
    required String expectedRecipientIdentity,
    required SecretKey sessionKey,
  }) async {
    if (receipt.packId != expectedPackId ||
        receipt.recipientIdentity != expectedRecipientIdentity ||
        receipt.documentCount <= 0 ||
        receipt.documentCount > maxDocuments ||
        receipt.totalBytes <= 0 ||
        receipt.totalBytes > maxTotalBytes) {
      return false;
    }
    final expectedMac = await _receiptMac(
      packId: receipt.packId,
      recipientIdentity: receipt.recipientIdentity,
      receivedAt: receipt.receivedAt,
      manifestSha256Hex: receipt.manifestSha256Hex,
      documentCount: receipt.documentCount,
      totalBytes: receipt.totalBytes,
      sessionKey: sessionKey,
    );
    List<int> presentedMac;
    try {
      presentedMac = base64Decode(receipt.macBase64);
    } on FormatException {
      return false;
    }
    return _constantTimeEquals(expectedMac, presentedMac);
  }

  Future<EmergencyReceipt> _buildReceipt({
    required String packId,
    required String recipientIdentity,
    required String manifestSha256Hex,
    required int documentCount,
    required int totalBytes,
    required SecretKey sessionKey,
  }) async {
    final receivedAt = _clock().toUtc();
    final mac = await _receiptMac(
      packId: packId,
      recipientIdentity: recipientIdentity,
      receivedAt: receivedAt,
      manifestSha256Hex: manifestSha256Hex,
      documentCount: documentCount,
      totalBytes: totalBytes,
      sessionKey: sessionKey,
    );
    return EmergencyReceipt(
      packId: packId,
      recipientIdentity: recipientIdentity,
      receivedAt: receivedAt,
      manifestSha256Hex: manifestSha256Hex,
      documentCount: documentCount,
      totalBytes: totalBytes,
      macBase64: base64Encode(mac),
    );
  }

  Future<List<int>> _receiptMac({
    required String packId,
    required String recipientIdentity,
    required DateTime receivedAt,
    required String manifestSha256Hex,
    required int documentCount,
    required int totalBytes,
    required SecretKey sessionKey,
  }) async {
    final payload = utf8.encode(
      'TurboDrop/v1/emergency-receipt/$packId/$recipientIdentity/'
      '${receivedAt.toUtc().toIso8601String()}/$manifestSha256Hex/'
      '$documentCount/$totalBytes',
    );
    final mac = await Hmac.sha256().calculateMac(
      payload,
      secretKey: sessionKey,
    );
    return mac.bytes;
  }

  String _newPackId() {
    final bytes = List<int>.generate(16, (_) => _random.nextInt(256));
    return 'emg-${bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join()}';
  }

  static Future<String> _sha256Hex(List<int> bytes) async {
    final hash = await Sha256().hash(bytes);
    return hash.bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  }

  static bool _constantTimeEquals(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    var diff = 0;
    for (var i = 0; i < a.length; i++) {
      diff |= a[i] ^ b[i];
    }
    return diff == 0;
  }

  static void _validateIdentity(String identity, String field) {
    if (identity.trim().isEmpty || identity.length > 256) {
      throw ArgumentError.value(identity, field);
    }
  }

  static void _validateDocumentName(String name) {
    if (name.trim().isEmpty ||
        name.length > 180 ||
        name.contains('/') ||
        name.contains('\\') ||
        name.contains('\x00') ||
        name == '.' ||
        name == '..') {
      throw ArgumentError.value(name, 'name', 'Unsafe document name.');
    }
  }
}

String _string(Map<String, Object?> json, String key) {
  final value = json[key];
  if (value is! String || value.isEmpty) {
    throw FormatException('Missing or invalid "$key".');
  }
  return value;
}

int _int(Map<String, Object?> json, String key) {
  final value = json[key];
  if (value is! int) {
    throw FormatException('Missing or invalid "$key".');
  }
  return value;
}