import 'package:flutter_test/flutter_test.dart';
import 'package:turbodrop/engine/device_identity.dart';
import 'package:turbodrop/engine/vault_lockout_store.dart';

class _MemoryStorage implements SecureIdentityStorage {
  final Map<String, String> values = {};

  @override
  Future<String?> read(String key) async => values[key];

  @override
  Future<void> write(String key, String value) async => values[key] = value;

  @override
  Future<void> delete(String key) async => values.remove(key);
}

void main() {
  test('lockout persists across store instances (process restart)', () async {
    final storage = _MemoryStorage();
    final t0 = DateTime.fromMillisecondsSinceEpoch(1700000000000);
    var store = VaultLockoutStore(storage: storage);
    for (var i = 0; i < 5; i++) {
      await store.recordFailure(now: t0);
    }
    // A fresh store over the same secure storage models app restart.
    store = VaultLockoutStore(storage: storage);
    final state = await store.load(now: t0.add(const Duration(seconds: 10)));
    expect(state.failedAttempts, 5);
    expect(state.isLockedAt(t0.add(const Duration(seconds: 10))), isTrue);
    expect(state.isLockedAt(t0.add(const Duration(seconds: 31))), isFalse);
  });

  test('lockout escalates exponentially and caps at 900 seconds', () async {
    final storage = _MemoryStorage();
    final store = VaultLockoutStore(storage: storage);
    final t0 = DateTime.fromMillisecondsSinceEpoch(1700000000000);
    VaultLockoutState? state;
    for (var i = 0; i < 12; i++) {
      state = await store.recordFailure(now: t0);
    }
    expect(
      state!.lockoutUntil!.difference(t0).inSeconds,
      VaultLockoutStore.maxLockoutSeconds,
    );
  });

  test('clock rollback extends instead of expiring the lockout', () async {
    final storage = _MemoryStorage();
    final store = VaultLockoutStore(storage: storage);
    final t0 = DateTime.fromMillisecondsSinceEpoch(1700000000000);
    for (var i = 0; i < 5; i++) {
      await store.recordFailure(now: t0);
    }
    final rolledBack = t0.subtract(const Duration(hours: 1));
    final state = await store.load(now: rolledBack);
    expect(state.isLockedAt(rolledBack.add(const Duration(minutes: 59))),
        isTrue);
  });

  test('success clears the persisted counter', () async {
    final storage = _MemoryStorage();
    final store = VaultLockoutStore(storage: storage);
    await store.recordFailure();
    await store.recordSuccess();
    final state = await store.load();
    expect(state.failedAttempts, 0);
    expect(state.lockoutUntil, isNull);
  });

  test('corrupt state fails closed instead of resetting', () async {
    final storage = _MemoryStorage()
      ..values[VaultLockoutStore.storageKey] = 'not-json';
    final store = VaultLockoutStore(storage: storage);
    final now = DateTime.now();
    final state = await store.load(now: now);
    expect(state.isLockedAt(now), isTrue);
  });

  // TD-007: restart + clock manipulation matrix.
  test('failure during clock rollback never shortens the deadline', () async {
    final storage = _MemoryStorage();
    final t0 = DateTime.fromMillisecondsSinceEpoch(1700000000000);
    var store = VaultLockoutStore(storage: storage);
    for (var i = 0; i < 5; i++) {
      await store.recordFailure(now: t0);
    }
    // Restart with the wall clock rolled back one hour, then fail again.
    store = VaultLockoutStore(storage: storage);
    final rolledBack = t0.subtract(const Duration(hours: 1));
    final after = await store.recordFailure(now: rolledBack);
    expect(after.failedAttempts, 6);
    // Original deadline was t0+30s, rollback-extended to t0+1h30s; the
    // new failure must not pull it back to rolledBack+60s.
    expect(
      after.lockoutUntil,
      t0.add(const Duration(hours: 1, seconds: 30)),
    );
    // And it survives another restart at the true time.
    final reloaded = await VaultLockoutStore(storage: storage).load(now: t0);
    expect(reloaded.isLockedAt(t0.add(const Duration(minutes: 59))), isTrue);
  });

  test('repeated rollback loads do not compound the extension', () async {
    final storage = _MemoryStorage();
    final t0 = DateTime.fromMillisecondsSinceEpoch(1700000000000);
    final store = VaultLockoutStore(storage: storage);
    for (var i = 0; i < 5; i++) {
      await store.recordFailure(now: t0);
    }
    final rolledBack = t0.subtract(const Duration(hours: 1));
    final first = await store.load(now: rolledBack);
    final second = await VaultLockoutStore(storage: storage)
        .load(now: rolledBack);
    expect(second.lockoutUntil, first.lockoutUntil);
  });

  test('forward clock jump past the deadline expires, count is kept',
      () async {
    final storage = _MemoryStorage();
    final t0 = DateTime.fromMillisecondsSinceEpoch(1700000000000);
    final store = VaultLockoutStore(storage: storage);
    for (var i = 0; i < 5; i++) {
      await store.recordFailure(now: t0);
    }
    final later = t0.add(const Duration(days: 1));
    final state = await VaultLockoutStore(storage: storage).load(now: later);
    expect(state.isLockedAt(later), isFalse);
    // The attempt count is not forgotten: one more failure escalates
    // straight to the next window instead of restarting at free tries.
    final after = await store.recordFailure(now: later);
    expect(after.failedAttempts, 6);
    expect(after.lockoutUntil, later.add(const Duration(seconds: 60)));
  });

  test('malformed persisted records fail closed, never throw or reset',
      () async {
    final now = DateTime.fromMillisecondsSinceEpoch(1700000000000);
    const malformed = [
      '[]',
      '"locked"',
      '{"attempts":"5","lockoutUntilMs":null,"lastSeenMs":1700000000000}',
      '{"attempts":5.5,"lockoutUntilMs":null,"lastSeenMs":1700000000000}',
      '{"attempts":-3,"lockoutUntilMs":null,"lastSeenMs":1700000000000}',
      '{"attempts":0,"lockoutUntilMs":null}',
      '{"attempts":9,"lockoutUntilMs":null,"lastSeenMs":1700000000000}',
      '{"attempts":9,"lockoutUntilMs":"soon","lastSeenMs":1700000000000}',
      '{"attempts":9,"lockoutUntilMs":1700000030000,"lastSeenMs":-1}',
    ];
    for (final raw in malformed) {
      final storage = _MemoryStorage()
        ..values[VaultLockoutStore.storageKey] = raw;
      final state = await VaultLockoutStore(storage: storage).load(now: now);
      expect(state.isLockedAt(now), isTrue, reason: raw);
      expect(
        state.failedAttempts,
        greaterThanOrEqualTo(VaultLockoutStore.freeAttempts),
        reason: raw,
      );
    }
  });
}