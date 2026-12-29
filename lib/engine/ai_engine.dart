import '../core/models.dart';
import '../platform/native_bridge.dart';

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

class DuplicateFileGroup {
  const DuplicateFileGroup({
    required this.sha256,
    required this.sizeBytes,
    required this.files,
  });

  final String sha256;
  final int sizeBytes;
  final List<DeviceFileEntry> files;

  int get reclaimableBytes =>
      files.length > 1 ? sizeBytes * (files.length - 1) : 0;
}

/// Deterministic on-device heuristics, static permission review, and command routing.
/// These routines do not constitute a general-purpose AI model or malware scanner.
class TurboAiEngine {
  /// Real Link Medic & Parallel-Lane Tuner matching TurboEngine's actual concurrency.
  static AiTunerRecommendation tuneForLink({
    required SpeedProfile profile,
    required PeerDevice? peer,
    required bool isManySmallFiles,
  }) {
    final is5Ghz = peer?.supports5Ghz ?? false;
    // Never invent a link speed when no peer measurement is available.
    final baseMbps = peer?.estimatedMbps ?? 0;
    final streams = profile.maxStreams > 20 ? 20 : profile.maxStreams;
    final chunkKb = isManySmallFiles ? 256 : profile.chunkSizeKb;
    final rawMBps = (baseMbps / 8.0) * 0.72 * profile.peakSpeedMultiplier;
    final predicted = rawMBps <= 0 ? 0.0 : rawMBps.clamp(0.0, 120.0).toDouble();

    final linkKnown = peer != null && baseMbps > 0;
    final diagAr = !linkKnown
        ? 'Link Medic: لم تُقَس سرعة الجهاز الآخر بعد؛ تم اختيار $streams مسارات كحد أقصى، والسرعة المتوقعة ستظهر بعد قياس الرابط.'
        : is5Ghz
            ? 'Link Medic: تم ضبط $streams مسارات تطبيقية متزامنة وحجم شريحة ${chunkKb}KB على رابط 5GHz.'
            : 'Link Medic: رابط 2.4GHz — تم ضبط $streams مساراً تطبيقياً متزامناً بحجم شريحة ${chunkKb}KB.';
    final diagEn = !linkKnown
        ? 'Link Medic: peer link speed is not measured yet; selected up to $streams application lanes. A speed estimate will appear after link measurement.'
        : is5Ghz
            ? 'Link Medic: tuned up to $streams concurrent application lanes with ${chunkKb}KB chunks on a 5GHz link.'
            : 'Link Medic: 2.4GHz link — tuned up to $streams concurrent application lanes with ${chunkKb}KB chunks.';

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

  /// Static APK Permission Audit: analyzes real Android manifest permissions locally.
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

    // This is a permission heuristic only. It does NOT inspect code, signatures,
    // runtime behavior, network traffic, or malware indicators and must never
    // be presented as a clean bill of health.
    final verdictAr = flagged.isEmpty
        ? 'مراجعة الصلاحيات فقط: لم تُرصد الصلاحيات المحددة في قائمة التنبيه. هذا ليس فحص برمجيات خبيثة ولا يثبت أن التطبيق آمن.'
        : 'مراجعة الصلاحيات فقط: رُصدت صلاحيات تستحق المراجعة (${flagged.join("، ")}). هذا ليس حكماً بأن التطبيق خبيث.';
    final verdictEn = flagged.isEmpty
        ? 'Permission review only: no permissions from this limited watchlist were found. This is not a malware scan and does not establish that the app is safe.'
        : 'Permission review only: permissions require review (${flagged.join(", ")}). This is not a malware verdict.';

    return ApkShieldReport(
      appName: appName,
      packageName: packageName,
      trustScore: score,
      verdictAr: verdictAr,
      verdictEn: verdictEn,
      flaggedPermissions: flagged,
    );
  }

