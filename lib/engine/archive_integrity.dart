import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';

/// Point 31 — archive integrity: Merkle block protection, repair of damaged
/// blocks only, and atomic commit.
///
/// This is a pure protocol unit. It never writes files itself; the platform
/// layer supplies an [ArchiveTempSink] (temp file + fsync + rename) and an
/// archive-structure check (ZIP/7z/RAR/... parse) and this unit decides
/// what may be committed. The original file is never replaced until every
/// block verifies against the Merkle root and the archive structure parses.
class ArchiveManifest {
  ArchiveManifest({
    required this.fileName,
    required this.totalBytes,
    required this.blockSize,
    required List<String> blockHashesHex,
    required this.merkleRootHex,
  }) : blockHashesHex = List<String>.unmodifiable(blockHashesHex);

  final String fileName;
  final int totalBytes;
  final int blockSize;
  final List<String> blockHashesHex;
  final String merkleRootHex;

  int get blockCount => blockHashesHex.length;

  int blockLength(int index) {
    if (index < 0 || index >= blockCount) {
      throw RangeError.index(index, blockHashesHex, 'index');
    }
    final remaining = totalBytes - index * blockSize;
    return remaining < blockSize ? remaining : blockSize;
  }

  Map<String, Object?> toJson() => {
    'version': 1,
    'fileName': fileName,
    'totalBytes': totalBytes,
    'blockSize': blockSize,
    'blockHashesHex': blockHashesHex,
    'merkleRootHex': merkleRootHex,
  };

  factory ArchiveManifest.fromJson(Map<String, Object?> json) {
    if (json['version'] != 1) {
      throw const FormatException('unsupported archive manifest version');
    }
    final name = json['fileName'];
    final total = json['totalBytes'];
    final blockSize = json['blockSize'];
    final hashes = json['blockHashesHex'];
    final root = json['merkleRootHex'];
    if (name is! String ||
        name.isEmpty ||
        name.contains('/') ||
        name.contains(r'\') ||
        total is! int ||
        total < 0 ||
        blockSize is! int ||
        blockSize <= 0 ||
        hashes is! List ||
        root is! String) {
      throw const FormatException('invalid archive manifest');
    }
    final parsed = <String>[];
    for (final h in hashes) {
      if (h is! String || !_isHex64(h)) {
        throw const FormatException('invalid block hash in manifest');
      }
      parsed.add(h.toLowerCase());
    }
    if (!_isHex64(root)) {
      throw const FormatException('invalid merkle root in manifest');
    }
    final expectedBlocks =
        total == 0 ? 0 : ((total + blockSize - 1) ~/ blockSize);
    if (parsed.length != expectedBlocks) {
      throw const FormatException('block count does not match total size');
    }
    return ArchiveManifest(
      fileName: name,
      totalBytes: total,
      blockSize: blockSize,
      blockHashesHex: parsed,
      merkleRootHex: root.toLowerCase(),
    );
  }

  static bool _isHex64(String s) =>
      s.length == 64 && RegExp(r'^[0-9a-fA-F]+$').hasMatch(s);
}

/// One step of a Merkle inclusion proof for a single block.
class MerkleProofStep {
  const MerkleProofStep({
    required this.siblingHex,
    required this.siblingIsLeft,
  });

  final String siblingHex;
  final bool siblingIsLeft;
}

class ArchiveVerification {
  const ArchiveVerification({
    required this.validBlocks,
    required this.damagedBlocks,
    required this.missingBlocks,
    required this.rootMatches,
  });

  final List<int> validBlocks;

  /// Present but hash/length wrong: re-request exactly these.
  final List<int> damagedBlocks;

  /// Not received yet: request exactly these.
  final List<int> missingBlocks;

  /// True only when every block is present and valid and the recomputed
  /// root equals the manifest root.
  final bool rootMatches;

  bool get isComplete =>
      damagedBlocks.isEmpty && missingBlocks.isEmpty && rootMatches;

  /// The only blocks a repair round may ask for — never the whole file.
  List<int> get repairRequest => [...damagedBlocks, ...missingBlocks]..sort();

  String get arabicSummary => isComplete
      ? 'الأرشيف سليم بالكامل وجاهز للاعتماد'
      : 'يوجد ${damagedBlocks.length} كتلة تالفة و'
            '${missingBlocks.length} كتلة ناقصة؛ سيُطلب إصلاحها فقط';
}

class ArchiveIntegrity {
  const ArchiveIntegrity();

