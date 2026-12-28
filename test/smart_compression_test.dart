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
}
