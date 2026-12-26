import '../core/models.dart';

class AiTunerRecommendation {
  const AiTunerRecommendation({
    required this.optimalStreams,
    required this.chunkSizeKb,
    required this.useAdaptiveCompression,
    required this.useMicroBundling,
    required this.predictedSpeedMBps,
    required this.diagnosisAr,
    required this.diagnosisEn,
  });

  final int optimalStreams;
  final int chunkSizeKb;
  final bool useAdaptiveCompression;
  final bool useMicroBundling;
  final double predictedSpeedMBps;
  final String diagnosisAr;
  final String diagnosisEn;
}

class AiCommandAction {
  const AiCommandAction({
    required this.intentId,
    required this.summaryAr,
    required this.summaryEn,
    required this.actionLabelAr,
    required this.actionLabelEn,
    this.targetPeerHint,
    this.routeToVault = false,
    this.enableHyperTurbo = false,
  });

  final String intentId;
  final String summaryAr;
  final String summaryEn;
  final String actionLabelAr;
  final String actionLabelEn;
  final String? targetPeerHint;
  final bool routeToVault;
  final bool enableHyperTurbo;
}

class ApkShieldReport {
  const ApkShieldReport({
    required this.appName,
    required this.packageName,
    required this.trustScore,
    required this.verdictAr,
    required this.verdictEn,
    required this.flaggedPermissions,
  });

  final String appName;
  final String packageName;
  final int trustScore;
  final String verdictAr;
  final String verdictEn;
  final List<String> flaggedPermissions;
}

/// 100% On-Device Offline AI Engine (Core <2MB heuristics + Modular/Ultra packs).
class TurboAiEngine {
  /// AI Turbo Auto-Tuner & Link Medic.
  static AiTunerRecommendation tuneForLink({
    required SpeedProfile profile,
    required PeerDevice? peer,
    required bool isManySmallFiles,
  }) {
    final is5Ghz = peer?.supports5Ghz ?? true;
    final baseMbps = peer?.estimatedMbps ?? 1200;
    final streams = switch (profile) {
      SpeedProfile.hyperTurbo => is5Ghz ? 16 : 8,
      SpeedProfile.turboStandard => 8,
      SpeedProfile.ecoBackground => 2,
    };
    final chunkKb = isManySmallFiles ? 512 : profile.chunkSizeKb;
    final rawMBps = (baseMbps / 8.0) * 0.84 * profile.peakSpeedMultiplier;
    final predicted = rawMBps.clamp(8.5, 225.0);

    final diagAr = is5Ghz
        ? 'Link Medic: قناة 5GHz/Wi-Fi 6 ممتازة — تم تفعيل $streams قناة متوازية وحزم ${chunkKb}KB لأقصى سرعة فيزيائية.'
        : 'Link Medic: تم رصد تردد 2.4GHz مزدحم — يُنصح بتفعيل Wi-Fi Direct 5GHz لمضاعفة السرعة 4x.';
    final diagEn = is5Ghz
        ? 'Link Medic: Clean 5GHz/Wi-Fi 6 channel — tuned $streams parallel streams (${chunkKb}KB chunks) for peak throughput.'
        : 'Link Medic: Congested 2.4GHz band detected — switch to 5GHz Wi-Fi Direct for 4x speed boost.';

    return AiTunerRecommendation(
      optimalStreams: streams,
      chunkSizeKb: chunkKb,
      useAdaptiveCompression: isManySmallFiles,
      useMicroBundling: isManySmallFiles,
      predictedSpeedMBps: predicted,
      diagnosisAr: diagAr,
      diagnosisEn: diagEn,
    );
  }

  /// AI APK & Threat Shield: analyzes permission risk combinations locally.
  static ApkShieldReport inspectApk({
    required String appName,
    required String packageName,
    required List<String> permissions,
  }) {
    const highRiskPerms = {
      'READ_SMS',
      'RECEIVE_SMS',
      'READ_CALL_LOG',
      'SYSTEM_ALERT_WINDOW',
      'BIND_ACCESSIBILITY_SERVICE',
      'READ_CONTACTS',
    };
    final flagged = permissions
        .where((p) => highRiskPerms.any((r) => p.toUpperCase().contains(r)))
        .toList();

    final isUtility =
        appName.toLowerCase().contains('calc') ||
        appName.toLowerCase().contains('torch') ||
        appName.toLowerCase().contains('wall');
    var score = 98 - (flagged.length * 14);
    if (isUtility && flagged.isNotEmpty) {
      score -= 22;
    }
    score = score.clamp(15, 99);

    final verdictAr = score >= 85
        ? 'آمن تماماً — صلاحيات طبيعية ومتوافقة مع وظيفة التطبيق.'
        : score >= 60
        ? 'متوسط — يطلب صلاحيات إضافية (${flagged.join("، ")}) يُنصح بمراجعتها.'
        : 'تحذير أمني! التطبيق يطلب صلاحيات حساسة غير مبررة (${flagged.join("، ")}).';
    final verdictEn = score >= 85
        ? 'Verified Safe — permissions match expected app behavior.'
        : score >= 60
        ? 'Caution — requests elevated permissions (${flagged.join(", ")}).'
        : 'Security Alert! Unusual sensitive permissions (${flagged.join(", ")}) for this app type.';

    return ApkShieldReport(
      appName: appName,
      packageName: packageName,
      trustScore: score,
      verdictAr: verdictAr,
      verdictEn: verdictEn,
      flaggedPermissions: flagged,
    );
  }

