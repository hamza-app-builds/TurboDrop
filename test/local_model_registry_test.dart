import 'package:flutter_test/flutter_test.dart';
import 'package:turbodrop/engine/local_model_registry.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const tesseract = 'tesseract_ara_ocr';

  ModelEvidence goodTesseract({bool probe = false}) => ModelEvidence(
        assetPresent: true,
        assetBytes: 1432056,
        assetSha256:
            'e3206d3dc87fd50c24a0fb9f01838615911d25168f4e64415244b67d2bb3e729',
        runtimeProbePassed: probe,
      );

  test('catalog names all seven models with source and license', () {
    final registry = LocalModelRegistry();
    expect(registry.catalog, hasLength(7));
    for (final spec in registry.catalog) {
      expect(spec.sourceUrl, startsWith('https://'));
      expect(spec.license, isNotEmpty);
    }
  });

  test('only Tesseract is pinned; the rest are honestly not bundled', () {
    final registry = LocalModelRegistry();
    expect(registry.pinnedBundledBytes, 1432056);
    for (final spec in registry.catalog) {
      if (spec.id == tesseract) continue;
      expect(registry.statusOf(spec.id), ModelStatus.notBundled);
      expect(spec.isPinned, isFalse);
    }
    expect(registry.claimableCapabilities, isEmpty);
  });

  test('no capability is claimable without evidence', () {
    final registry = LocalModelRegistry();
    for (final capability in ModelCapability.values) {
      expect(registry.canClaim(capability), isFalse);
      expect(() => registry.assertClaim(capability), throwsStateError);
    }
  });

  test('verified Tesseract still needs a runtime probe to claim OCR', () {
    final registry = LocalModelRegistry()
      ..recordEvidence(tesseract, goodTesseract());
    expect(registry.statusOf(tesseract), ModelStatus.verified);
    expect(registry.canClaim(ModelCapability.arabicOcr), isFalse);

    registry.recordEvidence(tesseract, goodTesseract(probe: true));
    expect(registry.statusOf(tesseract), ModelStatus.runtimeReady);
    expect(registry.canClaim(ModelCapability.arabicOcr), isTrue);
    registry.assertClaim(ModelCapability.arabicOcr);
  });

  test('size or hash mismatch is integrity failure, never claimable', () {
    final badHash = LocalModelRegistry()
      ..recordEvidence(
        tesseract,
        const ModelEvidence(
          assetPresent: true,
          assetBytes: 1432056,
          assetSha256: 'deadbeef',
          runtimeProbePassed: true,
        ),
      );
    expect(badHash.statusOf(tesseract), ModelStatus.integrityFailed);
    expect(badHash.canClaim(ModelCapability.arabicOcr), isFalse);

    final badSize = LocalModelRegistry()
      ..recordEvidence(
        tesseract,
        const ModelEvidence(
          assetPresent: true,
          assetBytes: 12,
          runtimeProbePassed: true,
        ),
      );
    expect(badSize.statusOf(tesseract), ModelStatus.integrityFailed);
  });

  test('present but unmeasured asset is unverified, not ready', () {
    final registry = LocalModelRegistry()
      ..recordEvidence(
        tesseract,
        const ModelEvidence(assetPresent: true, runtimeProbePassed: true),
      );
    expect(registry.statusOf(tesseract), ModelStatus.bundledUnverified);
    expect(registry.canClaim(ModelCapability.arabicOcr), isFalse);
  });

  test('face embedding cannot claim while face detection is missing', () {
    final registry = LocalModelRegistry();
    expect(
      registry.missingPrerequisites('mobilefacenet_embedding'),
      ['mlkit_face_detection'],
    );
    expect(registry.canClaim(ModelCapability.faceEmbedding), isFalse);
  });

  test('user can disable a ready model and re-enable it', () {
    final registry = LocalModelRegistry()
      ..recordEvidence(tesseract, goodTesseract(probe: true));
    registry.setEnabled(tesseract, false);
    expect(registry.statusOf(tesseract), ModelStatus.disabledByUser);
    expect(registry.canClaim(ModelCapability.arabicOcr), isFalse);
    registry.setEnabled(tesseract, true);
    expect(registry.canClaim(ModelCapability.arabicOcr), isTrue);
  });

  test('verifyAssetBytes hashes real bytes and flags tampering', () async {
    const spec = LocalModelSpec(
      id: 'tiny',
      displayName: 'Tiny',
      capability: ModelCapability.arabicOcr,
      sourceUrl: 'https://example.com/tiny',
      license: 'MIT',
      licenseNoteAr: 'اختبار',
      assetPath: 'assets/tiny.bin',
      expectedBytes: 3,
      // SHA-256 of bytes [1, 2, 3].
      expectedSha256:
          '039058c6f2c0cb492c533b0a4d14ef77cc0f78abccced5287d84a1a2011cfb81',
      platforms: {'android'},
      prerequisites: [],
    );
    final registry = LocalModelRegistry(catalog: const [spec]);
    await registry.verifyAssetBytes('tiny', [1, 2, 3],
        runtimeProbePassed: true);
    expect(registry.statusOf('tiny'), ModelStatus.runtimeReady);

    await registry.verifyAssetBytes('tiny', [1, 2, 4],
        runtimeProbePassed: true);
    expect(registry.statusOf('tiny'), ModelStatus.integrityFailed);
  });

  test('honest report never calls an unbundled model working', () {
    final report = LocalModelRegistry().honestReportAr();
    expect(report, contains('MobileFaceNet: غير مضمن'));
    expect(report, contains('Whisper tiny: غير مضمن'));
    expect(report, isNot(contains('يعمل على الجهاز')));
  });

  test('evidence and user switches survive JSON round-trip', () {
    final registry = LocalModelRegistry()
      ..recordEvidence(tesseract, goodTesseract(probe: true))
      ..setEnabled('whisper_tiny_speech', false);
    final restored = LocalModelRegistry.decode(registry.encode());
    expect(restored.statusOf(tesseract), ModelStatus.runtimeReady);
    expect(restored.isEnabled('whisper_tiny_speech'), isFalse);
    expect(restored.canClaim(ModelCapability.arabicOcr), isTrue);
  });

  test('bundled Arabic OCR asset matches the pinned size and SHA-256', () async {
    final registry = LocalModelRegistry();
    const modelId = 'tesseract_ara_ocr';
    final evidence = await registry.verifyBundledAsset(
      modelId,
      platform: 'android',
    );
    final model = registry.spec(modelId);

    expect(evidence.assetPresent, isTrue);
    expect(evidence.assetBytes, model.expectedBytes);
    expect(evidence.assetSha256, model.expectedSha256);
    expect(registry.statusOf(modelId), ModelStatus.verified);
    // Integrity verification alone must never claim OCR runtime capability.
    expect(registry.canClaim(ModelCapability.arabicOcr), isFalse);
  });

}
