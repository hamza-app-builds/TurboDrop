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
}