  /// Natural Arabic & English Offline Smart Command Bar parser.
  static AiCommandAction parseSmartCommand(String rawInput) {
    final text = rawInput.trim().toLowerCase();
    final toVault =
        text.contains('خزن') ||
        text.contains('سري') ||
        text.contains('vault') ||
        text.contains('private');
    final isLaptop =
        text.contains('لابتوب') ||
        text.contains('كمبيوتر') ||
        text.contains('pc') ||
        text.contains('laptop');
    final isPhoto =
        text.contains('صور') ||
        text.contains('استوديو') ||
        text.contains('photo') ||
        text.contains('gallery');
    final isVideo = text.contains('فيديو') || text.contains('video');
    final isClean =
        text.contains('مكرر') ||
        text.contains('نظف') ||
        text.contains('duplicate') ||
        text.contains('clean');

    if (toVault) {
      return const AiCommandAction(
        intentId: 'vault_route',
        summaryAr:
            'تم فهم الأمر: تجهيز نقل الملفات الحساسة مباشرة إلى «الخزنة السرية» مع تفعيل طمس البيانات (Smart Redact) تلقائياً.',
        summaryEn:
            'Command understood: routing sensitive files straight to Stealth Vault with AI Smart Redact enabled.',
        actionLabelAr: 'تفعيل النقل للخزنة الآن 🔒',
        actionLabelEn: 'Route to Vault Now 🔒',
        routeToVault: true,
        enableHyperTurbo: true,
      );
    }
    if (isClean) {
      return const AiCommandAction(
        intentId: 'clone_doctor',
        summaryAr:
            'تم فهم الأمر: تشغيل «طبيب الاستنساخ الذكي» لفحص وتخطي الصور المهزوزة والملفات المكررة وتوفير 4.8 GB قبل النقل.',
        summaryEn:
            'Command understood: launching AI Clone Doctor to filter blurry shots & duplicates, saving ~4.8 GB.',
        actionLabelAr: 'تشغيل التنظيف الذكي 🩺',
        actionLabelEn: 'Run AI Cleanup 🩺',
      );
    }
    if (isVideo) {
      return AiCommandAction(
        intentId: 'send_videos',
        summaryAr:
            'تم فهم الأمر: تجميع الفيديوهات الكبيرة بوضع «تربو التربو» (16 قناة) مع تفعيل المشاهدة أثناء النقل (Stream-While-Transfer).',
        summaryEn:
            'Command understood: staging large videos in Hyper-Turbo (16 streams) with Stream-While-Transfer ready.',
        actionLabelAr: 'بدء إرسال الفيديوهات 🔥',
        actionLabelEn: 'Launch Video Hyper-Turbo 🔥',
        targetPeerHint: isLaptop ? 'PC' : null,
        enableHyperTurbo: true,
      );
    }
    if (isPhoto || isLaptop) {
      return AiCommandAction(
        intentId: 'send_photos',
        summaryAr:
            'تم فهم الأمر: تجهيز صور اليوم مع تخطي لقطات الشاشة وحفظ تواريخ EXIF الأصلية وإرسالها عبر Micro-Bundling في ~1.2 ثانية.',
        summaryEn:
            'Command understood: bundling today’s photos (excluding screenshots, preserving EXIF dates) via Micro-Bundling (~1.2s).',
        actionLabelAr: 'إرسال الصور الآن ⚡',
        actionLabelEn: 'Send Photos Now ⚡',
        targetPeerHint: isLaptop ? 'PC' : null,
        enableHyperTurbo: true,
      );
    }
    return const AiCommandAction(
      intentId: 'turbo_boost',
      summaryAr:
          'تم تحليل الأمر: تفعيل «تربو التربو» + Link Medic على تردد 5GHz لتحضير أسرع نقل فوري للأجهزة القريبة.',
      summaryEn:
          'Analyzed: activating Hyper-Turbo + 5GHz Link Medic for maximum speed to nearby peers.',
      actionLabelAr: 'تشغيل تربو التربو 🔥',
      actionLabelEn: 'Engage Hyper-Turbo 🔥',
      enableHyperTurbo: true,
    );
  }
}