  static const int defaultBlockSize = 256 * 1024;
  static const int maxBlockSize = 4 * 1024 * 1024;
  static const int maxBlocks = 1024 * 1024;

  Future<ArchiveManifest> buildManifest({
    required String fileName,
    required List<int> bytes,
    int blockSize = defaultBlockSize,
  }) async {
    if (fileName.isEmpty ||
        fileName.contains('/') ||
        fileName.contains(r'\')) {
      throw ArgumentError.value(fileName, 'fileName', 'plain file name only');
    }
    if (blockSize <= 0 || blockSize > maxBlockSize) {
      throw ArgumentError.value(blockSize, 'blockSize', 'out of range');
    }
    final blocks = splitBlocks(bytes, blockSize);
    if (blocks.length > maxBlocks) {
      throw ArgumentError('archive has too many blocks');
    }
    final hashes = <String>[];
    for (var i = 0; i < blocks.length; i++) {
      hashes.add(await leafHashHex(i, blocks[i]));
    }
    return ArchiveManifest(
      fileName: fileName,
      totalBytes: bytes.length,
      blockSize: blockSize,
      blockHashesHex: hashes,
      merkleRootHex: await merkleRootHex(hashes),
    );
  }

  /// Builds the same position-bound Merkle manifest while keeping only one
  /// block in memory. The returned manifest stores hashes (O(block count)),
  /// not file contents. The caller can reopen/seek the source for each send.
  Future<ArchiveManifest> buildManifestFromFile({
    required File file,
    required String fileName,
    int blockSize = defaultBlockSize,
  }) async {
    if (fileName.isEmpty ||
        fileName.contains('/') ||
        fileName.contains(String.fromCharCode(92))) {
      throw ArgumentError.value(fileName, 'fileName', 'plain file name only');
    }
    if (blockSize <= 0 || blockSize > maxBlockSize) {
      throw ArgumentError.value(blockSize, 'blockSize', 'out of range');
    }
    final length = await file.length();
    if (length < 0) throw StateError('negative file length');
    final count = length == 0 ? 0 : ((length + blockSize - 1) ~/ blockSize);
    if (count > maxBlocks) throw ArgumentError('archive has too many blocks');
    final hashes = <String>[];
    final handle = await file.open(mode: FileMode.read);
    try {
      for (var index = 0; index < count; index++) {
        final block = await handle.read(blockSize);
        final expected = index + 1 == count
            ? length - index * blockSize
            : blockSize;
        if (block.length != expected) {
          throw FileSystemException('source file changed while hashing', file.path);
        }
        hashes.add(await leafHashHex(index, block));
      }
      final extra = await handle.read(1);
      if (extra.isNotEmpty) {
        throw FileSystemException('source file grew while hashing', file.path);
      }
    } finally {
      await handle.close();
    }
    return ArchiveManifest(
      fileName: fileName,
      totalBytes: length,
      blockSize: blockSize,
      blockHashesHex: hashes,
      merkleRootHex: await merkleRootHex(hashes),
    );
  }

  List<List<int>> splitBlocks(List<int> bytes, int blockSize) {
    if (blockSize <= 0) {
      throw ArgumentError.value(blockSize, 'blockSize', 'must be positive');
    }
    final blocks = <List<int>>[];
    for (var start = 0; start < bytes.length; start += blockSize) {
      final end =
          start + blockSize > bytes.length ? bytes.length : start + blockSize;
      blocks.add(bytes.sublist(start, end));
    }
    return blocks;
  }

  /// Leaf hash binds position and length, so a valid block replayed at the
  /// wrong offset (or truncated/extended) never verifies.
  Future<String> leafHashHex(int index, List<int> block) async {
    final header = <int>[0x00, ..._uint64(index), ..._uint64(block.length)];
    return _sha256Hex([...header, ...block]);
  }

  Future<String> merkleRootHex(List<String> leafHashesHex) async {
    if (leafHashesHex.isEmpty) {
      return _sha256Hex(const [0x02]);
    }
    var level = leafHashesHex.map(_hexToBytes).toList();
    while (level.length > 1) {
      final next = <List<int>>[];
      for (var i = 0; i < level.length; i += 2) {
        final left = level[i];
        final right = i + 1 < level.length ? level[i + 1] : left;
        next.add(await _nodeHash(left, right));
      }
      level = next;
    }
    return _bytesToHex(level.single);
  }

  Future<List<MerkleProofStep>> proofFor(
    ArchiveManifest manifest,
    int index,
  ) async {
    if (index < 0 || index >= manifest.blockCount) {
      throw RangeError.index(index, manifest.blockHashesHex, 'index');
    }
    var level = manifest.blockHashesHex.map(_hexToBytes).toList();
    var position = index;
    final proof = <MerkleProofStep>[];
    while (level.length > 1) {
      final isRight = position.isOdd;
      final siblingIndex = isRight ? position - 1 : position + 1;
      final sibling =
          siblingIndex < level.length ? level[siblingIndex] : level[position];
      proof.add(
        MerkleProofStep(
          siblingHex: _bytesToHex(sibling),
          siblingIsLeft: isRight,
        ),
      );
      final next = <List<int>>[];
      for (var i = 0; i < level.length; i += 2) {
        final left = level[i];
        final right = i + 1 < level.length ? level[i + 1] : left;
        next.add(await _nodeHash(left, right));
      }
      level = next;
      position ~/= 2;
    }
    return proof;
  }

  Future<bool> verifyBlockProof({
    required ArchiveManifest manifest,
    required int index,
    required List<int> block,
    required List<MerkleProofStep> proof,
  }) async {
    if (index < 0 || index >= manifest.blockCount) return false;
    if (block.length != manifest.blockLength(index)) return false;
    var current = _hexToBytes(await leafHashHex(index, block));
    for (final step in proof) {
      final sibling = _hexToBytes(step.siblingHex);
      current = step.siblingIsLeft
          ? await _nodeHash(sibling, current)
          : await _nodeHash(current, sibling);
    }
    return _bytesToHex(current) == manifest.merkleRootHex;
  }

  /// Verifies whatever blocks have arrived so far. [received] maps block
  /// index to bytes; absent indexes are missing, wrong bytes are damaged.
  Future<ArchiveVerification> verifyReceived({
    required ArchiveManifest manifest,
    required Map<int, List<int>> received,
  }) async {
    final valid = <int>[];
    final damaged = <int>[];
    final missing = <int>[];
    for (var i = 0; i < manifest.blockCount; i++) {
      final block = received[i];
      if (block == null) {
        missing.add(i);
      } else if (block.length != manifest.blockLength(i) ||
          await leafHashHex(i, block) != manifest.blockHashesHex[i]) {
        damaged.add(i);
      } else {
        valid.add(i);
      }
    }
    var rootMatches = false;
    if (damaged.isEmpty && missing.isEmpty) {
      rootMatches =
          await merkleRootHex(manifest.blockHashesHex) ==
          manifest.merkleRootHex;
    }
    if (manifest.blockCount == 0) {
      rootMatches =
          await merkleRootHex(const []) == manifest.merkleRootHex;
    }
    return ArchiveVerification(
      validBlocks: valid,
      damagedBlocks: damaged,
      missingBlocks: missing,
      rootMatches: rootMatches,
    );
  }

  /// Applies one repair round. Only blocks named in the previous
  /// [ArchiveVerification.repairRequest] are accepted, each is hash-checked
  /// before it replaces anything, and a bad repair block changes nothing.
  /// Returns the merged block map plus the fresh verification.
  Future<({Map<int, List<int>> blocks, ArchiveVerification verification})>
  applyRepair({
    required ArchiveManifest manifest,
    required Map<int, List<int>> received,
    required Map<int, List<int>> repairBlocks,
  }) async {
    final before = await verifyReceived(
      manifest: manifest,
      received: received,
    );
    final wanted = before.repairRequest.toSet();
    final merged = Map<int, List<int>>.from(received);
    for (final entry in repairBlocks.entries) {
      final i = entry.key;
      if (!wanted.contains(i)) continue;
      if (entry.value.length != manifest.blockLength(i)) continue;
      if (await leafHashHex(i, entry.value) != manifest.blockHashesHex[i]) {
        continue;
      }
      merged[i] = entry.value;
    }
    final after = await verifyReceived(manifest: manifest, received: merged);
    return (blocks: merged, verification: after);
  }

  /// Reassembles the archive only when verification is complete; otherwise
  /// throws instead of handing back a corrupt file.
  List<int> reassemble({
    required ArchiveManifest manifest,
    required Map<int, List<int>> received,
    required ArchiveVerification verification,
  }) {
    if (!verification.isComplete) {
      throw StateError(
        'archive is not complete: ${verification.arabicSummary}',
      );
    }
    final out = <int>[];
    for (var i = 0; i < manifest.blockCount; i++) {
      out.addAll(received[i]!);
    }
    if (out.length != manifest.totalBytes) {
      throw StateError('reassembled size does not match manifest');
    }
    return out;
  }

  Future<List<int>> _nodeHash(List<int> left, List<int> right) async {
    final hash = await Sha256().hash([0x01, ...left, ...right]);
    return hash.bytes;
  }

  Future<String> _sha256Hex(List<int> bytes) async {
    final hash = await Sha256().hash(bytes);
    return _bytesToHex(hash.bytes);
  }

  static List<int> _uint64(int value) {
    final out = List<int>.filled(8, 0);
    var v = value;
    for (var i = 7; i >= 0; i--) {
      out[i] = v & 0xff;
      v >>= 8;
    }
    return out;
  }

  static String _bytesToHex(List<int> bytes) =>
      bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

  static List<int> _hexToBytes(String hex) {
    if (hex.length.isOdd) throw const FormatException('odd hex length');
    final out = <int>[];
    for (var i = 0; i < hex.length; i += 2) {
      out.add(int.parse(hex.substring(i, i + 2), radix: 16));
    }
    return out;
  }
}

/// Platform sink for the atomic commit. Implementations write to a temp
/// file beside the destination, fsync it, then rename over the destination
/// (atomic on the same filesystem). [discardTemp] removes the temp file and
/// must never touch the destination.
abstract interface class ArchiveTempSink {
  Future<void> writeTemp(List<int> bytes);
  Future<void> syncTemp();
  Future<void> renameTempOverDestination();
  Future<void> discardTemp();
}

class ArchiveCommitResult {
  const ArchiveCommitResult({
    required this.committed,
    required this.arabicReport,
  });

