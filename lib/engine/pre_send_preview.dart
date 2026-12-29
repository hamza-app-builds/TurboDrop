/// Point 22 — pre-send preview (protocol unit, no platform calls).
///
/// Before a single byte moves, the user sees exactly what will be
/// sent: thumbnails availability, a content summary by kind, the
/// *effective* size after measured delta/compression, and an ETA
/// derived only from measured throughput. Nothing is invented:
/// unmeasured compression, unknown free space, and unknown speed
/// stay explicitly unknown instead of being guessed, and a
/// fingerprint binds the confirmation to this exact selection so
/// what was previewed is what gets sent.
library;

import 'transfer_memory.dart' show TransferKind, kindForFileName;

/// One item offered for sending.
class PreviewItem {
  const PreviewItem({
    required this.name,
    required this.bytes,
    this.thumbnailAvailable = false,
    this.contentHash,
    this.receiverHasBytes,
    this.measuredCompressedBytes,
    this.excluded = false,
  });

  final String name;
  final int bytes;

  /// True when a real thumbnail can be shown for this item.
  final bool thumbnailAvailable;

  final String? contentHash;

  /// Bytes the receiver already holds (delta, point 9), when the
  /// receiver announced them. Null = not announced, assume none.
  final int? receiverHasBytes;

  /// Output size measured by the compression preview (point 39).
  /// Null = compression not measured for this item.
  final int? measuredCompressedBytes;

  /// User removed it in the preview; kept visible but not sent.
  final bool excluded;

  TransferKind get kind => kindForFileName(name);

  /// Bytes that will actually cross the wire for this item, using
  /// only measured reductions. Delta and compression do not stack
  /// blindly: the smaller measured figure wins, because compressed
  /// bytes do not delta-match the receiver's original blocks.
  int get effectiveBytes {
    var best = bytes;
    final delta = receiverHasBytes;
    if (delta != null && delta > 0) {
      final remaining = bytes - delta.clamp(0, bytes);
      if (remaining < best) best = remaining;
    }
    final compressed = measuredCompressedBytes;
    if (compressed != null && compressed >= 0 && compressed < best) {
      best = compressed;
    }
    return best;
  }

  bool get fullyOnReceiver =>
      receiverHasBytes != null && receiverHasBytes! >= bytes && bytes > 0;
}

/// Where the selection is going.
class PreviewDestination {
  const PreviewDestination({
    required this.name,
    this.freeBytes,
    this.trusted = false,
    this.guest = false,
    this.vaultMode = false,
  });

  final String name;

  /// Free space announced by the receiver; null = unknown.
  final int? freeBytes;
  final bool trusted;

  /// Temporary guest session (point 27): limits apply.
  final bool guest;

  /// Receive-into-vault mode (point 38).
  final bool vaultMode;
}

enum PreviewSeverity { info, warning, blocker }

class PreviewNote {
  const PreviewNote(this.severity, this.textAr);
  final PreviewSeverity severity;
  final String textAr;
}

class KindSummary {
  const KindSummary(this.kind, this.count, this.bytes);
  final TransferKind kind;
  final int count;
  final int bytes;
}

/// The computed preview the confirmation screen renders.
class PreSendPreview {
  const PreSendPreview({
    required this.items,
    required this.destination,
    required this.byKind,
    required this.totalBytes,
    required this.effectiveBytes,
    required this.savedBytes,
    required this.duplicateWastedBytes,
    required this.etaSeconds,
    required this.etaSlowSeconds,
    required this.notes,
    required this.fingerprint,
  });

  /// Included items only, in the order given.
  final List<PreviewItem> items;
  final PreviewDestination destination;
  final List<KindSummary> byKind;

  /// Sum of original sizes of included items.
  final int totalBytes;

  /// Sum after measured delta/compression reductions.
  final int effectiveBytes;

  /// totalBytes - effectiveBytes (measured savings only).
  final int savedBytes;

  /// Bytes wasted on exact duplicates inside the selection.
  final int duplicateWastedBytes;

  /// ETA from median measured throughput; null = speed unmeasured.
  final double? etaSeconds;

  /// ETA from the slowest measured sample (honest upper bound).
  final double? etaSlowSeconds;

  final List<PreviewNote> notes;

  /// Deterministic fingerprint of the included selection +
  /// destination. If the selection changes after preview, the
  /// fingerprint changes and the user must re-confirm.
  final String fingerprint;

  bool get canSend =>
      items.isNotEmpty &&
      !notes.any((n) => n.severity == PreviewSeverity.blocker);

  int get fileCount => items.length;
  int get thumbnailsReady =>
      items.where((i) => i.thumbnailAvailable).length;
}

class PreSendPreviewBuilder {
  const PreSendPreviewBuilder();

  /// Above this a single file earns a heads-up (not a block).
  static const hugeFileBytes = 2 * 1024 * 1024 * 1024;

