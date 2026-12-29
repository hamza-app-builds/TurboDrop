import 'dart:convert';
import 'dart:typed_data';

/// T4 small-file batching: many small files travel in far fewer HTTP
/// requests instead of the legacy per-file sequence
/// (secure-session + upload-status + upload-chunk + commit-upload).
///
/// Wire frame for one batch request body:
///
///   [4-byte big-endian manifest length][manifest JSON][file bodies...]
///
/// The manifest lists every file in body order with its stable uploadId,
/// name, plaintext size and CRC32, so the receiver can verify, commit and
/// receipt each file independently: one bad file never fails its batch
/// mates, and a retry only resends files that are not yet committed
/// (see the batch-status endpoint in turbo_engine_io.dart).
///
/// Bodies are always AEAD-sealed per file (nonce+mac+ciphertext, AAD
/// bound to uploadId + index) under an X25519 session keyed by batchId —
/// native peers and the browser portal alike (TD-001 fail-closed). The
/// receiver rejects unsealed manifests with HTTP 426; `sealed: false`
/// remains encodable only so tests can pin that rejection.
/// A manifest entry flagged `staged` carries no body: the receiver commits
/// it from its already-staged single chunk (legacy resume interop).
class SmallFileBatchLimits {
  SmallFileBatchLimits._();

  /// Files at or below this size are batch-eligible; larger files keep the
  /// legacy multi-lane chunk path with its per-chunk resume.
  static const int smallFileMaxBytes = 256 * 1024;

  /// Bounds one batch request: at most this many files...
  static const int maxFilesPerBatch = 64;

  /// ...and at most this many plaintext bytes (matches the 4 MiB chunk cap,
  /// so a batch body is never larger than one legacy chunk request by much).
  static const int maxBatchPlainBytes = 4 * 1024 * 1024;

  /// Manifest JSON cap (64 entries with 240-char names fit comfortably).
  static const int maxManifestBytes = 256 * 1024;

  /// AEAD overhead per sealed body: 12-byte nonce + 16-byte tag.
  static const int sealedOverheadBytes = 28;

  /// Hard cap on one batch-upload request body.
  static const int maxBatchBodyBytes =
      4 +
      maxManifestBytes +
      maxBatchPlainBytes +
      maxFilesPerBatch * sealedOverheadBytes;

  /// Files per batch-status request (one request covers a 5000-photo set).
  static const int maxStatusFiles = 8192;

  /// Hard cap on one batch-status request body.
  static const int maxStatusBodyBytes = 2 * 1024 * 1024;

  /// Files per secure session. The per-file AEAD chunk index must stay
  /// within the pairing-crypto bound (0..20479); 8192 also matches the
  /// status page size, so one session == one status request.
  static const int maxFilesPerSession = 8192;

  static bool isSmallFile(int sizeBytes) =>
      sizeBytes >= 0 && sizeBytes <= smallFileMaxBytes;
}

/// One manifest entry: everything the receiver needs to verify and commit
/// a single file out of a batch, independent of its batch mates.
class SmallBatchManifestEntry {
  const SmallBatchManifestEntry({
    required this.index,
    required this.uploadId,
    required this.fileName,
    required this.sizeBytes,
    required this.crc32Hex,
    required this.wireBytes,
    this.staged = false,
  });

  /// Session-wide file index; also the AEAD chunk index for sealed bodies,
  /// which keeps nonce ownership distinct per file inside one session.
  final int index;
  final String uploadId;
  final String fileName;

  /// Plaintext size.
  final int sizeBytes;
  final String crc32Hex;

  /// Body length on the wire: [sizeBytes] plaintext or sizeBytes + 28
  /// sealed. Zero with [staged] set means "commit from staged chunk";
  /// zero without it is a genuine zero-byte plaintext file.
  final int wireBytes;

  /// Commit from the receiver's already-staged single chunk; no body sent.
  final bool staged;

  bool get hasBody => !staged;

  Map<String, dynamic> toJson() => {
    'i': index,
    'id': uploadId,
    'name': fileName,
    'size': sizeBytes,
    'crc': crc32Hex,
    'wire': wireBytes,
    if (staged) 'staged': true,
  };

