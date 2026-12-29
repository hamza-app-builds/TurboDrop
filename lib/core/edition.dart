/// Defines the two official TurboDrop distribution editions:
/// - [TurboDropEdition.lite]: Lightweight core app with instant built-in AI (<2MB)
///   and optional one-tap On-Demand AI Pack downloads.
/// - [TurboDropEdition.ultra]: All-in-One bundled APK/build with every AI vision,
///   OCR, Face-Pick, Smart Redact, and audio/document pack pre-installed offline.
enum TurboDropEdition {
  lite,
  ultra;

  static TurboDropEdition fromEnv() {
    const raw = String.fromEnvironment(
      'TURBODROP_EDITION',
      defaultValue: 'ultra',
    );
    return raw.toLowerCase() == 'lite'
        ? TurboDropEdition.lite
        : TurboDropEdition.ultra;
  }

  bool get isUltra => this == TurboDropEdition.ultra;
  bool get isLite => this == TurboDropEdition.lite;

  String get badgeEn => isUltra ? 'ULTRA ALL-IN-ONE' : 'LITE EDITION';
  String get badgeAr => isUltra ? 'النسخة الكاملة ULTRA' : 'النسخة الخفيفة LITE';
}

class AiPackModel {
  const AiPackModel({
    required this.id,
    required this.titleAr,
    required this.titleEn,
    required this.descAr,
    required this.descEn,
    required this.sizeMb,
    required this.featuresAr,
    required this.featuresEn,
    required this.isCoreBuiltIn,
    required this.isInstalled,
    this.downloadProgress = 0.0,
    this.isDownloading = false,
  });

  final String id;
  final String titleAr;
  final String titleEn;
  final String descAr;
  final String descEn;
  final double sizeMb;
  final List<String> featuresAr;
  final List<String> featuresEn;
  final bool isCoreBuiltIn;
  final bool isInstalled;
  final double downloadProgress;
  final bool isDownloading;

  AiPackModel copyWith({
    bool? isInstalled,
    double? downloadProgress,
    bool? isDownloading,
  }) {
    return AiPackModel(
      id: id,
      titleAr: titleAr,
      titleEn: titleEn,
      descAr: descAr,
      descEn: descEn,
      sizeMb: sizeMb,
      featuresAr: featuresAr,
      featuresEn: featuresEn,
      isCoreBuiltIn: isCoreBuiltIn,
      isInstalled: isInstalled ?? this.isInstalled,
      downloadProgress: downloadProgress ?? this.downloadProgress,
      isDownloading: isDownloading ?? this.isDownloading,
    );
  }
}

List<AiPackModel> buildInitialAiPacks(TurboDropEdition edition) {
  final bundled = edition.isUltra;
  return [
    const AiPackModel(
      id: 'core_turbo_ai',
      titleAr: 'الذكاء الأساسي الفوري (مدمج دائماً)',
      titleEn: 'Core Turbo AI (Always Built-in)',
      descAr:
          'مُحسّن سرعة تربو التربو، طبيب الشبكة، درع فحص APK، طبيب الاستنساخ، والتوافق التلقائي.',
      descEn:
          'Hyper-Turbo auto-tuner, Link Medic, APK Threat Shield, Clone Doctor & Smart Format Compatibility.',
      sizeMb: 1.8,
      featuresAr: [
        'ضبط المسارات التطبيقية المتزامنة (حتى 20) بقواعد قياس حتمية',
        'تشخيص رابط الشبكة المحلية بقواعد قياس حتمية',
        'AI APK & Threat Shield',
        'AI Phone Clone Doctor',
        'Predictive Zero-Tap Drop',
      ],
      featuresEn: [
        'Application-lane tuning (up to 20) by deterministic measurement rules',
        'Local-link diagnostics by deterministic measurement rules',
        'AI APK & Threat Shield',
        'AI Phone Clone Doctor',
        'Predictive Zero-Tap Drop',
      ],
      isCoreBuiltIn: true,
      isInstalled: true,
      downloadProgress: 1.0,
    ),
    AiPackModel(
      id: 'vision_pack',
      titleAr: 'حزمة الرؤية والخصوصية الذكية (أوفلاين)',
      titleEn: 'On-Device Vision & Privacy Pack',
      descAr:
          'التقاط صور شخص بالوجه، طمس البيانات الحساسة تلقائياً، فلتر الصور المهزوزة، وقراءة النصوص OCR.',
      descEn:
          'AI Face-Pick Share, Smart Redact auto-blur, Blurry Photo Cleaner & Arabic/English OCR.',
      sizeMb: 28.5,
      featuresAr: [
        'AI Face-Pick Share (تجميع صور أي شخص)',
        'AI Smart Redact (طمس البطاقات والأرقام)',
        'AI Photo Cleaner (أفضل لقطة وتخطي المهزوز)',
        'OCR عربي وإنجليزي للبحث داخل الصور',
      ],
      featuresEn: [
        'AI Face-Pick Share (cluster by person)',
        'AI Smart Redact (auto-blur IDs & cards)',
        'AI Photo Cleaner (best shot selection)',
        'Offline Arabic & English OCR Search',
      ],
      isCoreBuiltIn: false,
      isInstalled: bundled,
      downloadProgress: bundled ? 1.0 : 0.0,
    ),
    AiPackModel(
      id: 'audio_doc_pack',
      titleAr: 'حزمة الصوت والمستندات الذكية (أوفلاين)',
      titleEn: 'Local Audio & Document Brain Pack',
      descAr:
          'تلخيص ملفات PDF والمستندات محلياً، تفريغ الصوتيات والفيديو لنص، والفرز التلقائي الذكي.',
      descEn:
          'Offline PDF/Doc summarizer, local speech-to-text transcription & smart inbox organizer.',
      sizeMb: 34.0,
      featuresAr: [
        'تلخيص المستندات والـ PDF في 5 نقاط',
        'تفريغ التسجيلات الصوتية والفيديو لنص',
        'الترجمة السريعة أوفلاين (عربي ⇄ إنجليزي)',
      ],
      featuresEn: [
        '5-bullet PDF & Document summaries',
        'On-device Audio/Video Speech-to-Text',
        'Offline Quick Translate (AR ⇄ EN)',
      ],
      isCoreBuiltIn: false,
      isInstalled: bundled,
      downloadProgress: bundled ? 1.0 : 0.0,
    ),
    AiPackModel(
      id: 'neural_shrink_pack',
      titleAr: 'حزمة الضغط الإدراكي والتحويل الذكي',
      titleEn: 'Neural Perceptual Shrink & Transcode Pack',
      descAr:
          'تقليل حجم الفيديوهات الضخمة بنسبة 60% مع الحفاظ على وضوح الوجوه + تحويل HEIC تلقائياً.',
      descEn:
          'Shrink 4K videos up to 60% preserving facial sharpness + automatic HEIC/MOV transcoding.',
      sizeMb: 19.2,
      featuresAr: [
        'AI Smart Shrink (توفير مساحة ذكي اختياري)',
        'تحويل HEIC/MOV التلقائي حسب الجهاز المستقبل',
      ],
      featuresEn: [
        'Optional AI Smart Shrink (up to 60% smaller)',
        'Auto HEIC/MOV device-aware transcoding',
      ],
      isCoreBuiltIn: false,
      isInstalled: bundled,
      downloadProgress: bundled ? 1.0 : 0.0,
    ),
  ];
}
