/// Points 33 + 34 — feature acceptance gate and two-device measurements.
///
/// Point 33: no feature is accepted on the strength of a class, a screen,
/// or a name. Every feature must present passing evidence for every gate
/// stage, and the CI evidence must belong to the exact candidate commit.
/// A protocol unit on its own therefore stays *partial* until integration,
/// failure, security, performance, and real-device evidence exist.
///
/// Point 34: no release without measurements from two distinct physical
/// devices: every channel tier measured, zero cellular bytes *measured*
/// (an unmeasured counter proves nothing), integrity verified, resume
/// after interruption proven, and temperatures within bounds.
///
/// This unit only judges evidence; it fabricates none. Missing, failed,
/// stale, or mismatched evidence blocks with an Arabic reason per gap.
library;

/// Gate stages every feature must pass, in order.
enum GateStage {
  designLicense,
  unit,
  integration,
  failureInterruption,
  securityLeak,
  performanceHeat,
  realDevice,
  ciGreen,
  documentation,
}

extension GateStageAr on GateStage {
  String get labelAr => switch (this) {
        GateStage.designLicense => 'تصميم وترخيص',
        GateStage.unit => 'اختبار وحدة',
        GateStage.integration => 'تكامل واجهة ومحرك',
        GateStage.failureInterruption => 'فشل وانقطاع واستئناف',
        GateStage.securityLeak => 'أمان وتسريب',
        GateStage.performanceHeat => 'أداء وحرارة',
        GateStage.realDevice => 'جهاز حقيقي',
        GateStage.ciGreen => 'CI ناجح على نفس الـcommit',
        GateStage.documentation => 'توثيق',
      };

  /// Stages that can never be waived, whatever the deadline.
  bool get unwaivable => switch (this) {
        GateStage.securityLeak ||
        GateStage.realDevice ||
        GateStage.ciGreen =>
          true,
        _ => false,
      };
}

/// One piece of evidence for one stage of one feature.
class StageEvidence {
  const StageEvidence({
    required this.stage,
    required this.passed,
    required this.commitSha,
    required this.recordedAt,
    this.runId,
    this.deviceModel,
    this.note,
  });

  final GateStage stage;
  final bool passed;

  /// Commit the evidence was produced on.
  final String commitSha;
  final DateTime recordedAt;

  /// CI run identifier, required for [GateStage.ciGreen].
  final String? runId;

  /// Physical device model, required for [GateStage.realDevice].
  final String? deviceModel;
  final String? note;
}

/// A documented, expiring waiver for a waivable stage.
class StageWaiver {
  const StageWaiver({
    required this.stage,
    required this.reasonAr,
    required this.approvedBy,
    required this.expiresAt,
  });

  final GateStage stage;
  final String reasonAr;
  final String approvedBy;
  final DateTime expiresAt;
}

/// Everything known about one checklist feature.
class FeatureSubmission {
  const FeatureSubmission({
    required this.point,
    required this.nameAr,
    required this.evidence,
    this.waivers = const [],
  });

  /// Checklist point number (1..40).
  final int point;
  final String nameAr;
  final List<StageEvidence> evidence;
  final List<StageWaiver> waivers;
}

enum GateVerdict { accepted, blocked }

class FeatureDecision {
  const FeatureDecision(this.verdict, this.blockersAr,
      {this.waivedAr = const []});

  final GateVerdict verdict;

  /// One Arabic reason per missing/failed/stale/mismatched stage.
  final List<String> blockersAr;

  /// Stages accepted only through a live waiver, named openly.
  final List<String> waivedAr;

  bool get accepted => verdict == GateVerdict.accepted;
}

/// Judges feature submissions against a release candidate commit.
class FeatureAcceptanceGate {
  const FeatureAcceptanceGate({
    required this.candidateCommit,
    required this.candidateAt,
    this.maxEvidenceAge = const Duration(days: 14),
  });

  final String candidateCommit;
  final DateTime candidateAt;

  /// Evidence older than this relative to the candidate is stale: the
  /// code it proved is not the code being released.
  final Duration maxEvidenceAge;

