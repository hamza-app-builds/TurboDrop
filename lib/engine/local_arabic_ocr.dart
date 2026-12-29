import 'dart:io';

import 'package:tesseract_ocr/ocr_engine_config.dart';
import 'package:tesseract_ocr/tesseract_ocr.dart';

import 'arabic_ocr_service.dart';

/// On-device Arabic OCR backed by the bundled ara.traineddata model.
///
/// Same honest limits as [ArabicOcrCapability] (TD-022): image files
/// only, at most [ArabicOcrService.maxImageBytes]; PDF input — by
/// extension or by magic bytes — is rejected explicitly instead of
/// being fed to Tesseract, because there is no PDF renderer or
/// scanned-PDF indexing path.
class LocalArabicOcrService {
  Future<String> extractTextFromFile(String imagePath) async {
    if (imagePath.trim().isEmpty) {
      throw ArgumentError.value(imagePath, 'imagePath');
    }
    ArabicOcrService.rejectPdfPath(imagePath);
    final file = File(imagePath);
    final size = await file.length();
    if (size == 0) {
      throw ArgumentError.value(imagePath, 'imagePath', 'الصورة فارغة');
    }
    if (size > ArabicOcrService.maxImageBytes) {
      throw ArgumentError.value(
        size,
        'imagePath',
        'حجم الصورة يتجاوز حد OCR البالغ 20 ميجابايت',
      );
    }
    final header = await file.openRead(0, 5).first;
    ArabicOcrService.rejectPdfBytes(header);
    final text = await TesseractOcr.extractText(
      imagePath,
      config: OCRConfig(
        language: 'ara',
        engine: OCREngine.tesseract,
      ),
    );
    return text.trim();
  }
}
