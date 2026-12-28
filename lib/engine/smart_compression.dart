import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

/// Measured, lossless GZip compression preview for byte payloads.
///
/// Already-compressed media/archives are passed through unchanged. The result
/// contains the actual output size and measured CPU wall time; it is not a
/// promise that compression will help every file type.
class SmartCompressionEngine {
  static const _alreadyCompressed = {
    'jpg', 'jpeg', 'png', 'webp', 'heic', 'avif', 'gif',
    'mp3', 'm4a', 'aac', 'ogg', 'opus', 'flac',
    'mp4', 'm4v', 'mov', 'mkv', 'webm', 'zip', 'rar', '7z',
    'gz', 'bz2', 'xz', 'zst', 'apk', 'apks', 'xapk', 'obb',
  };

  CompressionResult compress({
    required List<int> input,
    required String fileName,
    int level = 6,
    double? linkMbps,
  }) {
    if (level < 1 || level > 9) {
      throw ArgumentError.value(level, 'level', 'Must be between 1 and 9.');
    }
    if (linkMbps != null && (!linkMbps.isFinite || linkMbps <= 0)) {
      throw ArgumentError.value(linkMbps, 'linkMbps');
    }
    final original = Uint8List.fromList(input);
    final extension = _extension(fileName);
    if (_alreadyCompressed.contains(extension) || input.isEmpty) {
      return _result(
        original: original,
        output: original,
        compressed: false,
        level: level,
        elapsedMs: 0,
        linkMbps: linkMbps,
        reason: input.isEmpty ? 'empty input' : 'format is already compressed',
      );
    }

    final stopwatch = Stopwatch()..start();
    final candidate = Uint8List.fromList(GZipCodec(level: level).encode(input));
    stopwatch.stop();
    final useCompressed = candidate.length < original.length;
    final output = useCompressed ? candidate : original;
    return _result(
      original: original,
      output: output,
      compressed: useCompressed,
      level: level,
      elapsedMs: stopwatch.elapsedMicroseconds / 1000,
      linkMbps: linkMbps,
      reason: useCompressed ? 'lossless gzip reduced the payload' : 'compressed output was not smaller',
    );
  }

  static CompressionResult _result({
    required Uint8List original,
    required Uint8List output,
    required bool compressed,
    required int level,
    required double elapsedMs,
    required double? linkMbps,
    required String reason,
  }) {
    final transferMs = linkMbps == null
        ? null
        : output.length * 8 / (linkMbps * 1000000) * 1000;
    final originalTransferMs = linkMbps == null
        ? null
        : original.length * 8 / (linkMbps * 1000000) * 1000;
    return CompressionResult(
      bytes: Uint8List.fromList(output),
      originalBytes: original.length,
      outputBytes: output.length,
      savedBytes: math.max(0, original.length - output.length).toInt(),
      ratio: original.isEmpty ? 1 : output.length / original.length,
      compressed: compressed,
      level: level,
      compressionWallTimeMs: elapsedMs,
      estimatedTransferMs: transferMs,
      estimatedTransferTimeSavedMs: originalTransferMs == null || transferMs == null
          ? null
          : math.max(0, originalTransferMs - transferMs).toDouble(),
      reason: reason,
    );
  }

  /// Restores the exact original bytes from a [CompressionResult]:
  /// GZip-decodes when compression was applied, otherwise returns the
  /// passthrough bytes. Throws on a corrupt compressed payload.
  Uint8List restore(CompressionResult result) {
    if (!result.compressed) return Uint8List.fromList(result.bytes);
    return Uint8List.fromList(GZipCodec().decode(result.bytes));
  }

  static String _extension(String fileName) {
    final dot = fileName.lastIndexOf('.');
    if (dot < 0 || dot == fileName.length - 1) return '';
    return fileName.substring(dot + 1).toLowerCase();
  }
}

class CompressionResult {
  const CompressionResult({
    required this.bytes,
    required this.originalBytes,
    required this.outputBytes,
    required this.savedBytes,
    required this.ratio,
    required this.compressed,
    required this.level,
    required this.compressionWallTimeMs,
    required this.estimatedTransferMs,
    required this.estimatedTransferTimeSavedMs,
    required this.reason,
  });

  final Uint8List bytes;
  final int originalBytes;
  final int outputBytes;
  final int savedBytes;
  /// Output bytes / original bytes. Values below 1 mean a size reduction.
  final double ratio;
  final bool compressed;
  final int level;
  final double compressionWallTimeMs;
  final double? estimatedTransferMs;
  final double? estimatedTransferTimeSavedMs;
  final String reason;
}