  PreSendPreview build({
    required List<PreviewItem> selection,
    required PreviewDestination destination,
    List<double> measuredThroughputMbps = const [],
  }) {
    final notes = <PreviewNote>[];
    final items = <PreviewItem>[];

    for (final item in selection) {
      if (item.bytes < 0) {
        notes.add(PreviewNote(PreviewSeverity.blocker,
            'حجم غير صالح للملف «${item.name}»'));
        continue;
      }
      if (!item.excluded) items.add(item);
    }

    if (items.isEmpty) {
      notes.add(const PreviewNote(
          PreviewSeverity.blocker, 'مفيش ملفات مختارة للإرسال'));
    }

    var total = 0;
    var effective = 0;
    final kindCount = <TransferKind, int>{};
    final kindBytes = <TransferKind, int>{};
    final seenNames = <String>{};
    final hashFirstBytes = <String, int>{};
    var duplicateWasted = 0;

    for (final item in items) {
      total += item.bytes;
      effective += item.effectiveBytes;
      kindCount[item.kind] = (kindCount[item.kind] ?? 0) + 1;
      kindBytes[item.kind] = (kindBytes[item.kind] ?? 0) + item.bytes;

      if (item.bytes == 0) {
        notes.add(PreviewNote(
            PreviewSeverity.warning, 'الملف «${item.name}» فارغ (0 بايت)'));
      }
      if (item.bytes >= hugeFileBytes) {
        notes.add(PreviewNote(PreviewSeverity.warning,
            'الملف «${item.name}» كبير جدًا (${_mb(item.bytes)})'));
      }
      if (item.fullyOnReceiver) {
        notes.add(PreviewNote(PreviewSeverity.info,
            '«${item.name}» موجود كاملًا عند المستقبل، لن يُرسل منه شيء'));
      }
      final lower = item.name.toLowerCase();
      if (!seenNames.add(lower)) {
        notes.add(PreviewNote(PreviewSeverity.warning,
            'اسم مكرر «${item.name}» قد يصطدم عند الاستلام'));
      }
      final hash = item.contentHash;
      if (hash != null) {
        if (hashFirstBytes.containsKey(hash)) {
          duplicateWasted += item.bytes;
        } else {
          hashFirstBytes[hash] = item.bytes;
        }
      }
    }

    if (duplicateWasted > 0) {
      notes.add(PreviewNote(PreviewSeverity.warning,
          'فيه نسخ مكررة داخل الاختيار تهدر ${_mb(duplicateWasted)}'));
    }

    // Destination checks: known-insufficient blocks, unknown warns.
    final free = destination.freeBytes;
    if (free != null && effective > free) {
      notes.add(PreviewNote(PreviewSeverity.blocker,
          'المساحة الحرة عند «${destination.name}» لا تكفي: '
          'يلزم ${_mb(effective)} والمتاح ${_mb(free)}'));
    } else if (free == null && items.isNotEmpty) {
      notes.add(const PreviewNote(PreviewSeverity.warning,
          'المساحة الحرة عند المستقبل غير معروفة'));
    }
    if (destination.guest) {
      notes.add(const PreviewNote(PreviewSeverity.info,
          'وجهة ضيف مؤقت: حدود الجلسة المؤقتة تنطبق'));
    } else if (!destination.trusted && items.isNotEmpty) {
      notes.add(PreviewNote(PreviewSeverity.warning,
          '«${destination.name}» جهاز غير موثوق بعد، تأكد من الاقتران'));
    }
    if (destination.vaultMode) {
      notes.add(const PreviewNote(PreviewSeverity.info,
          'وضع الخزنة مفعّل: الاستلام داخل الخزنة المشفرة فقط'));
    }

    // ETA only from measured samples; median for the headline,
    // slowest sample for the honest upper bound.
    double? eta;
    double? etaSlow;
    final samples = measuredThroughputMbps
        .where((s) => s.isFinite && s > 0)
        .toList()
      ..sort();
    if (samples.isNotEmpty && effective > 0) {
      final median = samples[samples.length ~/ 2];
      eta = effective * 8 / (median * 1000000);
      etaSlow = effective * 8 / (samples.first * 1000000);
    } else if (items.isNotEmpty && effective > 0) {
      notes.add(const PreviewNote(PreviewSeverity.info,
          'الوقت المتوقع غير مقاس بعد، سيظهر بعد بدء النقل'));
    }

    final byKind = kindCount.keys
        .map((k) => KindSummary(k, kindCount[k]!, kindBytes[k]!))
        .toList()
      ..sort((a, b) => b.bytes.compareTo(a.bytes));

    return PreSendPreview(
      items: List.unmodifiable(items),
      destination: destination,
      byKind: List.unmodifiable(byKind),
      totalBytes: total,
      effectiveBytes: effective,
      savedBytes: total - effective,
      duplicateWastedBytes: duplicateWasted,
      etaSeconds: eta,
      etaSlowSeconds: etaSlow,
      notes: List.unmodifiable(notes),
      fingerprint: _fingerprint(items, destination),
    );
  }

  static String _mb(int bytes) {
    if (bytes >= 1024 * 1024 * 1024) {
      return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(1)}GB';
    }
    if (bytes >= 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(1)}MB';
    }
    if (bytes >= 1024) return '${(bytes / 1024).toStringAsFixed(1)}KB';
    return '$bytes بايت';
  }

  /// FNV-1a over the canonical selection string. Not a security
  /// hash — it only detects "selection changed after preview".
  static String _fingerprint(
      List<PreviewItem> items, PreviewDestination destination) {
    final buffer = StringBuffer(destination.name);
    for (final item in items) {
      buffer
        ..write('|')
        ..write(item.name)
        ..write(':')
        ..write(item.bytes)
        ..write(':')
        ..write(item.contentHash ?? '');
    }
    var hash = 0x811c9dc5;
    for (final unit in buffer.toString().codeUnits) {
      hash ^= unit;
      hash = (hash * 0x01000193) & 0xffffffff;
    }
    return hash.toRadixString(16).padLeft(8, '0');
  }
}