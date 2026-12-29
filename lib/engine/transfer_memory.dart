/// Point 25 — transfer memory (protocol unit, no platform calls).
///
/// Learns the user's habits on-device — who they send to, what kind of
/// content, and at what time of day — and suggests a destination plus a
/// ready bundle. Privacy by design: only peer ids, content *kinds*, sizes
/// and timestamps are stored, never file names or contents. The feature is
/// fully disableable and wipeable; when disabled nothing is recorded and
/// no suggestion is produced. Old habits decay (14-day half-life) so a
/// one-off transfer does not dominate forever.
library;

import 'dart:math' as math;

enum TransferKind { photos, videos, documents, audio, apps, archives, mixed, other }

/// Classify a file name into a [TransferKind] by extension only.
TransferKind kindForFileName(String name) {
  final dot = name.lastIndexOf('.');
  if (dot < 0 || dot == name.length - 1) return TransferKind.other;
  final ext = name.substring(dot + 1).toLowerCase();
  const photos = {'jpg', 'jpeg', 'png', 'gif', 'webp', 'heic', 'heif', 'bmp'};
  const videos = {'mp4', 'mkv', 'mov', 'avi', 'webm', '3gp', 'm4v'};
  const documents = {'pdf', 'doc', 'docx', 'xls', 'xlsx', 'ppt', 'pptx', 'txt', 'odt', 'rtf'};
  const audio = {'mp3', 'm4a', 'wav', 'ogg', 'flac', 'aac', 'opus'};
  const apps = {'apk', 'apks', 'xapk', 'obb', 'aab'};
  const archives = {'zip', '7z', 'rar', 'tar', 'gz', 'bz2', 'xz'};
  if (photos.contains(ext)) return TransferKind.photos;
  if (videos.contains(ext)) return TransferKind.videos;
  if (documents.contains(ext)) return TransferKind.documents;
  if (audio.contains(ext)) return TransferKind.audio;
  if (apps.contains(ext)) return TransferKind.apps;
  if (archives.contains(ext)) return TransferKind.archives;
  return TransferKind.other;
}

/// Kind of a bundle: the single kind when uniform, else [TransferKind.mixed].
TransferKind kindForBundle(Iterable<String> fileNames) {
  TransferKind? seen;
  for (final name in fileNames) {
    final kind = kindForFileName(name);
    if (seen == null) {
      seen = kind;
    } else if (seen != kind) {
      return TransferKind.mixed;
    }
  }
  return seen ?? TransferKind.other;
}

class TransferEvent {
  const TransferEvent({
    required this.peerId,
    required this.kind,
    required this.bytes,
    required this.at,
    this.accepted = true,
  });

  final String peerId;
  final TransferKind kind;
  final int bytes;
  final DateTime at;
  final bool accepted;

  Map<String, Object?> toJson() => {
        'peer': peerId,
        'kind': kind.name,
        'bytes': bytes,
        'at': at.toIso8601String(),
        'accepted': accepted,
      };

  factory TransferEvent.fromJson(Map<String, Object?> json) => TransferEvent(
        peerId: json['peer'] as String? ?? '',
        kind: TransferKind.values.firstWhere(
          (k) => k.name == json['kind'],
          orElse: () => TransferKind.other,
        ),
        bytes: (json['bytes'] as num?)?.toInt() ?? 0,
        at: DateTime.tryParse(json['at'] as String? ?? '') ??
            DateTime.fromMillisecondsSinceEpoch(0),
        accepted: json['accepted'] as bool? ?? true,
      );
}

class DestinationSuggestion {
  const DestinationSuggestion({
    required this.peerId,
    required this.score,
    required this.confidence,
    required this.reasons,
    required this.typicalKinds,
  });

  final String peerId;

  /// Raw decayed habit score (higher is stronger).
  final double score;

  /// 0..1 share of total score; below the policy floor nothing is suggested.
  final double confidence;

  /// Human-readable Arabic reasons, e.g. «بتبعتله صور غالبًا».
  final List<String> reasons;

  /// Kinds this peer usually receives, strongest first (ready bundle hint).
  final List<TransferKind> typicalKinds;
}

class TransferMemoryPolicy {
  const TransferMemoryPolicy({
    this.halfLifeDays = 14,
    this.maxEvents = 500,
    this.minConfidence = 0.35,
    this.minEventsForSuggestion = 3,
  })  : assert(halfLifeDays > 0),
        assert(maxEvents > 0),
        assert(minConfidence >= 0 && minConfidence <= 1),
        assert(minEventsForSuggestion > 0);

  final double halfLifeDays;
  final int maxEvents;
  final double minConfidence;
  final int minEventsForSuggestion;
}

