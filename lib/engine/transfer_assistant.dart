/// Point 14 — transfer assistant (protocol unit, no platform calls).
///
/// Local, explainable advice before and during a transfer:
/// interruption-risk prediction from measured link conditions, file
/// prioritisation, duplicate detection (exact + perceptual), and a
/// compression suggestion. It only *suggests*: nothing is deleted,
/// skipped, or compressed without the user's explicit confirmation,
/// and no number is invented — unknown inputs stay unknown and lower
/// the confidence instead of being guessed.
library;

import 'dart:math' as math;

import 'transfer_memory.dart' show TransferKind, kindForFileName;

/// One file offered for sending. [contentHash] and [perceptualHash]
/// are optional; without them duplicate detection degrades honestly
/// to name+size matching and says so.
class AssistantFile {
  const AssistantFile({
    required this.name,
    required this.bytes,
    this.contentHash,
    this.perceptualHash,
    this.pinned = false,
    this.deadline,
  });

  final String name;
  final int bytes;
  final String? contentHash;

  /// 64-bit perceptual hash for images/video frames, when available.
  final int? perceptualHash;

  /// User marked this file as important: it goes first.
  final bool pinned;
  final DateTime? deadline;

  TransferKind get kind => kindForFileName(name);
}

/// Measured link/device conditions. Every field is nullable: an
/// unmeasured value must not be treated as a healthy one.
class LinkConditions {
  const LinkConditions({
    this.rssiDbm,
    this.rttMs,
    this.lossRate,
    this.throughputSamplesMbps = const [],
    this.batteryPercent,
    this.charging,
    this.thermalLevel,
    this.remainingBytes,
  });

  final int? rssiDbm;
  final double? rttMs;

  /// Packet loss fraction 0..1.
  final double? lossRate;

  /// Recent measured throughput, oldest first.
  final List<double> throughputSamplesMbps;
  final int? batteryPercent;
  final bool? charging;

  /// 0 (cool) .. 1 (throttling), when the platform reports it.
  final double? thermalLevel;
  final int? remainingBytes;
}

enum RiskLevel { low, medium, high, unknown }

class InterruptionForecast {
  const InterruptionForecast({
    required this.level,
    required this.risk,
    required this.confidence,
    required this.reasonsAr,
    required this.adviceAr,
  });

  final RiskLevel level;

  /// 0..1 estimated interruption risk; null when nothing was measured.
  final double? risk;

  /// 0..1 share of inputs that were actually measured.
  final double confidence;
  final List<String> reasonsAr;
  final List<String> adviceAr;
}

enum DuplicateKind { exact, sameNameAndSize, nearIdentical }

class DuplicateGroup {
  const DuplicateGroup({
    required this.kind,
    required this.files,
    required this.wastedBytes,
  });

  final DuplicateKind kind;
  final List<AssistantFile> files;

  /// Bytes saved if the user confirms keeping only the first copy.
  final int wastedBytes;
}

class CompressionSuggestion {
  const CompressionSuggestion({
    required this.file,
    required this.suggested,
    required this.estimatedSavingFraction,
    required this.reasonAr,
  });

  final AssistantFile file;
  final bool suggested;

  /// Typical saving range midpoint for the type; a suggestion only —
  /// the real ratio is measured by the compression preview (point 39).
  final double estimatedSavingFraction;
  final String reasonAr;
}

class AssistantPlan {
  const AssistantPlan({
    required this.orderedFiles,
    required this.forecast,
    required this.duplicates,
    required this.compression,
    required this.totalBytes,
    required this.estimatedSeconds,
    required this.notesAr,
  });

  /// Suggested send order: pinned, urgent, quick wins, then the rest;
  /// suspected duplicates last (never removed automatically).
  final List<AssistantFile> orderedFiles;
  final InterruptionForecast forecast;
  final List<DuplicateGroup> duplicates;
  final List<CompressionSuggestion> compression;
  final int totalBytes;

  /// From measured throughput only; null when unmeasured.
  final double? estimatedSeconds;
  final List<String> notesAr;
}

class TransferAssistant {
  const TransferAssistant();

  /// Hamming distance at or below which two perceptual hashes are
  /// treated as near-identical media.
  static const int nearDuplicateMaxDistance = 6;

  /// Files smaller than this are not worth compressing.
  static const int compressionMinBytes = 256 * 1024;

