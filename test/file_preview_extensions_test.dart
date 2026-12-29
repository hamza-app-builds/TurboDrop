import 'package:flutter_test/flutter_test.dart';
import 'package:turbodrop/screens/document_reader_screen.dart';
import 'package:turbodrop/screens/image_preview_screen.dart';

void main() {
  test('recognizes supported office, text and PDF formats', () {
    for (final name in [
      'report.pdf',
      'notes.docx',
      'slides.pptx',
      'sheet.xlsx',
      'data.csv',
      'notes.md',
      'events.log',
    ]) {
      expect(canOpenInBuiltInDocumentReader(name), isTrue, reason: name);
    }
    expect(canOpenInBuiltInDocumentReader('program.exe'), isFalse);
    expect(canOpenInBuiltInDocumentReader('README'), isFalse);
  });

  test('recognizes common raster image formats without guessing unknown ones', () {
    for (final name in [
      'photo.jpg',
      'photo.jpeg',
      'photo.png',
      'photo.webp',
      'animation.gif',
      'scan.bmp',
    ]) {
      expect(canOpenImageInBuiltInViewer(name), isTrue, reason: name);
    }
    expect(canOpenImageInBuiltInViewer('photo.heic'), isFalse);
    expect(canOpenImageInBuiltInViewer('document.pdf'), isFalse);
  });
}
