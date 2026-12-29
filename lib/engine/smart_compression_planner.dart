/// Point 39 — smart compression planning (protocol unit).
///
/// This does not replace the existing measured GZip engine. It sits
/// above measured codec trials: it decides which available codec /
/// level combinations are worth measuring for each item, then picks
/// a winner only from verified measured candidates. Unmeasured
/// savings are never promised, already-compressed content is left
/// alone, and lossy media candidates are rejected unless the user
/// explicitly allowed lossy compression.
library;

enum CompressionObjective {
  /// Minimise compression + transfer (+ measured decompression).
  fastestTotal,

  /// Smallest measured output, time only as a tie-breaker.
  smallest,

  /// Trade size against measured compression time.
  balanced,
}

enum CompressionLevelPreference { speed, balanced, maximum, custom }

enum CompressionAction { compress, skip, measureFirst }

class CodecCapability {
  const CodecCapability({
    required this.id,
    required this.labelAr,
    required this.lossless,
    required this.minLevel,
    required this.maxLevel,
    this.available = true,
  });

  final String id;
  final String labelAr;
  final bool lossless;
  final int minLevel;
  final int maxLevel;

  /// Only codecs actually present in this build may be available.
  final bool available;

  bool supportsLevel(int level) =>
      available && level >= minLevel && level <= maxLevel;
}

/// The one codec already implemented and measured in this project.
const gzipCapability = CodecCapability(
  id: 'gzip',
  labelAr: 'GZip بلا فقدان',
  lossless: true,
  minLevel: 1,
  maxLevel: 9,
);

class CompressionItem {
  const CompressionItem({
    required this.name,
    required this.bytes,
    this.alreadyCompressed,
  });

  final String name;
  final int bytes;

  /// Caller override when magic-byte inspection knows better than
  /// the extension. Null = classify by extension.
  final bool? alreadyCompressed;

  String get extension {
    final dot = name.lastIndexOf('.');
    if (dot < 0 || dot == name.length - 1) return '';
    return name.substring(dot + 1).toLowerCase();
  }

  bool get looksAlreadyCompressed =>
      alreadyCompressed ?? _alreadyCompressedExtensions.contains(extension);
}

const _alreadyCompressedExtensions = {
  'jpg', 'jpeg', 'png', 'webp', 'heic', 'avif', 'gif',
  'mp3', 'm4a', 'aac', 'ogg', 'opus', 'flac',
  'mp4', 'm4v', 'mov', 'mkv', 'webm',
  'zip', 'rar', '7z', 'gz', 'bz2', 'xz', 'zst',
  'apk', 'apks', 'xapk', 'obb', 'docx', 'xlsx', 'pptx', 'epub',
};

/// One verified measurement, e.g. adapted from the existing
/// SmartCompressionEngine result. [verifiedRoundTrip] must mean the
/// output was decompressed and matched the original (lossless), or
/// passed the user's accepted quality check (lossy).
class MeasuredCompressionCandidate {
  const MeasuredCompressionCandidate({
    required this.itemName,
    required this.codecId,
    required this.level,
    required this.outputBytes,
    required this.compressionMs,
    required this.lossless,
    required this.verifiedRoundTrip,
    this.decompressionMs,
  });

  final String itemName;
  final String codecId;
  final int level;
  final int outputBytes;
  final double compressionMs;
  final double? decompressionMs;
  final bool lossless;
  final bool verifiedRoundTrip;
}

class CompressionTrial {
  const CompressionTrial(this.itemName, this.codecId, this.level);
  final String itemName;
  final String codecId;
  final int level;

  @override
  bool operator ==(Object other) =>
      other is CompressionTrial &&
      other.itemName == itemName &&
      other.codecId == codecId &&
      other.level == level;

  @override
  int get hashCode => Object.hash(itemName, codecId, level);
}

