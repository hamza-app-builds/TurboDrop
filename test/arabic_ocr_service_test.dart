import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:turbodrop/engine/arabic_ocr_service.dart';
import 'package:turbodrop/engine/local_arabic_ocr.dart';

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

  // TD-022: honest capability + explicit PDF refusal.
  group('Arabic OCR capability honesty', () {
    test('capability label says images only and PDF unsupported', () {
      expect(ArabicOcrCapability.supportsImages, isTrue);
      expect(ArabicOcrCapability.supportsPdf, isFalse);
      expect(ArabicOcrCapability.supportsScannedPdfIndexing, isFalse);
      expect(ArabicOcrCapability.labelAr, contains('PDF'));
      expect(ArabicOcrCapability.labelEn, contains('PDF is not supported'));
      expect(ArabicOcrCapability.uiServicePlatforms, ['android', 'ios']);
    });

    test('PDF bytes are rejected even when presented as an image', () async {
      final pdf = Uint8List.fromList('%PDF-1.7\n'.codeUnits);
      expect(ArabicOcrService.looksLikePdfBytes(pdf), isTrue);
      expect(
        () => ArabicOcrService.validateImageBytes(pdf),
        throwsUnsupportedError,
      );
      await expectLater(
        ArabicOcrService.extractArabicTextFromBytes(pdf),
        throwsUnsupportedError,
      );
    });

    test('PDF paths are rejected before any platform/native work', () async {
      for (final path in ['scan.pdf', 'SCAN.PDF', '/tmp/a.Pdf?x=1']) {
        expect(ArabicOcrService.looksLikePdfPath(path), isTrue, reason: path);
        await expectLater(
          ArabicOcrService.extractArabicTextFromPath(path),
          throwsUnsupportedError,
        );
        await expectLater(
          LocalArabicOcrService().extractTextFromFile(path),
          throwsUnsupportedError,
        );
      }
      expect(ArabicOcrService.looksLikePdfPath('photo.png'), isFalse);
      expect(ArabicOcrService.looksLikePdfPath('pdf-notes.txt'), isFalse);
    });

    test('a PDF renamed to .png is rejected by magic bytes', () async {
      final dir = await Directory.systemTemp.createTemp('td_ocr_pdf');
      addTearDown(() async {
        if (await dir.exists()) await dir.delete(recursive: true);
      });
      final disguised = File('${dir.path}/scan.png');
      await disguised.writeAsBytes('%PDF-1.7\n'.codeUnits, flush: true);
      await expectLater(
        LocalArabicOcrService().extractTextFromFile(disguised.path),
        throwsUnsupportedError,
      );
    });
  });
}