class TransferMemory {
  TransferMemory({
    this.enabled = true,
    this.policy = const TransferMemoryPolicy(),
    List<TransferEvent>? events,
  }) : _events = List.of(events ?? const []);

  bool enabled;
  final TransferMemoryPolicy policy;
  final List<TransferEvent> _events;

  List<TransferEvent> get events => List.unmodifiable(_events);
  int get eventCount => _events.length;

  /// Record a completed transfer. No-op while disabled; rejected transfers
  /// are ignored so a refused peer is never suggested from that event.
  void record(TransferEvent event) {
    if (!enabled || !event.accepted || event.peerId.isEmpty) return;
    _events.add(event);
    if (_events.length > policy.maxEvents) {
      _events.removeRange(0, _events.length - policy.maxEvents);
    }
  }

  /// Forget everything. Disabling is separate: [enabled] gates recording
  /// and suggestions, [wipe] erases what was learned.
  void wipe() => _events.clear();

  double _decay(DateTime at, DateTime now) {
    final ageDays = now.difference(at).inMinutes / (60 * 24);
    if (ageDays <= 0) return 1;
    return math.pow(0.5, ageDays / policy.halfLifeDays).toDouble();
  }

  /// Ranked destination suggestions for [kind] at time [now].
  /// Empty when disabled, history is too thin, or confidence is low —
  /// the UI then simply shows the normal device list.
  List<DestinationSuggestion> suggestDestinations({
    required TransferKind kind,
    required DateTime now,
    int limit = 3,
  }) {
    if (!enabled || _events.length < policy.minEventsForSuggestion) {
      return const [];
    }
    final scores = <String, double>{};
    final kindScores = <String, Map<TransferKind, double>>{};
    final sameKindCount = <String, int>{};
    final sameTimeCount = <String, int>{};
    var total = 0.0;

    for (final e in _events) {
      var weight = _decay(e.at, now);
      // Same content kind is the strongest signal; other kinds still count
      // a little (a trusted family device receives everything).
      final kindMatch = e.kind == kind || kind == TransferKind.mixed;
      weight *= kindMatch ? 1.0 : 0.25;
      // Time-of-day affinity within ±2 hours (wrapping midnight).
      final hourDiff = (e.at.hour - now.hour).abs();
      final wrapped = math.min(hourDiff, 24 - hourDiff);
      if (wrapped <= 2) {
        weight *= 1.3;
        sameTimeCount[e.peerId] = (sameTimeCount[e.peerId] ?? 0) + 1;
      }
      if (kindMatch) {
        sameKindCount[e.peerId] = (sameKindCount[e.peerId] ?? 0) + 1;
      }
      scores[e.peerId] = (scores[e.peerId] ?? 0) + weight;
      total += weight;
      final perKind = kindScores.putIfAbsent(e.peerId, () => {});
      perKind[e.kind] = (perKind[e.kind] ?? 0) + _decay(e.at, now);
    }
    if (total <= 0) return const [];

    final ranked = scores.entries.toList()
      ..sort((a, b) => b.value.compareTo(a.value));
    final out = <DestinationSuggestion>[];
    for (final entry in ranked.take(limit)) {
      final confidence = entry.value / total;
      if (confidence < policy.minConfidence && out.isNotEmpty) break;
      if (confidence < policy.minConfidence) return const [];
      final reasons = <String>[];
      final kindCount = sameKindCount[entry.key] ?? 0;
      if (kindCount >= 2) reasons.add('بتبعتله نفس النوع غالبًا ($kindCount مرات)');
      if ((sameTimeCount[entry.key] ?? 0) >= 2) {
        reasons.add('عادة بتبعتله في الوقت ده');
      }
      if (reasons.isEmpty) reasons.add('من أكتر الأجهزة اللي بتبعتلها');
      final typical = (kindScores[entry.key]?.entries.toList() ?? [])
        ..sort((a, b) => b.value.compareTo(a.value));
      out.add(DestinationSuggestion(
        peerId: entry.key,
        score: entry.value,
        confidence: confidence,
        reasons: reasons,
        typicalKinds: [for (final t in typical.take(3)) t.key],
      ));
    }
    return out;
  }

  Map<String, Object?> toJson() => {
        'enabled': enabled,
        'events': [for (final e in _events) e.toJson()],
      };

  factory TransferMemory.fromJson(
    Map<String, Object?> json, {
    TransferMemoryPolicy policy = const TransferMemoryPolicy(),
  }) {
    final raw = json['events'];
    return TransferMemory(
      enabled: json['enabled'] as bool? ?? true,
      policy: policy,
      events: [
        if (raw is List)
          for (final e in raw)
            if (e is Map)
              TransferEvent.fromJson(e.cast<String, Object?>()),
      ],
    );
  }
}