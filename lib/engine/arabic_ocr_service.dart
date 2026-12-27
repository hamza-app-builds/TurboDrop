import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:tesseract_ocr/ocr_engine_config.dart';
import 'package:tesseract_ocr/tesseract_ocr.dart';

/// Offline Arabic OCR for image files. Recognition stays on-device.
class ArabicOcrService {
  ArabicOcrService._();

  static const int maxImageBytes = 20 * 1024 * 1024;

  @visibleForTesting
  static void validateImageBytes(Uint8List bytes) {
    if (bytes.isEmpty) {
      throw ArgumentError.value(bytes, 'bytes', 'الصورة فارغة');
    }
    if (bytes.length > maxImageBytes) {
      throw ArgumentError.value(
        bytes.length,
        'bytes',
        'حجم الصورة يتجاوز حد OCR البالغ 20 ميجابايت',
      );
    }
  }

  static Future<String> extractArabicText(Uint8List imageBytes) async {
    validateImageBytes(imageBytes);

    // Do not let the plugin's Web implementation fetch Tesseract.js from a CDN.
    // This feature is deliberately limited to native mobile platforms.
    if (kIsWeb ||
        (defaultTargetPlatform != TargetPlatform.android &&
            defaultTargetPlatform != TargetPlatform.iOS)) {
      throw UnsupportedError(
        'استخراج النص العربي يعمل محلياً على Android وiOS فقط حالياً.',
      );
    }

    return TesseractOcr.extractTextFromBytes(
      imageBytes,
      config: const OCRConfig(
        language: 'ara',
        engine: OCREngine.tesseract,
        options: {
          TesseractConfig.pageSegMode: PageSegmentationMode.auto,
          TesseractConfig.preserveInterwordSpaces: '1',
        },
      ),
    );
  }
}