  static SmallBatchManifestEntry fromJson(
    Map<String, dynamic> json, {
    required bool sealed,
  }) {
    final index = (json['i'] as num?)?.toInt() ?? -1;
    final uploadId = (json['id'] ?? '').toString();
    final fileName = (json['name'] ?? '').toString();
    final sizeBytes = (json['size'] as num?)?.toInt() ?? -1;
    final crc32Hex = (json['crc'] ?? '').toString().toUpperCase();
    final wireBytes = (json['wire'] as num?)?.toInt() ?? -1;
    if (index < 0 || index > 20479) {
      throw const FormatException('Batch entry index out of range.');
    }
    if (!RegExp(r'^[A-Za-z0-9_-]{1,96}$').hasMatch(uploadId)) {
      throw const FormatException('Batch entry uploadId is invalid.');
    }
    if (fileName.isEmpty || fileName.length > 240) {
      throw const FormatException('Batch entry file name is invalid.');
    }
    if (!SmallFileBatchLimits.isSmallFile(sizeBytes)) {
      throw const FormatException('Batch entry size is not batch-eligible.');
    }
    if (!RegExp(r'^[0-9A-F]{8}$').hasMatch(crc32Hex)) {
      throw const FormatException('Batch entry CRC32 is invalid.');
    }
    final staged = json['staged'] == true;
    final expectedWire = staged
        ? 0
        : sizeBytes + (sealed ? SmallFileBatchLimits.sealedOverheadBytes : 0);
    if (wireBytes != expectedWire) {
      throw const FormatException('Batch entry wire size mismatch.');
    }
    return SmallBatchManifestEntry(
      index: index,
      uploadId: uploadId,
      fileName: fileName,
      sizeBytes: sizeBytes,
      crc32Hex: crc32Hex,
      wireBytes: wireBytes,
      staged: staged,
    );
  }
}

/// A decoded batch frame: manifest metadata plus each entry's body slice
/// (empty for staged-commit entries), in manifest order.
class DecodedSmallBatch {
  const DecodedSmallBatch({
    required this.batchId,
    required this.senderName,
    required this.vaultToVault,
    required this.sealed,
    required this.entries,
    required this.bodies,
    required this.manifestBytes,
  });

  final String batchId;
  final String senderName;
  final bool vaultToVault;
  final bool sealed;
  final List<SmallBatchManifestEntry> entries;
  final List<Uint8List> bodies;

  /// Exact manifest bytes as received, for the transcript-proof hash check.
  final Uint8List manifestBytes;
}

/// Groups [plainSizes] (in order) into batches bounded by file count and
/// total plaintext bytes. Returns index groups; order is preserved.
/// A size above the batch byte cap still forms a single-file group so the
/// caller can route it to the legacy path instead of dropping it.
List<List<int>> planSmallFileBatches(
  List<int> plainSizes, {
  int maxFiles = SmallFileBatchLimits.maxFilesPerBatch,
  int maxPlainBytes = SmallFileBatchLimits.maxBatchPlainBytes,
}) {
  final batches = <List<int>>[];
  var current = <int>[];
  var currentBytes = 0;
  for (var i = 0; i < plainSizes.length; i++) {
    final size = plainSizes[i];
    final wouldOverflow =
        current.isNotEmpty &&
        (current.length >= maxFiles || currentBytes + size > maxPlainBytes);
    if (wouldOverflow) {
      batches.add(current);
      current = <int>[];
      currentBytes = 0;
    }
    current.add(i);
    currentBytes += size;
  }
  if (current.isNotEmpty) batches.add(current);
  return batches;
}

/// Builds the manifest JSON bytes for one batch.
Uint8List encodeSmallBatchManifest({
  required String batchId,
  required String senderName,
  required bool vaultToVault,
  required bool sealed,
  required List<SmallBatchManifestEntry> entries,
}) {
  final manifest = jsonEncode({
    'v': 1,
    'batchId': batchId,
    'senderName': senderName,
    'vaultToVault': vaultToVault,
    'sealed': sealed,
    'files': entries.map((e) => e.toJson()).toList(),
  });
  final bytes = Uint8List.fromList(utf8.encode(manifest));
  if (bytes.length > SmallFileBatchLimits.maxManifestBytes) {
    throw const FormatException('Batch manifest exceeds the size cap.');
  }
  return bytes;
}

