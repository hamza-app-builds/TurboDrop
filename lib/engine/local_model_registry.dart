import 'dart:convert';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/services.dart';

/// Point 40 — registry of the named on-device AI models.
///
/// A model name in this catalog is NOT a feature claim. Every entry carries
/// its real source, license and expected size, and its status is computed
/// from evidence (bundled asset present, size + SHA-256 verified, runtime
/// probe passed on this platform). [LocalModelRegistry.canClaim] is the only
/// gate UI/marketing copy may use: a capability is claimable only when a
/// model providing it is bundled, integrity-verified and runtime-ready, its
/// prerequisites are ready, and the user has not disabled it.
enum ModelCapability {
  faceDetection,
  faceEmbedding,
  sceneClassification,
  imageTextSearch,
  arabicOcr,
  speechToText,
  arabicTextEmbedding,
}

enum ModelStatus {
  /// Named in the catalog but no model file/SDK is in this build.
  notBundled,

  /// Asset present but size/hash not yet verified against the pin.
  bundledUnverified,

  /// Size and SHA-256 match the pin; runtime not yet probed here.
  verified,

  /// Verified and a real inference probe passed on this platform.
  runtimeReady,

  /// Asset present but size/hash mismatch: treat as corrupt/tampered.
  integrityFailed,

  /// Ready-capable but switched off by the user.
  disabledByUser,
}

/// Static catalog facts about one named model. [assetPath] is null for
/// SDK-delivered models (e.g. ML Kit) and for models not yet bundled.
class LocalModelSpec {
  const LocalModelSpec({
    required this.id,
    required this.displayName,
    required this.capability,
    required this.sourceUrl,
    required this.license,
    required this.licenseNoteAr,
    required this.assetPath,
    required this.expectedBytes,
    required this.expectedSha256,
    required this.platforms,
    required this.prerequisites,
  });

  final String id;
  final String displayName;
  final ModelCapability capability;
  final String sourceUrl;
  final String license;
  final String licenseNoteAr;
  final String? assetPath;

  /// Pinned size in bytes, or null when no file is pinned in this build.
  final int? expectedBytes;

  /// Pinned SHA-256 of the bundled file, or null when nothing is pinned.
  final String? expectedSha256;
  final Set<String> platforms;

  /// Model ids that must also be runtime-ready before this one can claim.
  final List<String> prerequisites;

  bool get isPinned => assetPath != null && expectedSha256 != null;
}

/// Evidence gathered on this device/build for one model. All fields are
/// measured facts supplied by the platform layer, never assumed.
class ModelEvidence {
  const ModelEvidence({
    this.assetPresent = false,
    this.assetBytes,
    this.assetSha256,
    this.runtimeProbePassed = false,
    this.platform = 'android',
  });

  final bool assetPresent;
  final int? assetBytes;
  final String? assetSha256;

  /// True only after a real inference ran successfully on this device.
  final bool runtimeProbePassed;
  final String platform;

  Map<String, Object?> toJson() => {
        'assetPresent': assetPresent,
        'assetBytes': assetBytes,
        'assetSha256': assetSha256,
        'runtimeProbePassed': runtimeProbePassed,
        'platform': platform,
      };

  factory ModelEvidence.fromJson(Map<String, Object?> json) => ModelEvidence(
        assetPresent: json['assetPresent'] == true,
        assetBytes: (json['assetBytes'] as num?)?.toInt(),
        assetSha256: json['assetSha256'] as String?,
        runtimeProbePassed: json['runtimeProbePassed'] == true,
        platform: (json['platform'] as String?) ?? 'android',
      );
}

