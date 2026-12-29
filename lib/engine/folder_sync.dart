/// Point 28 — two-way folder sync (protocol unit, no platform calls).
///
/// Pure planning layer: given the last-synced base manifest plus the
/// current local and remote manifests, it produces a deterministic plan
/// of uploads, downloads, deletes and conflicts. Nothing here touches
/// the disk or network; the transfer engine executes the plan and the
/// caller records every applied action in [SyncChangeLog].
///
/// Conflict rules (explicit, never silent data loss):
/// - changed on one side only  -> that side wins, propagates.
/// - changed identically both   -> no-op, base advances.
/// - changed differently both   -> conflict, resolved by [ConflictPolicy].
/// - deleted one side, edited other -> conflict (delete-vs-edit).
/// - deleted both / absent both -> no-op.
/// Default policy keeps both copies: the loser is renamed to a
/// timestamped conflict copy instead of being overwritten.
library;

/// How a both-sides-changed conflict is resolved.
enum ConflictPolicy { keepBoth, newestWins, localWins, remoteWins }

enum SyncActionKind {
  upload,
  download,
  deleteRemote,
  deleteLocal,
  conflictKeepBoth,
  conflictLocalWins,
  conflictRemoteWins,
}

/// One file's state in a manifest. [deleted] is a tombstone: the file
/// was removed after having existed in the base, so the deletion can
/// propagate instead of the file resurrecting from the other side.
class SyncFileState {
  const SyncFileState({
    required this.path,
    required this.hash,
    required this.size,
    required this.modifiedMs,
    this.deleted = false,
  });

  /// Relative POSIX path inside the synced folder.
  final String path;

  /// Content hash (any stable digest); empty for tombstones.
  final String hash;
  final int size;
  final int modifiedMs;
  final bool deleted;

  bool sameContentAs(SyncFileState other) =>
      deleted == other.deleted && (deleted || hash == other.hash);

  Map<String, Object?> toJson() => {
        'path': path,
        'hash': hash,
        'size': size,
        'modifiedMs': modifiedMs,
        'deleted': deleted,
      };

  factory SyncFileState.fromJson(Map<String, Object?> json) => SyncFileState(
        path: json['path'] as String? ?? '',
        hash: json['hash'] as String? ?? '',
        size: (json['size'] as num?)?.toInt() ?? 0,
        modifiedMs: (json['modifiedMs'] as num?)?.toInt() ?? 0,
        deleted: json['deleted'] as bool? ?? false,
      );
}

/// Normalize and validate a relative sync path. Returns null when the
/// path escapes the folder or is otherwise unsafe to sync.
String? normalizeSyncPath(String raw) {
  var path = raw.replaceAll('\\', '/').trim();
  while (path.startsWith('./')) {
    path = path.substring(2);
  }
  if (path.isEmpty || path.startsWith('/') || path.contains(':')) return null;
  final parts = path.split('/');
  for (final part in parts) {
    if (part.isEmpty || part == '.' || part == '..') return null;
  }
  return parts.join('/');
}

/// A manifest is a path -> state map with validated paths only.
class SyncManifest {
  SyncManifest(Iterable<SyncFileState> entries)
      : entries = {
          for (final e in entries)
            if (normalizeSyncPath(e.path) != null)
              normalizeSyncPath(e.path)!: SyncFileState(
                path: normalizeSyncPath(e.path)!,
                hash: e.hash,
                size: e.size,
                modifiedMs: e.modifiedMs,
                deleted: e.deleted,
              ),
        };

  final Map<String, SyncFileState> entries;

  SyncFileState? operator [](String path) => entries[path];

  Map<String, Object?> toJson() => {
        'entries': [for (final e in entries.values) e.toJson()],
      };

  factory SyncManifest.fromJson(Map<String, Object?> json) => SyncManifest([
        for (final raw in (json['entries'] as List? ?? const []))
          if (raw is Map)
            SyncFileState.fromJson(raw.cast<String, Object?>()),
      ]);
}

