import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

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