  InterruptionForecast forecast(LinkConditions c) {
    final reasons = <String>[];
    final advice = <String>[];
    var measured = 0;
    const totalInputs = 6;
    var risk = 0.0;

    if (c.rssiDbm != null) {
      measured++;
      if (c.rssiDbm! <= -80) {
        risk += 0.35;
        reasons.add('إشارة الواي فاي ضعيفة جدًا (${c.rssiDbm} dBm)');
        advice.add('قرّب الجهازين من بعض قبل الملفات الكبيرة');
      } else if (c.rssiDbm! <= -70) {
        risk += 0.18;
        reasons.add('إشارة الواي فاي ضعيفة (${c.rssiDbm} dBm)');
      }
    }
    if (c.lossRate != null) {
      measured++;
      if (c.lossRate! >= 0.08) {
        risk += 0.3;
        reasons.add('فقد حزم عالٍ (${(c.lossRate! * 100).round()}٪)');
        advice.add('قلّل عدد المسارات التطبيقية وفعّل نقاط الحفظ المتكررة');
      } else if (c.lossRate! >= 0.03) {
        risk += 0.15;
        reasons.add('فقد حزم ملحوظ (${(c.lossRate! * 100).round()}٪)');
      }
    }
    if (c.rttMs != null) {
      measured++;
      if (c.rttMs! >= 250) {
        risk += 0.15;
        reasons.add('زمن استجابة عالٍ (${c.rttMs!.round()}ms)');
      } else if (c.rttMs! >= 120) {
        risk += 0.07;
        reasons.add('زمن استجابة مرتفع (${c.rttMs!.round()}ms)');
      }
    }
    if (c.throughputSamplesMbps.length >= 3) {
      measured++;
      final s = c.throughputSamplesMbps;
      final first = s.first;
      final last = s.last;
      if (first > 0 && last < first * 0.5) {
        risk += 0.2;
        reasons.add('السرعة بتنهار أثناء النقل');
        advice.add('ابعت الملفات المهمة والصغيرة الأول');
      }
    }
    if (c.batteryPercent != null) {
      measured++;
      if (c.batteryPercent! < 15 && c.charging != true) {
        risk += 0.2;
        reasons.add('بطارية منخفضة (${c.batteryPercent}٪) بلا شحن');
        advice.add('وصّل الشاحن أو أجل الملفات الكبيرة');
      }
    }
    if (c.thermalLevel != null) {
      measured++;
      if (c.thermalLevel! >= 0.75) {
        risk += 0.18;
        reasons.add('حرارة الجهاز عالية');
        advice.add('سيب الجهاز يبرد أو قلّل المسارات التطبيقية');
      }
    }

    final confidence = measured / totalInputs;
    if (measured == 0) {
      return const InterruptionForecast(
        level: RiskLevel.unknown,
        risk: null,
        confidence: 0,
        reasonsAr: ['لا قياسات متاحة للحكم على ثبات الاتصال'],
        adviceAr: ['ابدأ بملف صغير للقياس قبل الحزمة الكبيرة'],
      );
    }
    risk = math.min(1.0, risk);
    final level = risk >= 0.5
        ? RiskLevel.high
        : risk >= 0.25
            ? RiskLevel.medium
            : RiskLevel.low;
    if (level == RiskLevel.low && reasons.isEmpty) {
      reasons.add('الاتصال مستقر حسب القياسات الحالية');
    }
    if (level == RiskLevel.high) {
      advice.add('الاستئناف ونقاط الحفظ مفعّلة، فالانقطاع لا يضيّع الشغل');
    }
    return InterruptionForecast(
      level: level,
      risk: risk,
      confidence: confidence,
      reasonsAr: reasons,
      adviceAr: advice,
    );
  }

  List<DuplicateGroup> findDuplicates(List<AssistantFile> files) {
    final groups = <DuplicateGroup>[];
    final claimed = <AssistantFile>{};

    void addGroup(DuplicateKind kind, List<AssistantFile> members) {
      if (members.length < 2) return;
      final fresh = members.where((f) => !claimed.contains(f)).toList();
      if (fresh.length < 2) return;
      claimed.addAll(fresh);
      final wasted =
          fresh.skip(1).fold<int>(0, (sum, f) => sum + f.bytes);
      groups.add(DuplicateGroup(
        kind: kind,
        files: fresh,
        wastedBytes: wasted,
      ));
    }

    // Exact: same content hash.
    final byHash = <String, List<AssistantFile>>{};
    for (final f in files) {
      final h = f.contentHash;
      if (h != null && h.isNotEmpty) byHash.putIfAbsent(h, () => []).add(f);
    }
    for (final group in byHash.values) {
      addGroup(DuplicateKind.exact, group);
    }

    // Near-identical media: perceptual hash within threshold.
    final withPhash =
        files.where((f) => f.perceptualHash != null).toList();
    for (var i = 0; i < withPhash.length; i++) {
      final cluster = <AssistantFile>[withPhash[i]];
      for (var j = i + 1; j < withPhash.length; j++) {
        final d = _hamming(
          withPhash[i].perceptualHash!,
          withPhash[j].perceptualHash!,
        );
        if (d <= nearDuplicateMaxDistance) cluster.add(withPhash[j]);
      }
      addGroup(DuplicateKind.nearIdentical, cluster);
    }

    // Weak signal: same name and size, no hash to prove it.
    final byNameSize = <String, List<AssistantFile>>{};
    for (final f in files) {
      byNameSize
          .putIfAbsent('${f.name.toLowerCase()}|${f.bytes}', () => [])
          .add(f);
    }
    for (final group in byNameSize.values) {
      addGroup(DuplicateKind.sameNameAndSize, group);
    }

    return groups;
  }