  final bool committed;
  final String arabicReport;
}

/// Coordinates the only safe order: verify blocks -> check archive
/// structure -> write temp -> fsync -> rename. Any failure before the
/// rename discards the temp file and leaves the original untouched.
class ArchiveAtomicCommitter {
  const ArchiveAtomicCommitter({this.integrity = const ArchiveIntegrity()});

  final ArchiveIntegrity integrity;

  Future<ArchiveCommitResult> commit({
    required ArchiveManifest manifest,
    required Map<int, List<int>> received,
    required ArchiveTempSink sink,

    /// Parses the reassembled archive (ZIP/7z/RAR/...) before commit.
    /// Returning false blocks the commit even if every hash matches, so a
    /// structurally broken archive never replaces a good original.
    required Future<bool> Function(List<int> bytes) structureCheck,
  }) async {
    final verification = await integrity.verifyReceived(
      manifest: manifest,
      received: received,
    );
    if (!verification.isComplete) {
      return ArchiveCommitResult(
        committed: false,
        arabicReport:
            'لم يُستبدل الأصل: ${verification.arabicSummary}',
      );
    }
    final bytes = integrity.reassemble(
      manifest: manifest,
      received: received,
      verification: verification,
    );
    if (!await structureCheck(bytes)) {
      return const ArchiveCommitResult(
        committed: false,
        arabicReport:
            'لم يُستبدل الأصل: بنية الأرشيف غير سليمة رغم سلامة البصمات',
      );
    }
    try {
      await sink.writeTemp(bytes);
      await sink.syncTemp();
      await sink.renameTempOverDestination();
    } catch (_) {
      await sink.discardTemp();
      return const ArchiveCommitResult(
        committed: false,
        arabicReport:
            'لم يُستبدل الأصل: فشلت الكتابة الذرية وحُذف الملف المؤقت',
      );
    }
    return const ArchiveCommitResult(
      committed: true,
      arabicReport: 'تم اعتماد الأرشيف بعد التحقق الكامل والكتابة الذرية',
    );
  }
}

/// Keeps the manifest itself honest: a manifest whose root does not match
/// its own block hashes is rejected before any block is trusted.
Future<bool> manifestIsSelfConsistent(ArchiveManifest manifest) async {
  const integrity = ArchiveIntegrity();
  return await integrity.merkleRootHex(manifest.blockHashesHex) ==
      manifest.merkleRootHex;
}

/// Encodes a manifest for the wire with a strict decoder counterpart.
String encodeArchiveManifest(ArchiveManifest manifest) =>
    jsonEncode(manifest.toJson());

ArchiveManifest decodeArchiveManifest(String wire) {
  final decoded = jsonDecode(wire);
  if (decoded is! Map) {
    throw const FormatException('archive manifest must be an object');
  }
  return ArchiveManifest.fromJson(decoded.cast<String, Object?>());
}