class CompressionRequest {
  const CompressionRequest({
    required this.items,
    this.capabilities = const [gzipCapability],
    this.objective = CompressionObjective.balanced,
    this.preference = CompressionLevelPreference.balanced,
    this.customLevel,
    this.measuredLinkMbps,
    this.batteryPercent,
    this.charging,
    this.thermalLevel,
    this.allowLossy = false,
    this.targetMaxRatio,
    this.minSavingFraction = 0.02,
  });

  final List<CompressionItem> items;
  final List<CodecCapability> capabilities;
  final CompressionObjective objective;
  final CompressionLevelPreference preference;

  /// Required (1..9) when [preference] is custom.
  final int? customLevel;

  /// Measured link speed only; null keeps time estimates unknown.
  final double? measuredLinkMbps;
  final int? batteryPercent;
  final bool? charging;

  /// 0 cool .. 1 throttling, when measured.
  final double? thermalLevel;

  /// Explicit user consent for lossy media compression.
  final bool allowLossy;

  /// Desired output/original ceiling, e.g. 0.5 = at most half.
  final double? targetMaxRatio;

  /// Ignore measured savings smaller than this fraction.
  final double minSavingFraction;
}

class ItemCompressionDecision {
  const ItemCompressionDecision({
    required this.item,
    required this.action,
    required this.reasonAr,
    this.codecId,
    this.level,
    this.measuredOutputBytes,
    this.estimatedTotalMs,
  });

  final CompressionItem item;
  final CompressionAction action;
  final String reasonAr;
  final String? codecId;
  final int? level;

  /// Set only for a verified measured winner (or a skip, where the
  /// output is the original by definition).
  final int? measuredOutputBytes;

  /// Compression + transfer + measured decompression, when the
  /// link speed was measured; otherwise null, never guessed.
  final double? estimatedTotalMs;

  int? get savedBytes => measuredOutputBytes == null
      ? null
      : item.bytes - measuredOutputBytes!;

  double? get ratio => measuredOutputBytes == null || item.bytes == 0
      ? null
      : measuredOutputBytes! / item.bytes;
}

class CompressionPlan {
  const CompressionPlan({
    required this.decisions,
    required this.totalOriginalBytes,
    required this.totalMeasuredOutputBytes,
    required this.unmeasuredCount,
    required this.notesAr,
  });

  final List<ItemCompressionDecision> decisions;
  final int totalOriginalBytes;

  /// Null while any item still needs measurement: a partial total
  /// must not be presented as the preview size.
  final int? totalMeasuredOutputBytes;
  final int unmeasuredCount;
  final List<String> notesAr;

  bool get fullyMeasured => unmeasuredCount == 0;

  int? get measuredSavedBytes => totalMeasuredOutputBytes == null
      ? null
      : totalOriginalBytes - totalMeasuredOutputBytes!;
}

class SmartCompressionPlanner {
  const SmartCompressionPlanner();

  /// Below this, compression overhead is not worth it.
  static const int minWorthwhileBytes = 64 * 1024;

  /// Which codec/level trials to actually measure, per item.
  /// Already-compressed and tiny items get no trials.
  List<CompressionTrial> recommendTrials(CompressionRequest request) {
    _validate(request);
    final trials = <CompressionTrial>[];
    final levels = _levelsFor(request);
    for (final item in request.items) {
      if (!_worthTrying(item)) continue;
      for (final codec in request.capabilities) {
        if (!codec.available) continue;
        if (!codec.lossless && !request.allowLossy) continue;
        for (final level in levels) {
          if (codec.supportsLevel(level)) {
            trials.add(CompressionTrial(item.name, codec.id, level));
          }
        }
      }
    }
    return trials;
  }

