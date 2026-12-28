/// Point 37 — smart file manager protocol (local AI assisted).
///
/// Pure, testable planning layer: classification, duplicate detection,
/// a visual storage map, and bulk operations planned together with
/// their undo journal. Nothing here deletes or moves a file by itself;
/// every suggestion requires explicit user confirmation, and every
/// planned operation carries its inverse so a batch can be rolled back.
/// Actual filesystem execution and model inference are platform
/// integration steps; this unit never claims they already happened.
enum ManagedCategory {
  image('صور'),
  video('فيديو'),
  audio('صوت'),
  document('مستندات'),
  archive('أرشيفات'),
  app('تطبيقات'),
  code('كود'),
  other('أخرى');

  const ManagedCategory(this.arabicLabel);
  final String arabicLabel;
}

class ManagedFileEntry {
  const ManagedFileEntry({
    required this.path,
    required this.sizeBytes,
    required this.modifiedAt,
    this.contentHash,
    this.perceptualHash,
    this.mimeType,
  });

  final String path;
  final int sizeBytes;
  final DateTime modifiedAt;
  final String? contentHash;
  final int? perceptualHash;
  final String? mimeType;

  String get name => path.split('/').last;
  String get extension {
    final dot = name.lastIndexOf('.');
    return dot <= 0 ? '' : name.substring(dot + 1).toLowerCase();
  }

  String get topFolder {
    final parts = path.split('/').where((p) => p.isNotEmpty).toList();
    return parts.length < 2 ? '/' : parts.first;
  }
}

const _extensions = <ManagedCategory, Set<String>>{
  ManagedCategory.image: {
    'jpg', 'jpeg', 'png', 'gif', 'webp', 'heic', 'bmp', 'svg'
  },
  ManagedCategory.video: {'mp4', 'mkv', 'mov', 'avi', 'webm', '3gp'},
  ManagedCategory.audio: {
    'mp3', 'wav', 'm4a', 'ogg', 'flac', 'aac', 'opus'
  },
  ManagedCategory.document: {
    'pdf', 'doc', 'docx', 'xls', 'xlsx', 'ppt', 'pptx', 'txt',
    'rtf', 'odt', 'csv'
  },
  ManagedCategory.archive: {
    'zip', 'rar', '7z', 'tar', 'gz', 'bz2', 'xz', 'zst'
  },
  ManagedCategory.app: {'apk', 'apks', 'xapk', 'obb', 'ipa', 'exe', 'msi'},
  ManagedCategory.code: {
    'dart', 'py', 'js', 'ts', 'java', 'kt', 'c', 'cpp', 'json', 'html'
  },
};

ManagedCategory classifyEntry(ManagedFileEntry entry) {
  final mime = entry.mimeType?.toLowerCase() ?? '';
  if (mime.startsWith('image/')) return ManagedCategory.image;
  if (mime.startsWith('video/')) return ManagedCategory.video;
  if (mime.startsWith('audio/')) return ManagedCategory.audio;
  if (mime == 'application/pdf' || mime.startsWith('text/')) {
    return ManagedCategory.document;
  }
  for (final entry2 in _extensions.entries) {
    if (entry2.value.contains(entry.extension)) return entry2.key;
  }
  return ManagedCategory.other;
}

class DuplicateGroup {
  const DuplicateGroup({
    required this.keeper,
    required this.duplicates,
    required this.exact,
    required this.wastedBytes,
  });

  /// Earliest copy is kept as the presumed original; never auto-deleted.
  final ManagedFileEntry keeper;
  final List<ManagedFileEntry> duplicates;
  final bool exact;
  final int wastedBytes;
}

int _hamming(int a, int b) {
  var x = a ^ b;
  var count = 0;
  while (x != 0) {
    count += x & 1;
    x = x >>> 1;
  }
  return count;
}

