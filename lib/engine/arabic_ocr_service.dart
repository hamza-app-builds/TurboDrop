import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:tesseract_ocr/ocr_engine_config.dart';
import 'package:tesseract_ocr/tesseract_ocr.dart';

/// Offline Arabic OCR for image files. Recognition stays on-device.
class ArabicOcrService {
  ArabicOcrService._();

  static const int maxImageBytes = 20 * 1024 * 1024;

  static const OCRConfig _arabicConfig = OCRConfig(
    language: 'ara',
    engine: OCREngine.tesseract,
    options: {
      TesseractConfig.pageSegMode: PageSegmentationMode.auto,
      TesseractConfig.preserveInterwordSpaces: '1',
    },
  );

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

  static Future<String> extractArabicTextFromPath(String imagePath) async {
    if (kIsWeb ||
        (defaultTargetPlatform != TargetPlatform.android &&
            defaultTargetPlatform != TargetPlatform.iOS)) {
      throw UnsupportedError(
        'استخراج النص العربي يعمل محلياً على Android وiOS فقط حالياً.',
      );
    }
    if (imagePath.trim().isEmpty) {
      throw ArgumentError.value(imagePath, 'imagePath', 'مسار الصورة فارغ');
    }
    final file = File(imagePath);
    final size = await file.length();
    if (size == 0) {
      throw ArgumentError.value(imagePath, 'imagePath', 'الصورة فارغة');
    }
    if (size > maxImageBytes) {
      throw ArgumentError.value(
        size,
        'imagePath',
        'حجم الصورة يتجاوز حد OCR البالغ 20 ميجابايت',
      );
    }
    return TesseractOcr.extractText(imagePath, config: _arabicConfig);
  }

  /// The plugin's published 0.6.0 API accepts a filesystem path, so bytes-only
  /// selections are staged in an app-private temporary directory and removed
  /// even when recognition fails.
  static Future<String> extractArabicTextFromBytes(Uint8List imageBytes) async {
    validateImageBytes(imageBytes);
    if (kIsWeb ||
        (defaultTargetPlatform != TargetPlatform.android &&
            defaultTargetPlatform != TargetPlatform.iOS)) {
      throw UnsupportedError(
        'استخراج النص العربي يعمل محلياً على Android وiOS فقط حالياً.',
      );
    }

    final tempDirectory =
        await Directory.systemTemp.createTemp('turbodrop_ocr_');
    try {
      final imageFile = File('${tempDirectory.path}/source_image');
      await imageFile.writeAsBytes(imageBytes, flush: true);
      return await TesseractOcr.extractText(
        imageFile.path,
        config: _arabicConfig,
      );
    } finally {
      if (await tempDirectory.exists()) {
        await tempDirectory.delete(recursive: true);
      }
    }
  }
}