  /// Pick a winner per item from verified measured candidates.
  CompressionPlan evaluate(
    CompressionRequest request,
    List<MeasuredCompressionCandidate> candidates,
  ) {
    _validate(request);
    final notes = <String>[];
    final decisions = <ItemCompressionDecision>[];
    final byId = {for (final c in request.capabilities) c.id: c};
    var totalOriginal = 0;
    var totalOutput = 0;
    var unmeasured = 0;

    if (request.objective == CompressionObjective.fastestTotal &&
        request.measuredLinkMbps == null) {
      notes.add('سرعة الرابط غير مقاسة، فالاختيار متوازن '
          'ولا يُدعى أنه الأسرع إجمالًا');
    }
    if (_levelCap(request) < 9 &&
        request.preference != CompressionLevelPreference.custom) {
      notes.add('مستوى الضغط مخفض بسبب البطارية أو الحرارة');
    }

    for (final item in request.items) {
      totalOriginal += item.bytes;
      if (!_worthTrying(item)) {
        decisions.add(ItemCompressionDecision(
          item: item,
          action: CompressionAction.skip,
          measuredOutputBytes: item.bytes,
          reasonAr: item.looksAlreadyCompressed
              ? 'الصيغة مضغوطة أصلًا، الضغط لن يفيد'
              : 'الملف صغير، كلفة الضغط أكبر من فائدته',
        ));
        totalOutput += item.bytes;
        continue;
      }

      final usable = candidates.where((c) {
        final codec = byId[c.codecId];
        return c.itemName == item.name &&
            codec != null &&
            codec.supportsLevel(c.level) &&
            c.verifiedRoundTrip &&
            (c.lossless || request.allowLossy) &&
            c.outputBytes >= 0 &&
            c.compressionMs.isFinite &&
            c.compressionMs >= 0 &&
            (request.preference != CompressionLevelPreference.custom ||
                c.level == request.customLevel) &&
            c.level <= _levelCap(request);
      }).toList();

      final worthwhile = usable
          .where((c) =>
              c.outputBytes <
              item.bytes * (1 - request.minSavingFraction))
          .toList();

      if (worthwhile.isEmpty) {
        if (usable.isEmpty) {
          unmeasured++;
          decisions.add(ItemCompressionDecision(
            item: item,
            action: CompressionAction.measureFirst,
            reasonAr: 'لا قياس موثق بعد، جرّب المستويات المقترحة '
                'قبل أي وعد بنسبة ضغط',
          ));
        } else {
          decisions.add(ItemCompressionDecision(
            item: item,
            action: CompressionAction.skip,
            measuredOutputBytes: item.bytes,
            reasonAr: 'القياس أظهر أن التوفير لا يستحق الكلفة',
          ));
          totalOutput += item.bytes;
        }
        continue;
      }

      var pool = worthwhile;
      final target = request.targetMaxRatio;
      if (target != null) {
        final meeting =
            worthwhile.where((c) => c.outputBytes <= item.bytes * target);
        if (meeting.isNotEmpty) {
          pool = meeting.toList();
        } else {
          notes.add('«${item.name}» لم يصل لنسبة الضغط المطلوبة '
              'بالقياس، اخترنا الأصغر المقاس');
        }
      }

      pool.sort((a, b) =>
          _score(request, item, a).compareTo(_score(request, item, b)));
      final winner = pool.first;
      totalOutput += winner.outputBytes;
      decisions.add(ItemCompressionDecision(
        item: item,
        action: CompressionAction.compress,
        codecId: winner.codecId,
        level: winner.level,
        measuredOutputBytes: winner.outputBytes,
        estimatedTotalMs: _totalMs(request, winner),
        reasonAr: winner.lossless
            ? 'أفضل نتيجة مقاسة وموثقة بلا فقدان'
            : 'أفضل نتيجة مقاسة بفقدان وافق عليه المستخدم',
      ));
    }

    return CompressionPlan(
      decisions: decisions,
      totalOriginalBytes: totalOriginal,
      totalMeasuredOutputBytes: unmeasured == 0 ? totalOutput : null,
      unmeasuredCount: unmeasured,
      notesAr: notes,
    );
  }

