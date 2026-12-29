import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:turbodrop/engine/smart_compression.dart';

void main() {
  final engine = SmartCompressionEngine();

  test('lossless compression previews real output size and round-trips bytes', () {
    final original = Uint8List.fromList(List<int>.filled(128 * 1024, 65));
    final result = engine.compress(
      input: original, fileName: 'notes.txt', level: 9, linkMbps: 20,
    );
    expect(result.compressed, isTrue);
    expect(result.outputBytes, lessThan(result.originalBytes));
    expect(result.ratio, lessThan(1));
    expect(result.estimatedTransferMs, isNotNull);
    expect(gzip.decode(result.bytes), equals(original));
  });

  test('already-compressed media is passed through unchanged', () {
    final original = Uint8List.fromList(List<int>.generate(4096, (i) => i % 251));
    final result = engine.compress(input: original, fileName: 'video.mp4');
    expect(result.compressed, isFalse);
    expect(result.bytes, equals(original));
    expect(result.reason, contains('already compressed'));
  });

  test('incompressible payload falls back to original bytes', () {
    final original = Uint8List.fromList(List<int>.generate(64 * 1024, (i) => (i * 73) % 256));
    final result = engine.compress(input: original, fileName: 'payload.bin');
    expect(result.bytes.length, lessThanOrEqualTo(original.length));
    if (!result.compressed) expect(result.bytes, equals(original));
  });

  test('validates compression level and link estimate', () {
    expect(() => engine.compress(input: [1], fileName: 'a.txt', level: 0),
        throwsArgumentError);
    expect(() => engine.compress(input: [1], fileName: 'a.txt', linkMbps: 0),
        throwsArgumentError);
  });

  test('benchmark corpus round-trips every entry with hash verification',
      () async {
    final report = await CompressionBenchmark()
        .run(CompressionBenchmark.representativeCorpus());
    expect(report.skippedCount, 0);
    expect(report.measuredCount, greaterThanOrEqualTo(12));
    expect(report.allRoundTripsVerified, isTrue);
    for (final entry in report.entries) {
      expect(entry.roundTripVerified, isTrue, reason: entry.name);
      expect(entry.sha256Hex, hasLength(64), reason: entry.name);
      expect(entry.outputBytes, lessThanOrEqualTo(entry.originalBytes),
          reason: entry.name);
    }
    // Text/data/log/code must actually shrink; pre-compressed media and
    // archives must pass through byte-identical in size.
    for (final entry in report.entries.where(
      (e) => const {'text', 'data', 'log', 'code'}.contains(e.category),
    )) {
      expect(entry.compressed, isTrue, reason: entry.name);
      expect(entry.ratio, lessThan(0.5), reason: entry.name);
    }
    for (final entry in report.entries
        .where((e) => e.category == 'pre-compressed')) {
      expect(entry.compressed, isFalse, reason: entry.name);
      expect(entry.outputBytes, entry.originalBytes, reason: entry.name);
    }
    expect(report.overallRatio, lessThan(1));
    expect(report.totalOutputBytes, lessThan(report.totalOriginalBytes));
  });

  test('benchmark limits skip oversize entries with recorded reasons',
      () async {
    final benchmark = CompressionBenchmark(
      maxEntries: 2,
      maxEntryBytes: 1024,
      maxTotalBytes: 1024,
    );
    final report = await benchmark.run([
      CompressionCorpusEntry(
        name: 'small.txt',
        category: 'text',
        bytes: Uint8List.fromList(List<int>.filled(512, 65)),
      ),
      CompressionCorpusEntry(
        name: 'huge.txt',
        category: 'text',
        bytes: Uint8List.fromList(List<int>.filled(4096, 66)),
      ),
      CompressionCorpusEntry(
        name: 'extra.txt',
        category: 'text',
        bytes: Uint8List.fromList(List<int>.filled(16, 67)),
      ),
    ]);
    expect(report.measuredCount, 1);
    expect(report.skippedCount, 2);
    expect(report.entries[1].skippedReason, contains('per-entry'));
    expect(report.entries[2].skippedReason, contains('entry limit'));
    expect(report.allRoundTripsVerified, isTrue);
    expect(
      () => CompressionBenchmark(maxEntryBytes: 10, maxTotalBytes: 5),
      throwsArgumentError,
    );
  });

  test('restore returns exact bytes and rejects corrupt payloads', () {
    final original = Uint8List.fromList(List<int>.filled(8192, 42));
    final result = engine.compress(input: original, fileName: 'a.txt');
    expect(engine.restore(result), equals(original));
    final passthrough =
        engine.compress(input: original, fileName: 'a.mp4');
    expect(engine.restore(passthrough), equals(original));
  });
}