/// One corpus entry for [CompressionBenchmark].
class CompressionCorpusEntry {
  const CompressionCorpusEntry({
    required this.name,
    required this.category,
    required this.bytes,
  });
  final String name;
  final String category;
  final Uint8List bytes;
}

class CompressionBenchmarkEntryResult {
  const CompressionBenchmarkEntryResult({
    required this.name,
    required this.category,
    required this.originalBytes,
    required this.outputBytes,
    required this.ratio,
    required this.compressed,
    required this.wallTimeMs,
    required this.sha256Hex,
    required this.roundTripVerified,
    required this.skippedReason,
  });
  final String name;
  final String category;
  final int originalBytes;
  final int outputBytes;
  final double ratio;
  final bool compressed;
  final double wallTimeMs;

  /// SHA-256 of the original bytes; the restored bytes must hash equal.
  final String sha256Hex;
  final bool roundTripVerified;

  /// Non-null when the entry was refused by a benchmark limit instead of
  /// being measured. Skips are reported, never silent.
  final String? skippedReason;
}

class CompressionBenchmarkReport {
  const CompressionBenchmarkReport({
    required this.entries,
    required this.totalOriginalBytes,
    required this.totalOutputBytes,
    required this.totalWallTimeMs,
  });
  final List<CompressionBenchmarkEntryResult> entries;
  final int totalOriginalBytes;
  final int totalOutputBytes;
  final double totalWallTimeMs;
  double get overallRatio =>
      totalOriginalBytes == 0 ? 1 : totalOutputBytes / totalOriginalBytes;
  int get measuredCount =>
      entries.where((e) => e.skippedReason == null).length;
  int get skippedCount => entries.length - measuredCount;
  bool get allRoundTripsVerified =>
      entries.every((e) => e.skippedReason != null || e.roundTripVerified);
}

/// Measured lossless-compression benchmark over a representative corpus
/// (TD-039). Every measured entry is compressed, restored, and verified
/// byte-for-byte by SHA-256; a mismatch throws instead of being reported
/// as success. CPU/memory are bounded by entry-count and byte limits:
/// oversize entries are skipped with a recorded reason. This measures
/// the generic lossless path only; it is not lossy media transcoding
/// and makes no best-compression claim.
class CompressionBenchmark {
  CompressionBenchmark({
    SmartCompressionEngine? engine,
    this.maxEntries = 64,
    this.maxEntryBytes = 8 * 1024 * 1024,
    this.maxTotalBytes = 32 * 1024 * 1024,
  }) : _engine = engine ?? SmartCompressionEngine() {
    if (maxEntries < 1 || maxEntryBytes < 1 || maxTotalBytes < maxEntryBytes) {
      throw ArgumentError('Invalid compression benchmark limits.');
    }
  }

  final SmartCompressionEngine _engine;
  final int maxEntries;
  final int maxEntryBytes;
  final int maxTotalBytes;

  Future<CompressionBenchmarkReport> run(
    List<CompressionCorpusEntry> corpus, {
    int level = 6,
  }) async {
    final results = <CompressionBenchmarkEntryResult>[];
    var totalOriginal = 0;
    var totalOutput = 0;
    var totalWallMs = 0.0;
    var acceptedBytes = 0;
    for (var i = 0; i < corpus.length; i++) {
      final entry = corpus[i];
      String? skip;
      if (i >= maxEntries) {
        skip = 'over entry limit ($maxEntries)';
      } else if (entry.bytes.length > maxEntryBytes) {
        skip = 'over per-entry limit ($maxEntryBytes bytes)';
      } else if (acceptedBytes + entry.bytes.length > maxTotalBytes) {
        skip = 'over total corpus limit ($maxTotalBytes bytes)';
      }
      if (skip != null) {
        results.add(CompressionBenchmarkEntryResult(
          name: entry.name,
          category: entry.category,
          originalBytes: entry.bytes.length,
          outputBytes: entry.bytes.length,
          ratio: 1,
          compressed: false,
          wallTimeMs: 0,
          sha256Hex: '',
          roundTripVerified: false,
          skippedReason: skip,
        ));
        continue;
      }
      acceptedBytes += entry.bytes.length;
      final hash = await Sha256().hash(entry.bytes);
      final hashHex =
          hash.bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
      final result = _engine.compress(
        input: entry.bytes,
        fileName: entry.name,
        level: level,
      );
      final restored = _engine.restore(result);
      final restoredHash = await Sha256().hash(restored);
      final restoredHex = restoredHash.bytes
          .map((b) => b.toRadixString(16).padLeft(2, '0'))
          .join();
      final verified =
          restored.length == entry.bytes.length && restoredHex == hashHex;
      if (!verified) {
        throw StateError(
          'Lossless round-trip failed for ${entry.name}: restored bytes '
          'do not hash to the original.',
        );
      }
      totalOriginal += entry.bytes.length;
      totalOutput += result.outputBytes;
      totalWallMs += result.compressionWallTimeMs;
      results.add(CompressionBenchmarkEntryResult(
        name: entry.name,
        category: entry.category,
        originalBytes: entry.bytes.length,
        outputBytes: result.outputBytes,
        ratio: result.ratio,
        compressed: result.compressed,
        wallTimeMs: result.compressionWallTimeMs,
        sha256Hex: hashHex,
        roundTripVerified: verified,
        skippedReason: null,
      ));
    }
    return CompressionBenchmarkReport(
      entries: List.unmodifiable(results),
      totalOriginalBytes: totalOriginal,
      totalOutputBytes: totalOutput,
      totalWallTimeMs: totalWallMs,
    );
  }

