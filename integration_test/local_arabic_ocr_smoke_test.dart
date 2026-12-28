import 'dart:io';
import 'dart:ui' as ui;

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:turbodrop/engine/document_compatibility.dart';
import 'package:turbodrop/engine/library_media_coordinator.dart';
import 'package:turbodrop/engine/local_model_registry.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'bundled Arabic Tesseract model runs inference and indexes recognized text',
    (_) async {
      const width = 1200;
      const height = 320;
      final recorder = ui.PictureRecorder();
      final canvas = Canvas(
        recorder,
        Rect.fromLTWH(0, 0, width.toDouble(), height.toDouble()),
      );
      canvas.drawColor(Colors.white, BlendMode.src);
      final painter = TextPainter(
        text: const TextSpan(
          text: 'مرحبا بالعالم',
          style: TextStyle(
            color: Colors.black,
            fontSize: 120,
            fontWeight: FontWeight.w700,
          ),
        ),
        textDirection: TextDirection.rtl,
        textAlign: TextAlign.center,
      );
      painter.layout(maxWidth: (width - 80).toDouble());
      painter.paint(canvas, const Offset(40, 60));

      final image = await recorder.endRecording().toImage(width, height);
      final data = await image.toByteData(format: ui.ImageByteFormat.png);
      expect(data, isNotNull);
      final pngBytes = data!.buffer.asUint8List(
        data.offsetInBytes,
        data.lengthInBytes,
      );

      final tempDirectory =
          await Directory.systemTemp.createTemp('turbodrop-arabic-ocr-');
      addTearDown(() async {
        if (await tempDirectory.exists()) {
          await tempDirectory.delete(recursive: true);
        }
      });
      final imageFile = File('${tempDirectory.path}/arabic-probe.png');
      await imageFile.writeAsBytes(pngBytes, flush: true);

      final registry = LocalModelRegistry();
      final coordinator = LibraryMediaCoordinator(modelRegistry: registry);
      final item = LibraryItem(
        id: 'arabic-ocr-smoke',
        path: 'arabic-probe.png',
        sizeBytes: pngBytes.length,
        modifiedAt: DateTime.utc(2026, 12, 28),
        mimeType: 'image/png',
        header: pngBytes.take(16).toList(),
      );

      final result = await coordinator.ingestImageWithArabicOcr(
        item,
        imageFilePath: imageFile.path,
        platform: DocPlatform.linux,
      );

      expect(result.indexedOcr, isTrue);
      expect(result.item.ocrText, isNotEmpty);
      expect(
        RegExp(r'[\u0600-\u06FF]').hasMatch(result.item.ocrText),
        isTrue,
      );
      expect(
        registry.statusOf('tesseract_ara_ocr'),
        ModelStatus.runtimeReady,
      );
      expect(
        coordinator.search('مرحبا').any(
              (hit) => hit.item.id == 'arabic-ocr-smoke',
            ),
        isTrue,
      );
    },
  );
}
