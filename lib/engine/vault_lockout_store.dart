import 'dart:convert';

import 'device_identity.dart';

/// Persistent vault failed-attempt lockout (TD-007).
///
/// State lives in platform secure storage (Android Keystore-backed /
/// iOS Keychain via [FlutterSecureIdentityStorage]), so process death,
/// app restart and task dismissal no longer reset the counter. A stored
/// last-seen timestamp makes wall-clock rollback fail closed: if the
/// clock moves backwards, the remaining lockout is extended by the
/// rollback delta instead of expiring early.
///
/// This is throttling, not a hardware attempt counter: a rooted device
/// or a full app-data wipe can still clear it, and that limit is stated
/// in the defect register rather than hidden.
class VaultLockoutState {
  const VaultLockoutState({
    required this.failedAttempts,
    required this.lockoutUntil,
  });

  final int failedAttempts;
  final DateTime? lockoutUntil;

  bool isLockedAt(DateTime now) =>
      lockoutUntil != null && now.isBefore(lockoutUntil!);
}

class VaultLockoutStore {
  VaultLockoutStore({required this.storage});

  factory VaultLockoutStore.platform() =>
      VaultLockoutStore(storage: FlutterSecureIdentityStorage());

  static const String storageKey = 'turbodrop.vault.lockout.v1';
  static const int freeAttempts = 5;
  static const int baseLockoutSeconds = 30;
  static const int maxLockoutSeconds = 900;

  final SecureIdentityStorage storage;

  Future<VaultLockoutState> load({DateTime? now}) async {
    final at = now ?? DateTime.now();
    final raw = await storage.read(storageKey);
    if (raw == null || raw.isEmpty) {
      return const VaultLockoutState(failedAttempts: 0, lockoutUntil: null);
    }
    final Map<String, dynamic> json;
    try {
      json = jsonDecode(raw) as Map<String, dynamic>;
    } on FormatException {
      // Corrupt lockout state fails closed for one base window rather
      // than silently resetting the counter to zero.
      return VaultLockoutState(
        failedAttempts: freeAttempts,
        lockoutUntil: at.add(const Duration(seconds: baseLockoutSeconds)),
      );
    }
    final attempts = (json['attempts'] as num?)?.toInt() ?? 0;
    final untilMs = (json['lockoutUntilMs'] as num?)?.toInt();
    final lastSeenMs = (json['lastSeenMs'] as num?)?.toInt();
    var until = untilMs == null
        ? null
        : DateTime.fromMillisecondsSinceEpoch(untilMs);
    if (until != null && lastSeenMs != null) {
      final rollbackMs = lastSeenMs - at.millisecondsSinceEpoch;
      if (rollbackMs > 0) {
        until = until.add(Duration(milliseconds: rollbackMs));
      }
    }
    return VaultLockoutState(failedAttempts: attempts, lockoutUntil: until);
  }

  Future<VaultLockoutState> recordFailure({DateTime? now}) async {
    final at = now ?? DateTime.now();
    final current = await load(now: at);
    final attempts = current.failedAttempts + 1;
    DateTime? until = current.lockoutUntil;
    if (attempts >= freeAttempts) {
      final shift = (attempts - freeAttempts).clamp(0, 5);
      final seconds =
          (baseLockoutSeconds * (1 << shift)).clamp(30, maxLockoutSeconds);
      until = at.add(Duration(seconds: seconds));
    }
    await _save(attempts, until, at);
    return VaultLockoutState(failedAttempts: attempts, lockoutUntil: until);
  }

  Future<void> recordSuccess() => storage.delete(storageKey);

  Future<void> _save(int attempts, DateTime? until, DateTime at) {
    return storage.write(
      storageKey,
      jsonEncode({
        'attempts': attempts,
        'lockoutUntilMs': until?.millisecondsSinceEpoch,
        'lastSeenMs': at.millisecondsSinceEpoch,
      }),
    );
  }
}