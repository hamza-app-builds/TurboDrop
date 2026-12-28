import 'dart:async';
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
    if (_closed || !plan.missingBlocks.contains(index)) return false;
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

/// File-backed receiver assembly for large transfers. Only one accepted
/// block is held in memory at a time; verified blocks are written at their
/// final offsets in an app-owned temporary file. The output is not trusted
/// until [finalizeVerified] recomputes every leaf and the Merkle root.
class FileDeltaAssembly {
  FileDeltaAssembly._({
    required this.manifest,
    required this.plan,
    required this.outputFile,
    required RandomAccessFile handle,
    required Set<int> accepted,
  }) : _handle = handle,
       _accepted = accepted;

  final DeltaManifest manifest;
  final DeltaPlan plan;
  final File outputFile;
  final RandomAccessFile _handle;
  final Set<int> _accepted;
  bool _closed = false;
  final DeltaBlocks _delta = const DeltaBlocks();
  Future<void> _writeTail = Future<void>.value();

  static Future<FileDeltaAssembly> create({
    required DeltaManifest manifest,
    required DeltaPlan plan,
    required File outputFile,
    required Future<List<int>?> Function(int blockIndex) readReusedBlock,
  }) async {
    if (plan.totalBytes != manifest.totalBytes ||
        plan.bytesToSend + plan.bytesSaved != plan.totalBytes) {
      throw ArgumentError('delta plan does not match manifest size');
    }
    final missing = plan.missingBlocks.toSet();
    final reused = plan.reusedBlocks.toSet();
    if (missing.length != plan.missingBlocks.length ||
        reused.length != plan.reusedBlocks.length ||
        missing.intersection(reused).isNotEmpty ||
        missing.union(reused).length != manifest.blockCount ||
        [...missing, ...reused].any(
          (index) => index < 0 || index >= manifest.blockCount,
        )) {
      throw ArgumentError('delta plan has invalid or overlapping block indexes');
    }

    await outputFile.parent.create(recursive: true);
    final handle = await outputFile.open(mode: FileMode.write);
    final accepted = <int>{};
    try {
      await handle.truncate(manifest.totalBytes);
      for (final index in plan.reusedBlocks) {
        final block = await readReusedBlock(index);
        if (block == null ||
            block.length != manifest.blockLength(index) ||
            await const ArchiveIntegrity().leafHashHex(index, block) !=
                manifest.archive.blockHashesHex[index] ||
            await const DeltaBlocks().contentHashHex(block) !=
                manifest.contentHashesHex[index]) {
          throw StateError('reused block $index failed integrity verification');
        }
        await handle.setPosition(index * manifest.blockSize);
        await handle.writeFrom(block);
        accepted.add(index);
      }
      await handle.flush();
    } catch (_) {
      await handle.close();
      if (await outputFile.exists()) await outputFile.delete();
      rethrow;
    }
    await handle.close();
    return FileDeltaAssembly._(
      manifest: manifest,
      plan: plan,
      outputFile: outputFile,
      handle: handle,
      accepted: accepted,
    );
  }

  List<int> get stillMissing => [
        for (final index in plan.missingBlocks)
          if (!_accepted.contains(index)) index,
      ];

  Future<bool> acceptBlock(int index, List<int> bytes) {
    final completer = Completer<bool>();
    _writeTail = _writeTail.then((_) async {
      try {
        completer.complete(await _acceptBlockUnlocked(index, bytes));
      } catch (error, stack) {
        completer.completeError(error, stack);
      }
    });
    return completer.future;
  }

  Future<bool> _acceptBlockUnlocked(int index, List<int> bytes) async {
    if (!plan.missingBlocks.contains(index)) return false;
    if (_accepted.contains(index)) {
      return bytes.length == manifest.blockLength(index) &&
          await _delta.contentHashHex(bytes) == manifest.contentHashesHex[index] &&
          await const ArchiveIntegrity().leafHashHex(index, bytes) ==
              manifest.archive.blockHashesHex[index];
    }
    if (bytes.length != manifest.blockLength(index) ||
        await _delta.contentHashHex(bytes) != manifest.contentHashesHex[index] ||
        await const ArchiveIntegrity().leafHashHex(index, bytes) !=
            manifest.archive.blockHashesHex[index]) {
      return false;
    }
    await _handle.setPosition(index * manifest.blockSize);
    await _handle.writeFrom(bytes);
    await _handle.flush();
    _accepted.add(index);
    return true;
  }

  /// Closes the staging handle when the transfer is cancelled or abandoned.
  Future<void> close() async {
    await _writeTail;
    if (_closed) return;
    await _handle.close();
    _closed = true;
  }

  /// Returns the verified file only after all blocks have arrived and the
  /// streamed manifest exactly matches the sender's position-bound hashes.
  Future<File?> finalizeVerified() async {
    await _writeTail;
    if (stillMissing.isNotEmpty || !await outputFile.exists()) return null;
    if (!_closed) {
      await _handle.flush();
      await _handle.close();
      _closed = true;
    }
    if (await outputFile.length() != manifest.totalBytes) return null;
    final actual = await const DeltaBlocks().buildManifestFromFile(
      file: outputFile,
      fileName: manifest.fileName,
      blockSize: manifest.blockSize,
    );
    if (actual.totalBytes != manifest.totalBytes ||
        actual.blockSize != manifest.blockSize ||
        actual.archive.merkleRootHex != manifest.archive.merkleRootHex ||
        actual.archive.blockHashesHex.length !=
            manifest.archive.blockHashesHex.length) {
      return null;
    }
    for (var i = 0; i < actual.archive.blockCount; i++) {
      if (actual.archive.blockHashesHex[i] !=
          manifest.archive.blockHashesHex[i]) {
        return null;
      }
    }
    return outputFile;
  }
}