  static int _hamming(int a, int b) {
    var x = a ^ b;
    var count = 0;
    while (x != 0) {
      count += x & 1;
      x = x >>> 1;
    }
    return count;
  }

  CompressionSuggestion compressionFor(AssistantFile f) {
    final ext = f.name.contains('.')
        ? f.name.split('.').last.toLowerCase()
        : '';
    const alreadyCompressed = {
      'jpg', 'jpeg', 'png', 'webp', 'heic', 'gif', 'mp3', 'm4a',
      'aac', 'ogg', 'opus', 'flac', 'mp4', 'mkv', 'mov', 'webm',
      'zip', '7z', 'rar', 'gz', 'bz2', 'xz', 'apk', 'apks', 'xapk',
      'obb', 'pdf',
    };
    const compressible = {
      'txt': 0.7, 'log': 0.75, 'csv': 0.7, 'json': 0.65, 'xml': 0.7,
      'bmp': 0.8, 'wav': 0.45, 'tar': 0.4, 'iso': 0.3, 'bin': 0.3,
      'docx': 0.15, 'xlsx': 0.2, 'pptx': 0.15, 'odt': 0.15,
    };
    if (alreadyCompressed.contains(ext)) {
      return CompressionSuggestion(
        file: f,
        suggested: false,
        estimatedSavingFraction: 0,
        reasonAr: 'الصيغة مضغوطة أصلًا، الضغط لن يفيد',
      );
    }
    final saving = compressible[ext];
    if (saving == null) {
      return CompressionSuggestion(
        file: f,
        suggested: false,
        estimatedSavingFraction: 0,
        reasonAr: 'لا توقع موثوق لتوفير الضغط لهذا النوع',
      );
    }
    if (f.bytes < compressionMinBytes) {
      return CompressionSuggestion(
        file: f,
        suggested: false,
        estimatedSavingFraction: saving,
        reasonAr: 'الملف صغير، وقت الضغط أغلى من التوفير',
      );
    }
    return CompressionSuggestion(
      file: f,
      suggested: true,
      estimatedSavingFraction: saving,
      reasonAr: 'متوقع توفير حوالي ${(saving * 100).round()}٪ '
          'ويُقاس فعليًا قبل الإرسال',
    );
  }

  /// Priority score: higher sends earlier. Explainable parts only.
  double priorityScore(AssistantFile f, {DateTime? now}) {
    var score = 0.0;
    if (f.pinned) score += 1000;
    final deadline = f.deadline;
    if (deadline != null) {
      final hours =
          deadline.difference(now ?? DateTime.now()).inMinutes / 60;
      if (hours <= 0) {
        score += 500;
      } else if (hours < 24) {
        score += 500 * (1 - hours / 24);
      }
    }
    // Quick wins first: small files complete early and prove the link.
    if (f.bytes <= 1024 * 1024) {
      score += 50;
    } else if (f.bytes <= 16 * 1024 * 1024) {
      score += 25;
    }
    // Documents usually matter before bulk media.
    if (f.kind == TransferKind.documents) score += 20;
    return score;
  }

  AssistantPlan plan(
    List<AssistantFile> files,
    LinkConditions conditions, {
    DateTime? now,
  }) {
    final forecastResult = forecast(conditions);
    final duplicates = findDuplicates(files);
    final duplicateTail = <AssistantFile>{
      for (final g in duplicates) ...g.files.skip(1),
    };

    final ordered = [...files]..sort((a, b) {
        final aDup = duplicateTail.contains(a) ? 1 : 0;
        final bDup = duplicateTail.contains(b) ? 1 : 0;
        if (aDup != bDup) return aDup - bDup;
        final byScore = priorityScore(b, now: now)
            .compareTo(priorityScore(a, now: now));
        if (byScore != 0) return byScore;
        return a.bytes.compareTo(b.bytes);
      });

    final total = files.fold<int>(0, (sum, f) => sum + f.bytes);
    double? estimatedSeconds;
    final samples = conditions.throughputSamplesMbps
        .where((s) => s.isFinite && s > 0)
        .toList();
    if (samples.isNotEmpty && total > 0) {
      final sorted = [...samples]..sort();
      final median = sorted[sorted.length ~/ 2];
      estimatedSeconds = total * 8 / (median * 1000000);
    }

    final notes = <String>[
      if (duplicates.isNotEmpty)
        'وجدت ${duplicates.length} مجموعة مكررة محتملة؛ '
            'لن يُحذف أو يُتخطى شيء دون تأكيدك',
      if (forecastResult.level == RiskLevel.high)
        'خطر الانقطاع عالٍ: رتّبت المهم والصغير أولًا',
      if (estimatedSeconds == null)
        'لا قياس سرعة بعد، فلا وقت متوقع معلن',
    ];

    return AssistantPlan(
      orderedFiles: ordered,
      forecast: forecastResult,
      duplicates: duplicates,
      compression: files.map(compressionFor).toList(),
      totalBytes: total,
      estimatedSeconds: estimatedSeconds,
      notesAr: notes,
    );
  }
}