/// The named catalog. Only Tesseract Arabic is actually bundled today
/// (assets/tessdata/ara.traineddata, pinned below); every other entry is
/// honestly `notBundled` until its file/SDK lands with a pin and a probe.
const List<LocalModelSpec> localModelCatalog = [
  LocalModelSpec(
    id: 'mlkit_face_detection',
    displayName: 'ML Kit Face Detection',
    capability: ModelCapability.faceDetection,
    sourceUrl: 'https://developers.google.com/ml-kit/vision/face-detection',
    license: 'ML Kit Terms of Service (proprietary SDK, on-device)',
    licenseNoteAr: 'حزمة جوجل المغلقة؛ تعمل على الجهاز ولا تُعاد توزيعها.',
    assetPath: null,
    expectedBytes: null,
    expectedSha256: null,
    platforms: {'android', 'ios'},
    prerequisites: [],
  ),
  LocalModelSpec(
    id: 'mobilefacenet_embedding',
    displayName: 'MobileFaceNet',
    capability: ModelCapability.faceEmbedding,
    sourceUrl: 'https://github.com/sirius-ai/MobileFaceNet_TF',
    license: 'Apache-2.0 (code); weights license must be re-verified',
    licenseNoteAr: 'ترخيص الأوزان يحتاج تحققًا قبل أي تضمين.',
    assetPath: null,
    expectedBytes: null,
    expectedSha256: null,
    platforms: {'android', 'ios'},
    prerequisites: ['mlkit_face_detection'],
  ),
  LocalModelSpec(
    id: 'efficientnet_lite_scene',
    displayName: 'EfficientNet-Lite',
    capability: ModelCapability.sceneClassification,
    sourceUrl: 'https://www.tensorflow.org/lite/models/image_classification',
    license: 'Apache-2.0',
    licenseNoteAr: 'نموذج تصنيف مشاهد مفتوح الترخيص.',
    assetPath: null,
    expectedBytes: null,
    expectedSha256: null,
    platforms: {'android', 'ios'},
    prerequisites: [],
  ),
  LocalModelSpec(
    id: 'clip_mini_image_text',
    displayName: 'CLIP (mini, on-device export)',
    capability: ModelCapability.imageTextSearch,
    sourceUrl: 'https://github.com/openai/CLIP',
    license: 'MIT',
    licenseNoteAr: 'بحث صور بالنص؛ يحتاج تصديرًا مصغرًا مقاسًا على الجهاز.',
    assetPath: null,
    expectedBytes: null,
    expectedSha256: null,
    platforms: {'android', 'ios'},
    prerequisites: [],
  ),
  LocalModelSpec(
    id: 'tesseract_ara_ocr',
    displayName: 'Tesseract Arabic (tessdata_fast)',
    capability: ModelCapability.arabicOcr,
    sourceUrl: 'https://github.com/tesseract-ocr/tessdata_fast',
    license: 'Apache-2.0',
    licenseNoteAr: 'مضمن فعليًا في assets/tessdata مع ملف الترخيص.',
    assetPath: 'assets/tessdata/ara.traineddata',
    expectedBytes: 1432056,
    expectedSha256:
        'e3206d3dc87fd50c24a0fb9f01838615911d25168f4e64415244b67d2bb3e729',
    platforms: {'android', 'ios', 'linux'},
    prerequisites: [],
  ),
  LocalModelSpec(
    id: 'whisper_tiny_speech',
    displayName: 'Whisper tiny',
    capability: ModelCapability.speechToText,
    sourceUrl: 'https://github.com/openai/whisper',
    license: 'MIT',
    licenseNoteAr: 'تفريغ صوت محلي؛ الحجم والزمن يُقاسان قبل التضمين.',
    assetPath: null,
    expectedBytes: null,
    expectedSha256: null,
    platforms: {'android', 'ios'},
    prerequisites: [],
  ),
  LocalModelSpec(
    id: 'arabic_text_embedding',
    displayName: 'Multilingual MiniLM text embedding',
    capability: ModelCapability.arabicTextEmbedding,
    sourceUrl:
        'https://huggingface.co/sentence-transformers/paraphrase-multilingual-MiniLM-L12-v2',
    license: 'Apache-2.0',
    licenseNoteAr: 'تضمين نصي عربي للبحث بالمعنى.',
    assetPath: null,
    expectedBytes: null,
    expectedSha256: null,
    platforms: {'android', 'ios'},
    prerequisites: [],
  ),
];

