import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:turbodrop/engine/arabic_ocr_service.dart';

void main() {
  group('ArabicOcrService input limits', () {
    test('rejects empty image bytes', () {
      expect(
        () => ArabicOcrService.validateImageBytes(Uint8List(0)),
        throwsArgumentError,
      );
    });

    test('accepts non-empty image bytes within the configured limit', () {
      expect(
        () => ArabicOcrService.validateImageBytes(Uint8List(1024)),
        returnsNormally,
      );
    });

    test('rejects images larger than 20 MiB before native OCR allocation', () {
      expect(
        () => ArabicOcrService.validateImageBytes(
          Uint8List(ArabicOcrService.maxImageBytes + 1),
        ),
        throwsArgumentError,
      );
    });
  });
}