  bool _worthTrying(CompressionItem item) =>
      item.bytes >= minWorthwhileBytes && !item.looksAlreadyCompressed;

  int _levelCap(CompressionRequest request) {
    var cap = 9;
    final thermal = request.thermalLevel;
    if (thermal != null && thermal >= 0.75) cap = 3;
    final battery = request.batteryPercent;
    if (battery != null && battery < 20 && request.charging != true) {
      cap = cap < 3 ? cap : 3;
    }
    return cap;
  }

  List<int> _levelsFor(CompressionRequest request) {
    if (request.preference == CompressionLevelPreference.custom) {
      return [request.customLevel!];
    }
    final cap = _levelCap(request);
    final link = request.measuredLinkMbps;
    List<int> levels;
    switch (request.preference) {
      case CompressionLevelPreference.speed:
        levels = const [1];
      case CompressionLevelPreference.maximum:
        levels = const [6, 9];
      case CompressionLevelPreference.balanced:
        // Slow measured link: spending CPU can pay. Fast link:
        // heavy levels rarely repay their compression time.
        if (link != null && link < 10) {
          levels = const [6, 9];
        } else if (link != null && link > 200) {
          levels = const [1, 3];
        } else {
          levels = const [3, 6];
        }
      case CompressionLevelPreference.custom:
        levels = const [];
    }
    final capped = levels.where((l) => l <= cap).toList();
    return capped.isEmpty ? [cap] : capped;
  }

  double? _totalMs(
      CompressionRequest request, MeasuredCompressionCandidate c) {
    final link = request.measuredLinkMbps;
    if (link == null) return null;
    final transferMs = c.outputBytes * 8 / (link * 1000000) * 1000;
    return c.compressionMs + (c.decompressionMs ?? 0) + transferMs;
  }

  double _score(CompressionRequest request, CompressionItem item,
      MeasuredCompressionCandidate c) {
    final ratio = item.bytes == 0 ? 1.0 : c.outputBytes / item.bytes;
    switch (request.objective) {
      case CompressionObjective.smallest:
        return c.outputBytes + c.compressionMs / 1000000;
      case CompressionObjective.fastestTotal:
        final total = _totalMs(request, c);
        if (total != null) return total;
        return ratio + (c.compressionMs / 10000).clamp(0, 0.5).toDouble();
      case CompressionObjective.balanced:
        final link = request.measuredLinkMbps;
        if (link == null) {
          return ratio + (c.compressionMs / 10000).clamp(0, 0.5).toDouble();
        }
        final originalTransferMs =
            item.bytes * 8 / (link * 1000000) * 1000;
        final total = _totalMs(request, c)!;
        // Half weight on relative total time, half on size ratio.
        return ratio * 0.5 +
            (originalTransferMs == 0
                ? 0
                : total / originalTransferMs * 0.5);
    }
  }

  void _validate(CompressionRequest request) {
    if (request.preference == CompressionLevelPreference.custom) {
      final level = request.customLevel;
      if (level == null || level < 1 || level > 9) {
        throw ArgumentError.value(
            level, 'customLevel', 'Custom level must be 1..9.');
      }
    }
    final link = request.measuredLinkMbps;
    if (link != null && (!link.isFinite || link <= 0)) {
      throw ArgumentError.value(link, 'measuredLinkMbps');
    }
    final target = request.targetMaxRatio;
    if (target != null && (!target.isFinite || target <= 0 || target > 1)) {
      throw ArgumentError.value(target, 'targetMaxRatio');
    }
    if (!request.minSavingFraction.isFinite ||
        request.minSavingFraction < 0 ||
        request.minSavingFraction >= 1) {
      throw ArgumentError.value(
          request.minSavingFraction, 'minSavingFraction');
    }
    for (final item in request.items) {
      if (item.bytes < 0) {
        throw ArgumentError.value(item.bytes, 'bytes', item.name);
      }
    }
  }
}