  FeatureDecision judge(FeatureSubmission feature) {
    final blockers = <String>[];
    final waived = <String>[];
    if (feature.point < 1 || feature.point > 40) {
      blockers.add('رقم نقطة خارج الكشف: ${feature.point}');
    }
    for (final stage in GateStage.values) {
      final problem = _stageProblem(feature, stage);
      if (problem == null) continue;
      final waiver = _liveWaiver(feature, stage);
      if (waiver != null && !stage.unwaivable) {
        waived.add('${stage.labelAr}: ${waiver.reasonAr}');
      } else {
        blockers.add(problem);
      }
    }
    return FeatureDecision(
      blockers.isEmpty ? GateVerdict.accepted : GateVerdict.blocked,
      List.unmodifiable(blockers),
      waivedAr: List.unmodifiable(waived),
    );
  }

  StageWaiver? _liveWaiver(FeatureSubmission feature, GateStage stage) {
    for (final w in feature.waivers) {
      if (w.stage == stage &&
          w.reasonAr.trim().isNotEmpty &&
          w.approvedBy.trim().isNotEmpty &&
          w.expiresAt.isAfter(candidateAt)) {
        return w;
      }
    }
    return null;
  }

  /// Null when the stage has valid passing evidence.
  String? _stageProblem(FeatureSubmission feature, GateStage stage) {
    final records = feature.evidence.where((e) => e.stage == stage).toList();
    if (records.isEmpty) {
      return 'نقطة ${feature.point}: لا دليل على مرحلة ${stage.labelAr}';
    }
    // The newest record speaks; an old pass never overrides a new failure.
    records.sort((a, b) => b.recordedAt.compareTo(a.recordedAt));
    final latest = records.first;
    if (!latest.passed) {
      return 'نقطة ${feature.point}: مرحلة ${stage.labelAr} فاشلة';
    }
    if (candidateAt.difference(latest.recordedAt) > maxEvidenceAge) {
      return 'نقطة ${feature.point}: دليل ${stage.labelAr} قديم '
          'ولا يثبت الكود الحالي';
    }
    if (latest.recordedAt.isAfter(candidateAt)) {
      return 'نقطة ${feature.point}: دليل ${stage.labelAr} '
          'بتاريخ بعد المرشح للإصدار';
    }
    if (stage == GateStage.ciGreen) {
      if (latest.commitSha != candidateCommit) {
        return 'نقطة ${feature.point}: CI الناجح على commit آخر '
            'غير المرشح للإصدار';
      }
      if (latest.runId == null || latest.runId!.trim().isEmpty) {
        return 'نقطة ${feature.point}: CI بلا رقم تشغيل يمكن الرجوع له';
      }
    }
    if (stage == GateStage.realDevice &&
        (latest.deviceModel == null || latest.deviceModel!.trim().isEmpty)) {
      return 'نقطة ${feature.point}: دليل الجهاز الحقيقي بلا اسم جهاز';
    }
    return null;
  }

  /// Release verdict over the whole checklist: every submitted feature
  /// accepted, and no checklist point silently absent.
  ReleaseDecision judgeRelease(
    List<FeatureSubmission> features, {
    required Set<int> checklistPoints,
  }) {
    final blockers = <String>[];
    final submitted = <int>{};
    for (final feature in features) {
      if (!submitted.add(feature.point)) {
        blockers.add('نقطة ${feature.point} مقدمة مرتين');
        continue;
      }
      final decision = judge(feature);
      blockers.addAll(decision.blockersAr);
    }
    for (final point in checklistPoints.difference(submitted)) {
      blockers.add('نقطة $point غائبة من التقديم أصلًا');
    }
    return ReleaseDecision(
      blockers.isEmpty ? GateVerdict.accepted : GateVerdict.blocked,
      List.unmodifiable(blockers),
    );
  }
}

class ReleaseDecision {
  const ReleaseDecision(this.verdict, this.blockersAr);
  final GateVerdict verdict;
  final List<String> blockersAr;
  bool get accepted => verdict == GateVerdict.accepted;
}

// ---------------------------------------------------------------------------
// Point 34 — two-device measurements.
// ---------------------------------------------------------------------------

enum DeviceRole { sender, receiver }

/// One measured channel tier on one device pair run.
class ChannelTierMeasurement {
  const ChannelTierMeasurement({
    required this.channels,
    required this.megaBytesPerSecond,
    required this.p95RttMs,
    required this.maxTempCelsius,
  });

  final int channels;
  final double megaBytesPerSecond;
  final double p95RttMs;
  final double maxTempCelsius;
}

/// A full transfer measurement reported by one physical device.
class DeviceMeasurement {
  const DeviceMeasurement({
    required this.deviceId,
    required this.model,
    required this.osVersion,
    required this.role,
    required this.appBuild,
    required this.measuredAt,
    required this.tiers,
    required this.cellularBytes,
    required this.integrityVerified,
    required this.resumeAfterInterruptionVerified,
    required this.completed,
  });

