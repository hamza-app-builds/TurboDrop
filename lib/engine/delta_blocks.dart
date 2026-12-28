import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';

import 'archive_integrity.dart';

/// Point 9 — block delta: send only the blocks the receiver lacks.
///
/// Pure protocol unit. The sender publishes a [DeltaManifest] (per-block
/// *content* hashes, position-independent so a block the receiver holds
/// from another file or another offset still counts). The receiver answers
/// with a [ReceiverInventory] of content hashes it already stores; the
/// resulting [DeltaPlan] lists exactly the missing blocks — a second
/// transfer of a mostly-unchanged file moves seconds, not gigabytes.
///
/// Honesty limits: matching is by fixed-size blocks, so an insertion near
/// the start shifts every later block and defeats reuse (rolling-checksum
/// chunking is a later upgrade, not claimed here). Every received block is
/// hash-verified before acceptance and the assembled file must still pass
/// the Merkle root of point 31 before anyone may commit it.
class DeltaManifest {
  DeltaManifest({
    required this.archive,
    required List<String> contentHashesHex,
  }) : contentHashesHex = List<String>.unmodifiable(contentHashesHex) {
    if (contentHashesHex.length != archive.blockCount) {
      throw ArgumentError('content hash count must equal block count');
    }
  }

  /// Point-31 manifest: position-bound leaf hashes + Merkle root.
  final ArchiveManifest archive;

  /// SHA-256 of each block's bytes only — the delta matching key.
  final List<String> contentHashesHex;

  String get fileName => archive.fileName;
  int get totalBytes => archive.totalBytes;
  int get blockSize => archive.blockSize;
  int get blockCount => archive.blockCount;
  int blockLength(int index) => archive.blockLength(index);

  Map<String, Object?> toJson() => {
    'version': 1,
    'archive': archive.toJson(),
    'contentHashesHex': contentHashesHex,
  };

  factory DeltaManifest.fromJson(Map<String, Object?> json) {
    if (json['version'] != 1) {
      throw const FormatException('unsupported delta manifest version');
    }
    final archiveJson = json['archive'];
    final hashes = json['contentHashesHex'];
    if (archiveJson is! Map || hashes is! List) {
      throw const FormatException('malformed delta manifest');
    }
    final contentHashes = <String>[];
    for (final h in hashes) {
      if (h is! String || !_isHex64(h)) {
        throw const FormatException('malformed content hash');
      }
      contentHashes.add(h.toLowerCase());
    }
    return DeltaManifest(
      archive: ArchiveManifest.fromJson(
        archiveJson.map((k, v) => MapEntry(k.toString(), v)),
      ),
      contentHashesHex: contentHashes,
    );
  }

  static bool _isHex64(String s) =>
      s.length == 64 && RegExp(r'^[0-9a-fA-F]+$').hasMatch(s);
}

/// Content hashes the receiver already stores, at one block size.
/// Inventories at a different block size simply never match — the plan
/// then sends everything rather than guessing.
class ReceiverInventory {
  ReceiverInventory({required this.blockSize, required Set<String> hashes})
    : hashes = Set<String>.unmodifiable(hashes.map((h) => h.toLowerCase()));

  final int blockSize;
  final Set<String> hashes;

  bool holds(String contentHashHex) =>
      hashes.contains(contentHashHex.toLowerCase());

  Map<String, Object?> toJson() => {
    'version': 1,
    'blockSize': blockSize,
    'hashes': hashes.toList()..sort(),
  };

  factory ReceiverInventory.fromJson(Map<String, Object?> json) {
    if (json['version'] != 1) {
      throw const FormatException('unsupported inventory version');
    }
    final blockSize = json['blockSize'];
    final hashes = json['hashes'];
    if (blockSize is! int || blockSize <= 0 || hashes is! List) {
      throw const FormatException('malformed inventory');
    }
    final parsed = <String>{};
    for (final h in hashes) {
      if (h is! String || !DeltaManifest._isHex64(h)) {
        throw const FormatException('malformed inventory hash');
      }
      parsed.add(h.toLowerCase());
    }
    return ReceiverInventory(blockSize: blockSize, hashes: parsed);
  }
}

