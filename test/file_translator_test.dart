import 'package:flutter_test/flutter_test.dart';
import 'package:turbodrop/engine/file_translator.dart';

void main() {
  final jpeg = [0xFF, 0xD8, 0xFF, 0xE0, 0, 0x10];
  final pdf = '%PDF-1.7'.codeUnits;
  final zip = [0x50, 0x4B, 0x03, 0x04, 0x14, 0];
  final mp3 = 'ID3'.codeUnits;

  test('detects format from magic bytes, refining containers by name', () {
    expect(detectFormat('a.jpg', jpeg), FileFormat.jpeg);
    expect(detectFormat('a.pdf', pdf), FileFormat.pdf);
    expect(detectFormat('report.docx', zip), FileFormat.docx);
    expect(detectFormat('bundle.zip', zip), FileFormat.zip);
    expect(detectFormat('song.mp3', mp3), FileFormat.mp3);
    expect(detectFormat('mystery.bin', [1, 2, 3]), FileFormat.unknown);
  });

  test('extension/content mismatch is untrusted and blocks planning', () {
    final inspection = inspectFile('photo.jpg', pdf, 1000);
    expect(inspection.mismatch, isTrue);
    expect(inspection.trusted, isFalse);
    final plan = planConversion(
      inspection: inspection,
      target: FileFormat.png,
      capabilities: defaultCapabilities(),
    );
    expect(plan.ready, isFalse);
    expect(plan.block, PlanBlock.untrustedFormat);
    expect(plan.steps, isEmpty);
  });

  test('image to PDF plans one lossless step with an estimate', () {
    final plan = planConversion(
      inspection: inspectFile('scan.jpg', jpeg, 200000),
      target: FileFormat.pdf,
      capabilities: defaultCapabilities(),
    );
    expect(plan.ready, isTrue);
    expect(plan.steps.single.capabilityId, 'image-to-pdf');
    expect(plan.steps.single.lossy, isFalse);
    expect(plan.estimatedOutputBytes, greaterThan(200000));
  });

  test('PDF to images and same-format no-op', () {
    final plan = planConversion(
      inspection: inspectFile('doc.pdf', pdf, 50000),
      target: FileFormat.png,
      capabilities: defaultCapabilities(),
    );
    expect(plan.ready, isTrue);
    expect(plan.steps.single.capabilityId, 'pdf-to-images');

    final noop = planConversion(
      inspection: inspectFile('doc.pdf', pdf, 50000),
      target: FileFormat.pdf,
      capabilities: defaultCapabilities(),
    );
    expect(noop.isNoOp, isTrue);
    expect(noop.estimatedOutputBytes, 50000);
  });

  test('lossy transcription needs consent and a bundled speech model', () {
    final inspection = inspectFile('voice.mp3', mp3, 3000000);
    final noModel = planConversion(
      inspection: inspection,
      target: FileFormat.transcript,
      capabilities: defaultCapabilities(),
      allowLossy: true,
    );
    expect(noModel.block, PlanBlock.noRoute);

    final noConsent = planConversion(
      inspection: inspection,
      target: FileFormat.transcript,
      capabilities: defaultCapabilities(speechModel: true),
    );
    expect(noConsent.block, PlanBlock.lossyNeedsConsent);
    expect(noConsent.steps.single.lossy, isTrue);

    final ok = planConversion(
      inspection: inspection,
      target: FileFormat.transcript,
      capabilities: defaultCapabilities(speechModel: true),
      allowLossy: true,
    );
    expect(ok.ready, isTrue);
    expect(ok.estimatedOutputBytes, lessThan(3000000));
  });

  test('multi-step route is found; unavailable engines are not used', () {
    // PNG -> PDF is direct; PNG -> transcript has no route at all.
    final png = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A];
    final noRoute = planConversion(
      inspection: inspectFile('a.png', png, 1000),
      target: FileFormat.transcript,
      capabilities: defaultCapabilities(speechModel: true),
      allowLossy: true,
    );
    expect(noRoute.block, PlanBlock.noRoute);

    // Office engine absent by default: docx -> pdf must not be planned.
    final office = planConversion(
      inspection: inspectFile('r.docx', zip, 1000),
      target: FileFormat.pdf,
      capabilities: defaultCapabilities(),
    );
    expect(office.block, PlanBlock.noRoute);
    final withOffice = planConversion(
      inspection: inspectFile('r.docx', zip, 1000),
      target: FileFormat.pdf,
      capabilities: defaultCapabilities(officeEngine: true),
    );
    expect(withOffice.ready, isTrue);
  });
}