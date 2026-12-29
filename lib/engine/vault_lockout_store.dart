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
    this.lastSeenAt,
  });

  final int failedAttempts;
  final DateTime? lockoutUntil;

  /// Latest wall-clock instant ever persisted with this state. It never
  /// moves backwards, so a clock rollback cannot shrink the rollback
  /// delta a later load computes (TD-007).
  final DateTime? lastSeenAt;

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
    VaultLockoutState failClosed() => VaultLockoutState(
      failedAttempts: freeAttempts,
      lockoutUntil: at.add(const Duration(seconds: baseLockoutSeconds)),
      lastSeenAt: at,
    );
    final Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } on FormatException {
      // Corrupt lockout state fails closed for one base window rather
      // than silently resetting the counter to zero.
      return failClosed();
    }
    if (decoded is! Map<String, dynamic>) return failClosed();
    // Every field must have exactly the type/range this store writes.
    // A tampered or torn record (string counters, fractional or
    // negative attempts, a lockout count with no deadline) must fail
    // closed, never throw into the unlock path or reset to zero.
    final attempts = decoded['attempts'];
    final untilMs = decoded['lockoutUntilMs'];
    final lastSeenMs = decoded['lastSeenMs'];
    if (attempts is! int || attempts < 0 || attempts > 1000000) {
      return failClosed();
    }
    if (untilMs != null && (untilMs is! int || untilMs < 0)) {
      return failClosed();
    }
    // This store always persists lastSeenMs; its absence means the
    // record was not written by a completed save.
    if (lastSeenMs is! int || lastSeenMs < 0) return failClosed();
    if (attempts >= freeAttempts && untilMs == null) return failClosed();
    var until = untilMs == null
        ? null
        : DateTime.fromMillisecondsSinceEpoch(untilMs as int);
    final lastSeen = DateTime.fromMillisecondsSinceEpoch(lastSeenMs);
    if (until != null) {
      final rollbackMs = lastSeen.millisecondsSinceEpoch -
          at.millisecondsSinceEpoch;
      if (rollbackMs > 0) {
        until = until.add(Duration(milliseconds: rollbackMs));
      }
    }
    return VaultLockoutState(
      failedAttempts: attempts,
      lockoutUntil: until,
      lastSeenAt: at.isAfter(lastSeen) ? at : lastSeen,
    );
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
      final candidate = at.add(Duration(seconds: seconds));
      // A failure recorded while the wall clock is rolled back must
      // never shorten an existing (rollback-extended) deadline:
      // `at + seconds` on a rolled-back clock can land far before the
      // deadline already in force.
      until = until != null && until.isAfter(candidate) ? until : candidate;
    }
    // lastSeen never moves backwards either.
    final lastSeen = current.lastSeenAt;
    final seenAt = lastSeen != null && lastSeen.isAfter(at) ? lastSeen : at;
    await _save(attempts, until, seenAt);
    return VaultLockoutState(
      failedAttempts: attempts,
      lockoutUntil: until,
      lastSeenAt: seenAt,
    );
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