/// The exact set of blocks that must cross the wire — nothing else.
class DeltaPlan {
  const DeltaPlan({
    required this.missingBlocks,
    required this.reusedBlocks,
    required this.bytesToSend,
    required this.bytesSaved,
    required this.totalBytes,
  });

  final List<int> missingBlocks;
  final List<int> reusedBlocks;
  final int bytesToSend;
  final int bytesSaved;
  final int totalBytes;

  bool get isCompleteAlready => missingBlocks.isEmpty;

  /// Fraction of the file avoided, 0..1. An empty file saves nothing.
  double get savedRatio => totalBytes == 0 ? 0 : bytesSaved / totalBytes;

  String get arabicSummary => isCompleteAlready
      ? 'الملف موجود كاملًا عند المستقبل؛ لن يُرسل أي بايت'
      : 'سيُرسل ${missingBlocks.length} كتلة فقط '
            '($bytesToSend بايت) ويُعاد استخدام '
            '${reusedBlocks.length} كتلة موجودة';
}

class DeltaBlocks {
  const DeltaBlocks({this.integrity = const ArchiveIntegrity()});

  final ArchiveIntegrity integrity;

  Future<DeltaManifest> buildManifest({
    required String fileName,
    required List<int> bytes,
    int blockSize = ArchiveIntegrity.defaultBlockSize,
  }) async {
    final archive = await integrity.buildManifest(
      fileName: fileName,
      bytes: bytes,
      blockSize: blockSize,
    );
    final blocks = integrity.splitBlocks(bytes, blockSize);
    final contentHashes = <String>[];
    for (final block in blocks) {
      contentHashes.add(await contentHashHex(block));
    }
    return DeltaManifest(archive: archive, contentHashesHex: contentHashes);
  }

  /// File-backed manifest builder. Reads and hashes one block at a time;
  /// memory use is bounded by blockSize plus the O(block count) hash list.
  Future<DeltaManifest> buildManifestFromFile({
    required File file,
    required String fileName,
    int blockSize = ArchiveIntegrity.defaultBlockSize,
  }) async {
    final archive = await integrity.buildManifestFromFile(
      file: file,
      fileName: fileName,
      blockSize: blockSize,
    );
    final handle = await file.open(mode: FileMode.read);
    final hashes = <String>[];
    try {
      for (var index = 0; index < archive.blockCount; index++) {
        final block = await handle.read(archive.blockLength(index));
        if (block.length != archive.blockLength(index) ||
            await integrity.leafHashHex(index, block) !=
                archive.blockHashesHex[index]) {
          throw FileSystemException(
            'source file changed between manifest passes',
            file.path,
          );
        }
        hashes.add(await contentHashHex(block));
      }
      if ((await handle.read(1)).isNotEmpty) {
        throw FileSystemException('source file grew while hashing', file.path);
      }
    } finally {
      await handle.close();
    }
    return DeltaManifest(archive: archive, contentHashesHex: hashes);
  }

  Future<String> contentHashHex(List<int> block) async {
    final hash = await Sha256().hash(block);
    return hash.bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  }

  /// Inventory from any files the receiver already holds, split at the
  /// manifest's block size. Hashes only — file names never leave the device.
  Future<ReceiverInventory> inventoryOf(
    Iterable<List<int>> heldFiles, {
    required int blockSize,
  }) async {
    final hashes = <String>{};
    for (final file in heldFiles) {
      for (final block in integrity.splitBlocks(file, blockSize)) {
        hashes.add(await contentHashHex(block));
      }
    }
    return ReceiverInventory(blockSize: blockSize, hashes: hashes);
  }