  /// Deterministic representative corpus: Arabic/English text, JSON,
  /// CSV, logs, source code, repeated patterns, seeded pseudo-random
  /// (incompressible) data, and already-compressed media/archive names
  /// that must pass through untouched. Same bytes on every run/platform
  /// (own LCG, no platform Random), so ratios are comparable over time.
  static List<CompressionCorpusEntry> representativeCorpus() {
    Uint8List repeat(String unit, int times) =>
        Uint8List.fromList(utf8.encode(unit * times));
    Uint8List pseudoRandom(int length, int seed) {
      var state = seed & 0x7fffffff;
      final out = Uint8List(length);
      for (var i = 0; i < length; i++) {
        state = (state * 1103515245 + 12345) & 0x7fffffff;
        out[i] = (state >> 16) & 0xff;
      }
      return out;
    }

    final arabicText = repeat('نقل الملفات بسرعة وأمان بدون إنترنت. ', 400);
    final englishText = repeat('TurboDrop transfers files offline, fast. ', 400);
    final json = repeat('{"id":12345,"name":"file","size":98765,"ok":true},', 600);
    final csv = repeat('2026-12-29,peer-a,1048576,completed\n', 800);
    final log = repeat('[INFO] chunk 42/128 acknowledged in 3ms\n', 800);
    final code = repeat('final total = items.fold(0, (sum, e) => sum + e.size);\n', 500);
    return [
      CompressionCorpusEntry(name: 'arabic-notes.txt', category: 'text', bytes: arabicText),
      CompressionCorpusEntry(name: 'english-notes.txt', category: 'text', bytes: englishText),
      CompressionCorpusEntry(name: 'manifest.json', category: 'data', bytes: json),
      CompressionCorpusEntry(name: 'history.csv', category: 'data', bytes: csv),
      CompressionCorpusEntry(name: 'transfer.log', category: 'log', bytes: log),
      CompressionCorpusEntry(name: 'engine.dart', category: 'code', bytes: code),
      CompressionCorpusEntry(
        name: 'pattern.bin',
        category: 'binary',
        bytes: Uint8List.fromList(List<int>.generate(65536, (i) => i % 7)),
      ),
      CompressionCorpusEntry(
        name: 'random.bin',
        category: 'binary',
        bytes: pseudoRandom(65536, 42),
      ),
      CompressionCorpusEntry(
        name: 'photo.jpg',
        category: 'pre-compressed',
        bytes: pseudoRandom(65536, 7),
      ),
      CompressionCorpusEntry(
        name: 'clip.mp4',
        category: 'pre-compressed',
        bytes: pseudoRandom(65536, 9),
      ),
      CompressionCorpusEntry(
        name: 'backup.zip',
        category: 'pre-compressed',
        bytes: pseudoRandom(32768, 11),
      ),
      CompressionCorpusEntry(
        name: 'empty.txt',
        category: 'edge',
        bytes: Uint8List(0),
      ),
      CompressionCorpusEntry(
        name: 'tiny.txt',
        category: 'edge',
        bytes: Uint8List.fromList(utf8.encode('hi')),
      ),
    ];
  }
}