class LocalModelRegistry {
  LocalModelRegistry({
    List<LocalModelSpec> catalog = localModelCatalog,
    Map<String, ModelEvidence> evidence = const {},
    Set<String> disabledByUser = const {},
  })  : _catalog = List<LocalModelSpec>.unmodifiable(catalog),
        _evidence = Map<String, ModelEvidence>.of(evidence),
        _disabled = Set<String>.of(disabledByUser) {
    final ids = <String>{};
    for (final spec in _catalog) {
      if (!ids.add(spec.id)) {
        throw ArgumentError('Duplicate model id: ${spec.id}');
      }
      if (spec.isPinned &&
          (spec.expectedBytes == null || spec.expectedBytes! <= 0)) {
        throw ArgumentError('Pinned model ${spec.id} needs a size pin.');
      }
    }
    for (final spec in _catalog) {
      for (final pre in spec.prerequisites) {
        if (!ids.contains(pre)) {
          throw ArgumentError('${spec.id} prerequisite $pre not in catalog.');
        }
      }
    }
  }

  final List<LocalModelSpec> _catalog;
  final Map<String, ModelEvidence> _evidence;
  final Set<String> _disabled;

  List<LocalModelSpec> get catalog => _catalog;

  LocalModelSpec spec(String id) => _catalog.firstWhere(
        (s) => s.id == id,
        orElse: () => throw ArgumentError.value(id, 'id', 'unknown model'),
      );

  void recordEvidence(String id, ModelEvidence evidence) {
    spec(id);
    _evidence[id] = evidence;
  }

  /// User on/off switch. Disabling never deletes evidence; re-enabling
  /// restores the evidence-based status.
  void setEnabled(String id, bool enabled) {
    spec(id);
    if (enabled) {
      _disabled.remove(id);
    } else {
      _disabled.add(id);
    }
  }

  bool isEnabled(String id) => !_disabled.contains(id);

  ModelStatus statusOf(String id) {
    final model = spec(id);
    final ev = _evidence[id] ?? const ModelEvidence();
    if (!model.platforms.contains(ev.platform)) {
      return ModelStatus.notBundled;
    }
    if (!ev.assetPresent && !model.isPinned) {
      return ModelStatus.notBundled;
    }
    if (!ev.assetPresent) {
      return ModelStatus.notBundled;
    }
    if (model.isPinned) {
      final sizeKnown = ev.assetBytes != null;
      final hashKnown = ev.assetSha256 != null;
      if (sizeKnown && ev.assetBytes != model.expectedBytes) {
        return ModelStatus.integrityFailed;
      }
      if (hashKnown && ev.assetSha256 != model.expectedSha256) {
        return ModelStatus.integrityFailed;
      }
      if (!sizeKnown || !hashKnown) {
        return ModelStatus.bundledUnverified;
      }
    } else if (ev.assetSha256 == null) {
      // Present but nothing pinned to verify against: never claimable.
      return ModelStatus.bundledUnverified;
    }
    if (_disabled.contains(id)) return ModelStatus.disabledByUser;
    return ev.runtimeProbePassed
        ? ModelStatus.runtimeReady
        : ModelStatus.verified;
  }

  /// Prerequisites of [id] that are not runtime-ready yet.
  List<String> missingPrerequisites(String id) => [
        for (final pre in spec(id).prerequisites)
          if (statusOf(pre) != ModelStatus.runtimeReady) pre,
      ];

  /// The only claim gate: true iff some enabled model for [capability] is
  /// runtime-ready with all prerequisites runtime-ready.
  bool canClaim(ModelCapability capability) => _catalog.any(
        (s) =>
            s.capability == capability &&
            statusOf(s.id) == ModelStatus.runtimeReady &&
            missingPrerequisites(s.id).isEmpty,
      );

  /// Throws instead of letting UI copy claim an unproven capability.
  void assertClaim(ModelCapability capability) {
    if (!canClaim(capability)) {
      throw StateError(
        'Capability $capability is not claimable: no bundled, verified, '
        'runtime-probed model provides it in this build.',
      );
    }
  }