  DeltaPlan plan(DeltaManifest manifest, ReceiverInventory inventory) {
    final missing = <int>[];
    final reused = <int>[];
    var bytesToSend = 0;
    var bytesSaved = 0;
    final sameBlockSize = inventory.blockSize == manifest.blockSize;
    for (var i = 0; i < manifest.blockCount; i++) {
      final length = manifest.blockLength(i);
      if (sameBlockSize && inventory.holds(manifest.contentHashesHex[i])) {
        reused.add(i);
        bytesSaved += length;
      } else {
        missing.add(i);
        bytesToSend += length;
      }
    }
    return DeltaPlan(
      missingBlocks: List<int>.unmodifiable(missing),
      reusedBlocks: List<int>.unmodifiable(reused),
      bytesToSend: bytesToSend,
      bytesSaved: bytesSaved,
      totalBytes: manifest.totalBytes,
    );
  }
}

/// Receiver-side assembly: reused blocks come from local storage, missing
/// blocks arrive over the wire and are verified before acceptance. The
/// file is only [isComplete] when every block is present and the Merkle
/// root matches — a corrupted or substituted block can never slip in.
class DeltaAssembly {
  DeltaAssembly({
    required this.manifest,
    required this.plan,
    required Map<int, List<int>> reusedBlockBytes,
  }) : _blocks = Map<int, List<int>>.of(reusedBlockBytes) {
    for (final i in plan.reusedBlocks) {
      final block = _blocks[i];
      if (block == null || block.length != manifest.blockLength(i)) {
        throw ArgumentError('reused block $i missing or wrong length');
      }
    }
    _blocks.removeWhere((i, _) => !plan.reusedBlocks.contains(i));
  }

  final DeltaManifest manifest;
  final DeltaPlan plan;
  final Map<int, List<int>> _blocks;
  final DeltaBlocks _delta = const DeltaBlocks();

  List<int> get stillMissing => [
    for (final i in plan.missingBlocks)
      if (!_blocks.containsKey(i)) i,
  ];

  /// Accepts one wire block. Returns false — and stores nothing — when the
  /// index was not requested, the length is wrong, or the content hash
  /// does not match the manifest. Re-delivering an accepted block is a
  /// harmless no-op returning true.
  Future<bool> acceptBlock(int index, List<int> bytes) async {
    if (!plan.missingBlocks.contains(index)) return false;
    if (bytes.length != manifest.blockLength(index)) return false;
    if (await _delta.contentHashHex(bytes) !=
        manifest.contentHashesHex[index]) {
      return false;
    }
    _blocks[index] = List<int>.of(bytes);
    return true;
  }

  /// Assembled bytes, or null while anything is missing or the Merkle
  /// root does not match. Never returns a partially trusted file.
  Future<List<int>?> assembleVerified() async {
    if (stillMissing.isNotEmpty) return null;
    final verification = await const ArchiveIntegrity().verifyReceived(
      manifest: manifest.archive,
      received: _blocks,
    );
    if (!verification.isComplete) return null;
    return const ArchiveIntegrity().reassemble(
      manifest: manifest.archive,
      received: _blocks,
      verification: verification,
    );
  }

  String get arabicStatus => stillMissing.isEmpty
      ? 'اكتملت كل الكتل؛ جارٍ التحقق النهائي من البصمة'
      : 'متبقي ${stillMissing.length} كتلة من '
            '${plan.missingBlocks.length} مطلوبة';
}

/// Wire encoding helpers: inventory and missing-block request as compact
/// JSON strings the transport can carry without file names or content.
String encodeInventory(ReceiverInventory inventory) =>
    jsonEncode(inventory.toJson());

ReceiverInventory decodeInventory(String wire) => ReceiverInventory.fromJson(
  (jsonDecode(wire) as Map).map((k, v) => MapEntry(k.toString(), v)),
);

String encodeMissingRequest(DeltaPlan plan) =>
    jsonEncode({'version': 1, 'missingBlocks': plan.missingBlocks});

List<int> decodeMissingRequest(String wire, {required int blockCount}) {
  final json = jsonDecode(wire);
  if (json is! Map || json['version'] != 1) {
    throw const FormatException('unsupported missing request');
  }
  final missing = json['missingBlocks'];
  if (missing is! List) {
    throw const FormatException('malformed missing request');
  }
  final result = <int>[];
  for (final i in missing) {
    if (i is! int || i < 0 || i >= blockCount) {
      throw const FormatException('missing block index out of range');
    }
    result.add(i);
  }
  return result;
}