/// Frames [manifestBytes] + [bodies] into one request body. Bodies must
/// match the manifest entries' wire sizes, in order.
Uint8List encodeSmallBatchFrame(
  Uint8List manifestBytes,
  List<List<int>> bodies,
) {
  final builder = BytesBuilder(copy: false);
  final header = ByteData(4)..setUint32(0, manifestBytes.length, Endian.big);
  builder.add(header.buffer.asUint8List());
  builder.add(manifestBytes);
  for (final body in bodies) {
    builder.add(body);
  }
  final frame = builder.takeBytes();
  if (frame.length > SmallFileBatchLimits.maxBatchBodyBytes) {
    throw const FormatException('Batch body exceeds the size cap.');
  }
  return frame;
}

/// Strictly decodes and validates one batch frame. Throws [FormatException]
/// on any structural problem; per-file content problems (CRC, AEAD) are the
/// receiver's per-entry concern, not framing errors.
DecodedSmallBatch decodeSmallBatchFrame(Uint8List frame) {
  if (frame.length < 4 ||
      frame.length > SmallFileBatchLimits.maxBatchBodyBytes) {
    throw const FormatException('Batch frame length is out of range.');
  }
  final manifestLength = ByteData.sublistView(
    frame,
    0,
    4,
  ).getUint32(0, Endian.big);
  if (manifestLength < 2 ||
      manifestLength > SmallFileBatchLimits.maxManifestBytes ||
      4 + manifestLength > frame.length) {
    throw const FormatException('Batch manifest length is invalid.');
  }
  final manifestBytes = Uint8List.sublistView(frame, 4, 4 + manifestLength);
  final decoded = jsonDecode(utf8.decode(manifestBytes));
  if (decoded is! Map<String, dynamic> || decoded['v'] != 1) {
    throw const FormatException('Unsupported batch manifest version.');
  }
  final batchId = (decoded['batchId'] ?? '').toString();
  if (!RegExp(r'^[A-Za-z0-9_-]{1,96}$').hasMatch(batchId)) {
    throw const FormatException('Batch id is invalid.');
  }
  final sealed = decoded['sealed'] == true;
  final rawFiles = decoded['files'];
  if (rawFiles is! List ||
      rawFiles.isEmpty ||
      rawFiles.length > SmallFileBatchLimits.maxFilesPerBatch) {
    throw const FormatException('Batch file count is out of range.');
  }
  final entries = <SmallBatchManifestEntry>[];
  final seenIds = <String>{};
  final seenIndices = <int>{};
  var plainTotal = 0;
  var wireTotal = 0;
  for (final raw in rawFiles) {
    if (raw is! Map<String, dynamic>) {
      throw const FormatException('Batch entry is not an object.');
    }
    final entry = SmallBatchManifestEntry.fromJson(raw, sealed: sealed);
    if (!seenIds.add(entry.uploadId) || !seenIndices.add(entry.index)) {
      throw const FormatException('Duplicate batch entry id or index.');
    }
    plainTotal += entry.sizeBytes;
    wireTotal += entry.wireBytes;
    entries.add(entry);
  }
  if (plainTotal > SmallFileBatchLimits.maxBatchPlainBytes) {
    throw const FormatException('Batch plaintext exceeds the size cap.');
  }
  if (4 + manifestLength + wireTotal != frame.length) {
    throw const FormatException('Batch bodies do not match the manifest.');
  }
  final bodies = <Uint8List>[];
  var offset = 4 + manifestLength;
  for (final entry in entries) {
    bodies.add(Uint8List.sublistView(frame, offset, offset + entry.wireBytes));
    offset += entry.wireBytes;
  }
  return DecodedSmallBatch(
    batchId: batchId,
    senderName: (decoded['senderName'] ?? 'Nearby Device').toString(),
    vaultToVault: decoded['vaultToVault'] == true,
    sealed: sealed,
    entries: entries,
    bodies: bodies,
    manifestBytes: manifestBytes,
  );
}