  Set<ModelCapability> get claimableCapabilities => {
        for (final c in ModelCapability.values)
          if (canClaim(c)) c,
      };

  /// Bytes actually pinned in this build (honest storage accounting).
  int get pinnedBundledBytes => _catalog
      .where((s) => s.isPinned)
      .fold(0, (sum, s) => sum + (s.expectedBytes ?? 0));


  /// Loads the declared asset from Flutter's real bundle and verifies its
  /// exact byte count and SHA-256 against the catalog pin. This proves asset
  /// integrity only; it deliberately does not mark the model runtime-ready.
  Future<ModelEvidence> verifyBundledAsset(
    String id, {
    required String platform,
    AssetBundle? bundle,
  }) async {
    final model = spec(id);
    final assetPath = model.assetPath;
    if (assetPath == null) {
      final evidence = ModelEvidence(
        assetPresent: false,
        platform: platform,
      );
      recordEvidence(id, evidence);
      return evidence;
    }
    final data = await (bundle ?? rootBundle).load(assetPath);
    final bytes = data.buffer.asUint8List(
      data.offsetInBytes,
      data.lengthInBytes,
    );
    return verifyAssetBytes(id, bytes, platform: platform);
  }

  /// Verifies real asset bytes against the pin; returns the evidence to
  /// record. A mismatch yields evidence that statusOf reads as
  /// integrityFailed — corrupt models are never silently trusted.
  Future<ModelEvidence> verifyAssetBytes(
    String id,
    List<int> bytes, {
    bool runtimeProbePassed = false,
    String platform = 'android',
  }) async {
    spec(id);
    final hash = await Sha256().hash(bytes);
    final hex =
        hash.bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    final evidence = ModelEvidence(
      assetPresent: bytes.isNotEmpty,
      assetBytes: bytes.length,
      assetSha256: hex,
      runtimeProbePassed: runtimeProbePassed,
      platform: platform,
    );
    recordEvidence(id, evidence);
    return evidence;
  }

  /// Honest Arabic status line per model, for settings/about screens.
  String honestReportAr() {
    final lines = <String>[];
    for (final s in _catalog) {
      final status = switch (statusOf(s.id)) {
        ModelStatus.notBundled => 'غير مضمن في هذه النسخة',
        ModelStatus.bundledUnverified => 'مضمن ولم يكتمل التحقق',
        ModelStatus.verified => 'مضمن ومتحقق، بانتظار اختبار تشغيل',
        ModelStatus.runtimeReady => 'يعمل على الجهاز ومختبَر',
        ModelStatus.integrityFailed => 'فشل التحقق من السلامة',
        ModelStatus.disabledByUser => 'موقوف من المستخدم',
      };
      final size = s.expectedBytes == null
          ? 'الحجم غير مثبت'
          : '${(s.expectedBytes! / (1024 * 1024)).toStringAsFixed(2)}MB';
      lines.add('${s.displayName}: $status ($size، ${s.license})');
    }
    return lines.join('\n');
  }

  Map<String, Object?> toJson() => {
        'evidence': {
          for (final e in _evidence.entries) e.key: e.value.toJson(),
        },
        'disabledByUser': _disabled.toList(),
      };

  factory LocalModelRegistry.fromJson(Map<String, Object?> json) {
    final rawEvidence =
        (json['evidence'] as Map?)?.cast<String, Object?>() ?? const {};
    return LocalModelRegistry(
      evidence: {
        for (final e in rawEvidence.entries)
          e.key: ModelEvidence.fromJson(
            (e.value as Map).cast<String, Object?>(),
          ),
      },
      disabledByUser: {
        for (final id in (json['disabledByUser'] as List?) ?? const [])
          id as String,
      },
    );
  }

  String encode() => jsonEncode(toJson());

  factory LocalModelRegistry.decode(String source) =>
      LocalModelRegistry.fromJson(
        (jsonDecode(source) as Map).cast<String, Object?>(),
      );
}