List<DuplicateGroup> findDuplicates(List<ManagedFileEntry> entries) {
  final groups = <DuplicateGroup>[];
  final byHash = <String, List<ManagedFileEntry>>{};
  for (final e in entries) {
    final hash = e.contentHash;
    if (hash != null && hash.isNotEmpty && e.sizeBytes > 0) {
      byHash.putIfAbsent(hash, () => []).add(e);
    }
  }
  final claimed = <String>{};
  for (final same in byHash.values) {
    if (same.length < 2) continue;
    final sorted = [...same]
      ..sort((a, b) => a.modifiedAt.compareTo(b.modifiedAt));
    claimed.addAll(sorted.map((e) => e.path));
    groups.add(DuplicateGroup(
      keeper: sorted.first,
      duplicates: sorted.skip(1).toList(),
      exact: true,
      wastedBytes:
          sorted.skip(1).fold(0, (sum, e) => sum + e.sizeBytes),
    ));
  }
  final visual = entries
      .where((e) => e.perceptualHash != null && !claimed.contains(e.path))
      .toList();
  final used = <String>{};
  for (var i = 0; i < visual.length; i++) {
    if (used.contains(visual[i].path)) continue;
    final similar = <ManagedFileEntry>[visual[i]];
    for (var j = i + 1; j < visual.length; j++) {
      if (used.contains(visual[j].path)) continue;
      if (_hamming(visual[i].perceptualHash!, visual[j].perceptualHash!) <= 6) {
        similar.add(visual[j]);
      }
    }
    if (similar.length < 2) continue;
    used.addAll(similar.map((e) => e.path));
    final sorted = [...similar]
      ..sort((a, b) => a.modifiedAt.compareTo(b.modifiedAt));
    groups.add(DuplicateGroup(
      keeper: sorted.first,
      duplicates: sorted.skip(1).toList(),
      exact: false,
      wastedBytes:
          sorted.skip(1).fold(0, (sum, e) => sum + e.sizeBytes),
    ));
  }
  groups.sort((a, b) => b.wastedBytes.compareTo(a.wastedBytes));
  return groups;
}

class StorageSlice {
  const StorageSlice(this.label, this.bytes, this.share);
  final String label;
  final int bytes;

  /// 0..1 of total managed bytes; 0 when total is 0.
  final double share;
}

class StorageMap {
  const StorageMap({
    required this.totalBytes,
    required this.fileCount,
    required this.byCategory,
    required this.byTopFolder,
    required this.largest,
    required this.forgottenLarge,
    required this.duplicateWastedBytes,
  });

  final int totalBytes;
  final int fileCount;
  final List<StorageSlice> byCategory;
  final List<StorageSlice> byTopFolder;
  final List<ManagedFileEntry> largest;

  /// Large files untouched for a long time; suggestion only.
  final List<ManagedFileEntry> forgottenLarge;
  final int duplicateWastedBytes;
}

StorageMap buildStorageMap(
  List<ManagedFileEntry> entries, {
  required DateTime now,
  int forgottenMinBytes = 100 * 1024 * 1024,
  Duration forgottenAge = const Duration(days: 180),
  int largestLimit = 10,
}) {
  final total = entries.fold(0, (sum, e) => sum + e.sizeBytes);
  List<StorageSlice> slices(Map<String, int> sums) {
    final list = sums.entries
        .map((e) => StorageSlice(
            e.key, e.value, total == 0 ? 0 : e.value / total))
        .toList()
      ..sort((a, b) => b.bytes.compareTo(a.bytes));
    return list;
  }

  final categorySums = <String, int>{};
  final folderSums = <String, int>{};
  for (final e in entries) {
    categorySums.update(classifyEntry(e).arabicLabel,
        (v) => v + e.sizeBytes,
        ifAbsent: () => e.sizeBytes);
    folderSums.update(e.topFolder, (v) => v + e.sizeBytes,
        ifAbsent: () => e.sizeBytes);
  }
  final bySize = [...entries]
    ..sort((a, b) => b.sizeBytes.compareTo(a.sizeBytes));
  return StorageMap(
    totalBytes: total,
    fileCount: entries.length,
    byCategory: slices(categorySums),
    byTopFolder: slices(folderSums),
    largest: bySize.take(largestLimit).toList(),
    forgottenLarge: bySize
        .where((e) =>
            e.sizeBytes >= forgottenMinBytes &&
            now.difference(e.modifiedAt) >= forgottenAge)
        .toList(),
    duplicateWastedBytes:
        findDuplicates(entries).fold(0, (sum, g) => sum + g.wastedBytes),
  );
}