class SyncAction {
  const SyncAction({
    required this.kind,
    required this.path,
    required this.reason,
    this.conflictCopyPath,
  });

  final SyncActionKind kind;
  final String path;

  /// Human-readable Arabic explanation for the change log / UI.
  final String reason;

  /// For keepBoth conflicts: where the losing copy is preserved.
  final String? conflictCopyPath;

  bool get isConflict => kind.name.startsWith('conflict');
}

class SyncPlan {
  const SyncPlan(this.actions);

  final List<SyncAction> actions;

  bool get isEmpty => actions.isEmpty;
  List<SyncAction> get conflicts =>
      actions.where((a) => a.isConflict).toList();
}

/// Deterministic conflict-copy name: `name (تعارض جهاز 2026-12-28 21-30).ext`
String conflictCopyName(String path, String deviceLabel, DateTime at) {
  final slash = path.lastIndexOf('/');
  final dir = slash < 0 ? '' : path.substring(0, slash + 1);
  final name = slash < 0 ? path : path.substring(slash + 1);
  final dot = name.lastIndexOf('.');
  final stem = dot <= 0 ? name : name.substring(0, dot);
  final ext = dot <= 0 ? '' : name.substring(dot);
  String two(int v) => v.toString().padLeft(2, '0');
  final stamp =
      '${at.year}-${two(at.month)}-${two(at.day)} ${two(at.hour)}-${two(at.minute)}';
  return '$dir$stem (تعارض $deviceLabel $stamp)$ext';
}

class FolderSyncPlanner {
  const FolderSyncPlanner({
    this.policy = ConflictPolicy.keepBoth,
    this.localLabel = 'هذا الجهاز',
    this.remoteLabel = 'الجهاز الآخر',
  });

  final ConflictPolicy policy;
  final String localLabel;
  final String remoteLabel;

  /// Build the plan. [now] stamps conflict-copy names.
  SyncPlan plan({
    required SyncManifest base,
    required SyncManifest local,
    required SyncManifest remote,
    required DateTime now,
  }) {
    final paths = <String>{
      ...base.entries.keys,
      ...local.entries.keys,
      ...remote.entries.keys,
    }.toList()
      ..sort();
    final actions = <SyncAction>[];

    for (final path in paths) {
      final b = base[path];
      final l = local[path];
      final r = remote[path];
      final localChanged = !_same(b, l);
      final remoteChanged = !_same(b, r);

      if (!localChanged && !remoteChanged) continue;
      if (localChanged && !remoteChanged) {
        actions.add(_propagate(path, l, fromLocal: true));
        continue;
      }
      if (remoteChanged && !localChanged) {
        actions.add(_propagate(path, r, fromLocal: false));
        continue;
      }
      // Both changed.
      if (_same(l, r)) continue; // identical change converges silently.
      actions.add(_conflict(path, l, r, now));
    }
    return SyncPlan(actions);
  }

  bool _same(SyncFileState? a, SyncFileState? b) {
    if (a == null || b == null) {
      // Absent vs tombstone both mean "not present".
      final other = a ?? b;
      return other == null || other.deleted;
    }
    return a.sameContentAs(b);
  }

  SyncAction _propagate(String path, SyncFileState? state,
      {required bool fromLocal}) {
    final gone = state == null || state.deleted;
    if (fromLocal) {
      return gone
          ? SyncAction(
              kind: SyncActionKind.deleteRemote,
              path: path,
              reason: 'اتحذف هنا، يتحذف هناك')
          : SyncAction(
              kind: SyncActionKind.upload,
              path: path,
              reason: 'اتغير هنا بس، يترفع');
    }
    return gone
        ? SyncAction(
            kind: SyncActionKind.deleteLocal,
            path: path,
            reason: 'اتحذف هناك، يتحذف هنا')
        : SyncAction(
            kind: SyncActionKind.download,
            path: path,
            reason: 'اتغير هناك بس، يتنزل');
  }

