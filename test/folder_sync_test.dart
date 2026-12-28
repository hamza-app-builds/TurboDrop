import 'package:flutter_test/flutter_test.dart';
import 'package:turbodrop/engine/folder_sync.dart';

void main() {
  final now = DateTime(2026, 12, 28, 21, 30);

  SyncFileState f(String path, String hash, {int ms = 1000}) =>
      SyncFileState(path: path, hash: hash, size: 10, modifiedMs: ms);
  SyncFileState tomb(String path) =>
      SyncFileState(path: path, hash: '', size: 0, modifiedMs: 2000, deleted: true);

  SyncPlan plan(SyncManifest base, SyncManifest local, SyncManifest remote,
          {ConflictPolicy policy = ConflictPolicy.keepBoth}) =>
      FolderSyncPlanner(policy: policy)
          .plan(base: base, local: local, remote: remote, now: now);

  test('unchanged everywhere produces an empty plan', () {
    final m = SyncManifest([f('a.txt', 'h1')]);
    expect(plan(m, m, m).isEmpty, isTrue);
  });

  test('one-sided change propagates in the right direction', () {
    final base = SyncManifest([f('a.txt', 'h1'), f('b.txt', 'h1')]);
    final local = SyncManifest([f('a.txt', 'h2'), f('b.txt', 'h1')]);
    final remote = SyncManifest([f('a.txt', 'h1'), f('b.txt', 'h3')]);
    final p = plan(base, local, remote);
    expect(p.actions.map((a) => (a.path, a.kind)), [
      ('a.txt', SyncActionKind.upload),
      ('b.txt', SyncActionKind.download),
    ]);
  });

  test('new files on each side sync both ways, sorted', () {
    final p = plan(SyncManifest(const []),
        SyncManifest([f('z.txt', 'h1')]), SyncManifest([f('a.txt', 'h1')]));
    expect(p.actions.map((a) => a.path), ['a.txt', 'z.txt']);
    expect(p.actions.first.kind, SyncActionKind.download);
    expect(p.actions.last.kind, SyncActionKind.upload);
  });

  test('deletion propagates via tombstone, no resurrection', () {
    final base = SyncManifest([f('a.txt', 'h1')]);
    final p = plan(base, SyncManifest([tomb('a.txt')]), base);
    expect(p.actions.single.kind, SyncActionKind.deleteRemote);
    final p2 = plan(base, base, SyncManifest([tomb('a.txt')]));
    expect(p2.actions.single.kind, SyncActionKind.deleteLocal);
  });

  test('identical change on both sides converges with no action', () {
    final base = SyncManifest([f('a.txt', 'h1')]);
    final changed = SyncManifest([f('a.txt', 'h2')]);
    expect(plan(base, changed, changed).isEmpty, isTrue);
    final gone = SyncManifest([tomb('a.txt')]);
    expect(plan(base, gone, gone).isEmpty, isTrue);
  });

  test('both changed differently: keepBoth preserves a conflict copy', () {
    final base = SyncManifest([f('docs/report.pdf', 'h1')]);
    final p = plan(base, SyncManifest([f('docs/report.pdf', 'h2')]),
        SyncManifest([f('docs/report.pdf', 'h3')]));
    final a = p.actions.single;
    expect(a.kind, SyncActionKind.conflictKeepBoth);
    expect(a.conflictCopyPath,
        'docs/report (تعارض الجهاز الآخر 2026-12-28 21-30).pdf');
    expect(p.conflicts.length, 1);
  });

  test('delete-vs-edit is a conflict, never a silent delete', () {
    final base = SyncManifest([f('a.txt', 'h1')]);
    final p = plan(base, SyncManifest([tomb('a.txt')]),
        SyncManifest([f('a.txt', 'h2')]));
    expect(p.actions.single.isConflict, isTrue);
    expect(p.actions.single.reason, contains('حذف ضد تعديل'));
  });

  test('policies: localWins, remoteWins, newestWins (edit beats delete)', () {
    final base = SyncManifest([f('a.txt', 'h1')]);
    final local = SyncManifest([f('a.txt', 'h2', ms: 5000)]);
    final remote = SyncManifest([f('a.txt', 'h3', ms: 9000)]);
    expect(plan(base, local, remote, policy: ConflictPolicy.localWins)
        .actions.single.kind, SyncActionKind.conflictLocalWins);
    expect(plan(base, local, remote, policy: ConflictPolicy.remoteWins)
        .actions.single.kind, SyncActionKind.conflictRemoteWins);
    expect(plan(base, local, remote, policy: ConflictPolicy.newestWins)
        .actions.single.kind, SyncActionKind.conflictRemoteWins);
    // Newest: a tombstone never beats a live edit.
    final p = plan(base, SyncManifest([tomb('a.txt')]), remote,
        policy: ConflictPolicy.newestWins);
    expect(p.actions.single.kind, SyncActionKind.conflictRemoteWins);
  });

  test('unsafe paths are rejected from manifests', () {
    expect(normalizeSyncPath('../evil.txt'), isNull);
    expect(normalizeSyncPath('/abs.txt'), isNull);
    expect(normalizeSyncPath('a//b.txt'), isNull);
    expect(normalizeSyncPath(r'a\b.txt'), 'a/b.txt');
    expect(normalizeSyncPath('./a.txt'), 'a.txt');
    final m = SyncManifest([f('../evil.txt', 'h1'), f('ok.txt', 'h1')]);
    expect(m.entries.keys, ['ok.txt']);
  });

  test('manifest and change log round-trip through JSON, log is capped', () {
    final m = SyncManifest([f('a.txt', 'h1'), tomb('b.txt')]);
    final back = SyncManifest.fromJson(m.toJson());
    expect(back['a.txt']!.hash, 'h1');
    expect(back['b.txt']!.deleted, isTrue);

    final log = SyncChangeLog(maxEntries: 2);
    final p = plan(SyncManifest(const []),
        SyncManifest([f('a.txt', 'h1'), f('b.txt', 'h1'), f('c.txt', 'h1')]),
        SyncManifest(const []));
    log.recordPlan(p, now);
    expect(log.entries.length, 2);
    expect(log.entries.last.path, 'c.txt');
    final restored = SyncChangeLog()..loadJson(log.toJson());
    expect(restored.entries.length, 2);
    expect(restored.entries.first.kind, SyncActionKind.upload);
    expect(restored.entries.first.reason, contains('يترفع'));
  });
}