enum PlannedOpKind { move, rename, trash, archive }

class PlannedOperation {
  const PlannedOperation({
    required this.kind,
    required this.sourcePath,
    required this.destinationPath,
    required this.reasonArabic,
  });

  final PlannedOpKind kind;
  final String sourcePath;

  /// Trash/archive destinations live inside managed folders, so undo is
  /// a plain move back; nothing is permanently deleted by a plan.
  final String destinationPath;
  final String reasonArabic;

  PlannedOperation get inverse => PlannedOperation(
        kind: PlannedOpKind.move,
        sourcePath: destinationPath,
        destinationPath: sourcePath,
        reasonArabic: 'تراجع عن: $reasonArabic',
      );
}

class OperationPlan {
  const OperationPlan({
    required this.operations,
    required this.undoJournal,
    required this.problemsArabic,
    required this.requiresConfirmation,
  });

  final List<PlannedOperation> operations;

  /// Inverses in reverse order; applying them restores the start state.
  final List<PlannedOperation> undoJournal;
  final List<String> problemsArabic;
  final bool requiresConfirmation;
  bool get isExecutable => problemsArabic.isEmpty && operations.isNotEmpty;
}

bool _unsafePath(String path) =>
    path.isEmpty ||
    path.contains('..') ||
    path.contains('//') ||
    path.contains(r'\');

OperationPlan planOperations(
  List<PlannedOperation> requested, {
  required Set<String> existingPaths,
}) {
  final problems = <String>[];
  final destinations = <String>{};
  final sources = <String>{};
  for (final op in requested) {
    if (_unsafePath(op.sourcePath) || _unsafePath(op.destinationPath)) {
      problems.add('مسار غير آمن: ${op.sourcePath}');
    }
    if (!existingPaths.contains(op.sourcePath)) {
      problems.add('المصدر غير موجود: ${op.sourcePath}');
    }
    if (existingPaths.contains(op.destinationPath) &&
        !requested.any((o) => o.sourcePath == op.destinationPath)) {
      problems.add('الوجهة مشغولة ولن تُستبدل: ${op.destinationPath}');
    }
    if (!destinations.add(op.destinationPath)) {
      problems.add('وجهة مكررة في نفس الدفعة: ${op.destinationPath}');
    }
    if (!sources.add(op.sourcePath)) {
      problems.add('مصدر مكرر في نفس الدفعة: ${op.sourcePath}');
    }
    if (op.sourcePath == op.destinationPath) {
      problems.add('المصدر والوجهة واحد: ${op.sourcePath}');
    }
  }
  final ok = problems.isEmpty;
  return OperationPlan(
    operations: ok ? requested : const [],
    undoJournal:
        ok ? requested.reversed.map((o) => o.inverse).toList() : const [],
    problemsArabic: problems,
    requiresConfirmation: true,
  );
}

/// Suggestions only; each becomes a plan the user confirms first.
List<PlannedOperation> suggestCleanup(
  List<ManagedFileEntry> entries, {
  required DateTime now,
  String trashFolder = 'TurboDrop/سلة',
  String archiveFolder = 'TurboDrop/أرشيف',
}) {
  final suggestions = <PlannedOperation>[];
  for (final group in findDuplicates(entries)) {
    for (final dup in group.duplicates) {
      suggestions.add(PlannedOperation(
        kind: PlannedOpKind.trash,
        sourcePath: dup.path,
        destinationPath: '$trashFolder/${dup.name}',
        reasonArabic: group.exact
            ? 'نسخة مكررة مطابقة من ${group.keeper.name}'
            : 'صورة شبيهة جدًا بـ${group.keeper.name}',
      ));
    }
  }
  final map = buildStorageMap(entries, now: now);
  for (final old in map.forgottenLarge) {
    if (suggestions.any((s) => s.sourcePath == old.path)) continue;
    suggestions.add(PlannedOperation(
      kind: PlannedOpKind.archive,
      sourcePath: old.path,
      destinationPath: '$archiveFolder/${old.name}',
      reasonArabic: 'ملف كبير منسي منذ مدة طويلة',
    ));
  }
  return suggestions;
}