  SyncAction _conflict(
      String path, SyncFileState? l, SyncFileState? r, DateTime now) {
    final localGone = l == null || l.deleted;
    final remoteGone = r == null || r.deleted;
    final deleteVsEdit = localGone != remoteGone;
    final kind = switch (policy) {
      ConflictPolicy.keepBoth => SyncActionKind.conflictKeepBoth,
      ConflictPolicy.localWins => SyncActionKind.conflictLocalWins,
      ConflictPolicy.remoteWins => SyncActionKind.conflictRemoteWins,
      ConflictPolicy.newestWins => _newest(l, r),
    };
    return SyncAction(
      kind: kind,
      path: path,
      reason: deleteVsEdit
          ? 'تعارض حذف ضد تعديل'
          : 'تعارض: اتغير على الجهازين',
      conflictCopyPath: kind == SyncActionKind.conflictKeepBoth
          ? conflictCopyName(path, remoteLabel, now)
          : null,
    );
  }

  SyncActionKind _newest(SyncFileState? l, SyncFileState? r) {
    final lm = (l == null || l.deleted) ? -1 : l.modifiedMs;
    final rm = (r == null || r.deleted) ? -1 : r.modifiedMs;
    // An edit always beats a delete under newestWins: never lose data
    // to a tombstone just because clocks differ.
    if (lm < 0) return SyncActionKind.conflictRemoteWins;
    if (rm < 0) return SyncActionKind.conflictLocalWins;
    return lm >= rm
        ? SyncActionKind.conflictLocalWins
        : SyncActionKind.conflictRemoteWins;
  }
}

/// Append-only change log: what synced, which direction, and why.
/// Capped so it cannot grow without bound; newest entries kept.
class SyncChangeLog {
  SyncChangeLog({this.maxEntries = 500});

  final int maxEntries;
  final List<SyncLogEntry> _entries = [];

  List<SyncLogEntry> get entries => List.unmodifiable(_entries);

  void record(SyncAction action, DateTime at, {bool applied = true}) {
    _entries.add(SyncLogEntry(
      at: at,
      path: action.path,
      kind: action.kind,
      reason: action.reason,
      applied: applied,
      conflictCopyPath: action.conflictCopyPath,
    ));
    while (_entries.length > maxEntries) {
      _entries.removeAt(0);
    }
  }

  void recordPlan(SyncPlan plan, DateTime at) {
    for (final action in plan.actions) {
      record(action, at);
    }
  }

  Map<String, Object?> toJson() => {
        'entries': [for (final e in _entries) e.toJson()],
      };

  void loadJson(Map<String, Object?> json) {
    _entries
      ..clear()
      ..addAll([
        for (final raw in (json['entries'] as List? ?? const []))
          if (raw is Map) SyncLogEntry.fromJson(raw.cast<String, Object?>()),
      ]);
    while (_entries.length > maxEntries) {
      _entries.removeAt(0);
    }
  }
}

class SyncLogEntry {
  const SyncLogEntry({
    required this.at,
    required this.path,
    required this.kind,
    required this.reason,
    required this.applied,
    this.conflictCopyPath,
  });

  final DateTime at;
  final String path;
  final SyncActionKind kind;
  final String reason;
  final bool applied;
  final String? conflictCopyPath;

  Map<String, Object?> toJson() => {
        'at': at.toIso8601String(),
        'path': path,
        'kind': kind.name,
        'reason': reason,
        'applied': applied,
        'conflictCopyPath': conflictCopyPath,
      };

  factory SyncLogEntry.fromJson(Map<String, Object?> json) => SyncLogEntry(
        at: DateTime.tryParse(json['at'] as String? ?? '') ??
            DateTime.fromMillisecondsSinceEpoch(0),
        path: json['path'] as String? ?? '',
        kind: SyncActionKind.values.firstWhere(
          (k) => k.name == json['kind'],
          orElse: () => SyncActionKind.upload,
        ),
        reason: json['reason'] as String? ?? '',
        applied: json['applied'] as bool? ?? false,
        conflictCopyPath: json['conflictCopyPath'] as String?,
      );
}