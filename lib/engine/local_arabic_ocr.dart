import 'package:tesseract_ocr/ocr_engine_config.dart';
import 'package:tesseract_ocr/tesseract_ocr.dart';

/// On-device Arabic OCR backed by the bundled ara.traineddata model.
class LocalArabicOcrService {
  Future<String> extractTextFromFile(String imagePath) async {
    if (imagePath.trim().isEmpty) {
      throw ArgumentError.value(imagePath, 'imagePath');
    }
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