  /// Natural Arabic & English Offline Smart Command Router (routes to REAL app actions!).
  static AiCommandAction parseSmartCommand(String rawInput) {
    final text = rawInput.trim().toLowerCase();
    final toVault =
        text.contains('خزن') ||
        text.contains('سري') ||
        text.contains('vault') ||
        text.contains('private');
    final isIphone =
        text.contains('ايفون') ||
        text.contains('آيفون') ||
        text.contains('iphone') ||
        text.contains('ios');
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

    if (isIphone) {
      return const AiCommandAction(
        intentId: 'iphone_bridge',
        summaryAr:
            'تم فهم الأمر: فتح جسر الآيفون (iPhone ↔ Android Bridge) بالباركود الثنائي لنقل الصور والفيديوهات بدون تثبيت تطبيق على الآيفون.',
        summaryEn:
            'Command understood: opening Android ↔ iPhone Dual-QR Bridge for zero-install Safari transfer.',
        actionLabelAr: 'فتح جسر الآيفون الآن 🍎',
        actionLabelEn: 'Open iPhone Bridge 🍎',
        enableHyperTurbo: true,
      );
    }
    if (toVault) {
      return const AiCommandAction(
        intentId: 'vault_route',
        summaryAr:
            'تم فهم الأمر: فتح منتقي الملفات لإرسالها أو استيرادها مشفّرة (AES-256-GCM) داخل خزنة TurboVault الآمنة.',
        summaryEn:
            'Command understood: opening file picker to import or send directly into AES-256-GCM TurboVault.',
        actionLabelAr: 'اختيار ملفات للخزنة الآن 🔒',
        actionLabelEn: 'Pick Files for Vault 🔒',
        routeToVault: true,
        enableHyperTurbo: true,
      );
    }
    if (isClean) {
      return const AiCommandAction(
        intentId: 'duplicate_scan',
        summaryAr:
            'تم فهم الأمر: تشغيل فاحص التكرار الحقيقي (SHA-256) على صورك وفيديوهاتك ومستنداتك للعثور على النسخ المتطابقة 100%.',
        summaryEn:
            'Command understood: running real SHA-256 duplicate file scan on your device media.',
        actionLabelAr: 'بدء فحص التكرار الحقيقي (SHA-256) 🔍',
        actionLabelEn: 'Run Real SHA-256 Duplicate Scan 🔍',
      );
    }
    if (isVideo) {
      return AiCommandAction(
        intentId: 'send_videos',
        summaryAr:
            'تم فهم الأمر: فتح تبويب الفيديوهات بوضع «تربو التربو» (حتى 20 مسارًا تطبيقيًا متزامنًا، ليست قنوات راديو مستقلة) لاختيار وإرسال فيديوهاتك فوراً.',
        summaryEn:
            'Command understood: opening Videos picker in Hyper-Turbo (up to 20 concurrent application lanes, not independent radio channels) to send right away.',
        actionLabelAr: 'اختيار وإرسال الفيديوهات 🔥',
        actionLabelEn: 'Pick & Send Videos 🔥',
        targetPeerHint: isLaptop ? 'PC' : null,
        enableHyperTurbo: true,
      );
    }
    if (isPhoto || isLaptop) {
      return AiCommandAction(
        intentId: 'send_photos',
        summaryAr:
            'تم فهم الأمر: فتح معرض الصور بوضع «تربو التربو» لاختيار صورك الحقيقية وإرسالها عبر الرادار أو المتصفح بدون إنترنت.',
        summaryEn:
            'Command understood: opening Photos picker in Hyper-Turbo to send real photos over offline LAN.',
        actionLabelAr: 'اختيار وإرسال الصور ⚡',
        actionLabelEn: 'Pick & Send Photos ⚡',
        targetPeerHint: isLaptop ? 'PC' : null,
        enableHyperTurbo: true,
      );
    }
    return const AiCommandAction(
      intentId: 'turbo_boost',
      summaryAr:
          'تم تفعيل وضع «تربو التربو» (حتى 20 مسارًا تطبيقيًا متزامنًا، ليست قنوات راديو مستقلة) — اضغط لاختيار ملفاتك الحقيقية وبدء النقل.',
      summaryEn:
          'Hyper-Turbo (up to 20 concurrent application lanes, not independent radio channels) activated — tap to select real files and start sending.',
      actionLabelAr: 'اختيار ملفات للإرسال 🔥',
      actionLabelEn: 'Pick Files to Send 🔥',
      enableHyperTurbo: true,
    );
  }
}
