import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:tesseract_ocr/ocr_engine_config.dart';
import 'package:tesseract_ocr/tesseract_ocr.dart';

/// Honest capability label for Arabic OCR (TD-022). This is the single
/// source the UI/docs must quote: image input only, no scanned-PDF OCR
/// or PDF indexing, no accuracy claim. The user-facing
/// [ArabicOcrService] runs on Android/iOS; the separate local indexing
/// path (`LocalArabicOcrService`) is what the Linux CI smoke test
/// exercises — neither path accepts PDF.
class ArabicOcrCapability {
  const ArabicOcrCapability._();

  static const String language = 'ara';
  static const String engine = 'tesseract';
  static const List<String> uiServicePlatforms = ['android', 'ios'];
  static const bool supportsImages = true;
  static const bool supportsPdf = false;
  static const bool supportsScannedPdfIndexing = false;
  static const int maxImageBytes = ArabicOcrService.maxImageBytes;

  /// User-facing Arabic label; never imply PDF support.
  static const String labelAr =
      'استخراج النص العربي من الصور فقط — ملفات PDF غير مدعومة';
  static const String labelEn =
      'Arabic text extraction from images only — PDF is not supported';
}

/// Offline Arabic OCR for image files. Recognition stays on-device.
class ArabicOcrService {
  ArabicOcrService._();

  static const int maxImageBytes = 20 * 1024 * 1024;

  /// PDF magic bytes. A PDF renamed to `.png` must still be rejected:
  /// this service has no PDF renderer, so feeding it to Tesseract
  /// would fail opaquely or return garbage presented as OCR output.
  static const List<int> _pdfMagic = [0x25, 0x50, 0x44, 0x46, 0x2D]; // %PDF-

  static bool looksLikePdfBytes(List<int> bytes) {
    if (bytes.length < _pdfMagic.length) return false;
    for (var i = 0; i < _pdfMagic.length; i++) {
      if (bytes[i] != _pdfMagic[i]) return false;
    }
    return true;
  }

  static bool looksLikePdfPath(String path) {
    final clean = path.trim().split('?').first.split('#').first;
    return clean.toLowerCase().endsWith('.pdf');
  }

  /// Rejects PDF input explicitly, before platform checks or native
  /// allocation, so the refusal is identical on every platform.
  static void rejectPdfPath(String path) {
    if (looksLikePdfPath(path)) {
      throw UnsupportedError(
        'OCR العربي يدعم الصور فقط؛ ملفات PDF غير مدعومة حالياً.',
      );
    }
  }

  static void rejectPdfBytes(List<int> bytes) {
    if (looksLikePdfBytes(bytes)) {
      throw UnsupportedError(
        'OCR العربي يدعم الصور فقط؛ ملفات PDF غير مدعومة حالياً.',
      );
    }
  }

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
    rejectPdfBytes(bytes);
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
    rejectPdfPath(imagePath);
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
    // A PDF renamed to an image extension is still a PDF.
    final header = await file.openRead(0, _pdfMagic.length).first;
    rejectPdfBytes(header);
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