  /// Stable per-device identifier; two reports from one device are not
  /// two devices.
  final String deviceId;
  final String model;
  final String osVersion;
  final DeviceRole role;

  /// App build measured; both devices must run the release candidate.
  final String appBuild;
  final DateTime measuredAt;
  final List<ChannelTierMeasurement> tiers;

  /// Measured cellular bytes during transfer. Null = unmeasured, which
  /// proves nothing and blocks the zero-data claim.
  final int? cellularBytes;
  final bool integrityVerified;
  final bool resumeAfterInterruptionVerified;
  final bool completed;
}

class TwoDeviceDecision {
  const TwoDeviceDecision(this.verdict, this.blockersAr);
  final GateVerdict verdict;
  final List<String> blockersAr;
  bool get accepted => verdict == GateVerdict.accepted;
}

/// Judges whether two-device measurements are release-grade.
class TwoDeviceMeasurementGate {
  const TwoDeviceMeasurementGate({
    required this.candidateBuild,
    required this.candidateAt,
    this.requiredTiers = const [4, 8, 12, 16, 20],
    this.maxTempCelsius = 45,
    this.maxAge = const Duration(days: 14),
  });

  final String candidateBuild;
  final DateTime candidateAt;
  final List<int> requiredTiers;
  final double maxTempCelsius;
  final Duration maxAge;

  TwoDeviceDecision judge(List<DeviceMeasurement> reports) {
    final blockers = <String>[];
    final deviceIds = reports.map((r) => r.deviceId).toSet();
    if (deviceIds.length < 2) {
      blockers.add('القياسات من جهاز واحد؛ المطلوب جهازان حقيقيان مختلفان');
    }
    final roles = reports.map((r) => r.role).toSet();
    if (!roles.contains(DeviceRole.sender) ||
        !roles.contains(DeviceRole.receiver)) {
      blockers.add('لا يوجد قياس مرسل ومستقبل معًا');
    }
    for (final report in reports) {
      blockers.addAll(_reportProblems(report));
    }
    return TwoDeviceDecision(
      blockers.isEmpty ? GateVerdict.accepted : GateVerdict.blocked,
      List.unmodifiable(blockers),
    );
  }

  List<String> _reportProblems(DeviceMeasurement r) {
    final problems = <String>[];
    final roleAr = r.role == DeviceRole.sender ? 'مرسل' : 'مستقبل';
    final who = '${r.model} ($roleAr)';
    if (r.appBuild != candidateBuild) {
      problems.add('$who: القياس على بناء غير المرشح للإصدار');
    }
    if (candidateAt.difference(r.measuredAt) > maxAge ||
        r.measuredAt.isAfter(candidateAt)) {
      problems.add('$who: قياس قديم أو بتاريخ غير صالح');
    }
    if (!r.completed) {
      problems.add('$who: النقل لم يكتمل في القياس');
    }
    if (!r.integrityVerified) {
      problems.add('$who: سلامة الملفات غير متحقق منها بعد النقل');
    }
    if (!r.resumeAfterInterruptionVerified) {
      problems.add('$who: الاستئناف بعد القطع غير مثبت');
    }
    if (r.cellularBytes == null) {
      problems.add('$who: بايتات الباقة غير مقاسة؛ صفر باقة غير مثبت');
    } else if (r.cellularBytes! > 0) {
      problems.add('$who: استُهلك ${r.cellularBytes} بايت من الباقة');
    }
    final measured = {for (final t in r.tiers) t.channels: t};
    for (final tier in requiredTiers) {
      final t = measured[tier];
      if (t == null) {
        problems.add('$who: لا قياس لعدد مسارات تطبيقية $tier');
        continue;
      }
      if (t.megaBytesPerSecond <= 0) {
        problems.add('$who: سرعة غير موجبة عند $tier مسار تطبيقي');
      }
      if (t.p95RttMs <= 0) {
        problems.add('$who: زمن استجابة غير مقاس عند $tier مسار تطبيقي');
      }
      if (t.maxTempCelsius > maxTempCelsius) {
        problems.add('$who: حرارة ${t.maxTempCelsius}° عند $tier مسار تطبيقي '
            'فوق الحد $maxTempCelsius°');
      }
    }
    return problems;
  }
}