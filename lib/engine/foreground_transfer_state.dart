import 'dart:convert';

import 'package:cryptography/cryptography.dart';

/// TD-009 — foreground-service recovery contract and durable transfer
/// state.
///
/// The Android `TransferForegroundService` is a user-visible shell
/// around a listener owned by the Flutter process. It therefore:
/// * runs as `dataSync` with a persistent notification,
/// * returns `START_NOT_STICKY` — restarting the service alone would
///   resurrect a notification with no listener behind it, and
/// * stops cleanly on the Android 15+ `onTimeout` callback.
///
/// Recovery after timeout / task removal / process death is driven by
/// this durable state, never by the service alone: an interrupted
/// transfer may resume only after the peer re-authenticates, and only
/// from verified progress. This unit is the contract + state codec;
/// wiring it into every live transfer path and proving it on physical
/// Android devices remains open in the defect register.
class ForegroundServiceContract {
  const ForegroundServiceContract._();

  static const String androidServiceType = 'dataSync';
  static const String androidStartMode = 'START_NOT_STICKY';
  static const bool notificationRequired = true;

  /// The service must never restart itself into an orphan notification.
  static const bool serviceMayRestartAlone = false;

  /// Interrupted transfers always require peer re-authentication
  /// before any byte moves again.
  static const bool resumeRequiresPeerReauthentication = true;
}

enum ForegroundTransferPhase {
  active,
  interruptedTimeout,
  interruptedTaskRemoved,
  interruptedProcessDeath,
  completed,
  cancelled,
}

extension ForegroundTransferPhaseX on ForegroundTransferPhase {
  bool get isInterrupted => switch (this) {
        ForegroundTransferPhase.interruptedTimeout ||
        ForegroundTransferPhase.interruptedTaskRemoved ||
        ForegroundTransferPhase.interruptedProcessDeath =>
          true,
        _ => false,
      };

  bool get isTerminal =>
      this == ForegroundTransferPhase.completed ||
      this == ForegroundTransferPhase.cancelled;
}

/// Durable snapshot of one in-flight transfer, persisted atomically by
/// `ForegroundTransferStateStore` (IO) so process death cannot invent
/// or lose verified progress.
class ForegroundTransferState {
  ForegroundTransferState({
    required this.sessionId,
    required this.peerFingerprint,
    required this.totalBytes,
    required this.verifiedBytes,
    required this.phase,
    required this.updatedAt,
    this.generation = 0,
  }) {
    if (sessionId.isEmpty || peerFingerprint.isEmpty) {
      throw ArgumentError('sessionId and peerFingerprint are required');
    }
    if (totalBytes < 0 || verifiedBytes < 0 || verifiedBytes > totalBytes) {
      throw ArgumentError('verifiedBytes must be within totalBytes');
    }
    if (generation < 0) throw ArgumentError('generation must be >= 0');
  }

  final String sessionId;

  /// Verified peer identity the progress is bound to; a different peer
  /// can never inherit it.
  final String peerFingerprint;
  final int totalBytes;

  /// Bytes received *and hash-verified* before the snapshot.
  final int verifiedBytes;
  final ForegroundTransferPhase phase;
  final DateTime updatedAt;
  final int generation;

  ForegroundTransferState _copy({
    int? verifiedBytes,
    ForegroundTransferPhase? phase,
    required DateTime now,
  }) =>
      ForegroundTransferState(
        sessionId: sessionId,
        peerFingerprint: peerFingerprint,
        totalBytes: totalBytes,
        verifiedBytes: verifiedBytes ?? this.verifiedBytes,
        phase: phase ?? this.phase,
        updatedAt: now,
        generation: generation + 1,
      );

  /// Progress is monotonic: verified bytes never move backwards, and
  /// only an active transfer can advance.
  ForegroundTransferState recordVerifiedBytes(int bytes, {DateTime? now}) {
    if (phase != ForegroundTransferPhase.active) {
      throw StateError('cannot record progress while $phase');
    }
    if (bytes < verifiedBytes || bytes > totalBytes) {
      throw ArgumentError.value(bytes, 'bytes', 'progress is monotonic');
    }
    return _copy(verifiedBytes: bytes, now: now ?? DateTime.now());
  }

  ForegroundTransferState interrupt(
    ForegroundTransferPhase reason, {
    DateTime? now,
  }) {
    if (!reason.isInterrupted) {
      throw ArgumentError.value(reason, 'reason', 'not an interruption');
    }
    if (phase.isTerminal) return this;
    return _copy(phase: reason, now: now ?? DateTime.now());
  }

  /// Completion requires every byte verified; a partial transfer can
  /// never be marked complete by a lifecycle callback.
  ForegroundTransferState complete({DateTime? now}) {
    if (verifiedBytes != totalBytes) {
      throw StateError('cannot complete with unverified bytes remaining');
    }
    return _copy(
      phase: ForegroundTransferPhase.completed,
      now: now ?? DateTime.now(),
    );
  }

  ForegroundTransferState cancel({DateTime? now}) {
    if (phase == ForegroundTransferPhase.completed) return this;
    return _copy(
      phase: ForegroundTransferPhase.cancelled,
      now: now ?? DateTime.now(),
    );
  }

  Map<String, Object?> _payload() => {
        'version': 1,
        'sessionId': sessionId,
        'peerFingerprint': peerFingerprint,
        'totalBytes': totalBytes,
        'verifiedBytes': verifiedBytes,
        'phase': phase.name,
        'updatedAt': updatedAt.toUtc().toIso8601String(),
        'generation': generation,
      };

  /// Checksummed checkpoint; any torn/tampered write is rejected whole.
  Future<String> encode() async {
    final payload = jsonEncode(_payload());
    final digest = await Sha256().hash(utf8.encode(payload));
    return jsonEncode({
      'payload': payload,
      'checksumHex': _hex(digest.bytes),
    });
  }

  static Future<ForegroundTransferState> decode(String encoded) async {
    final outer = jsonDecode(encoded);
    if (outer is! Map) throw const FormatException('malformed state');
    final payload = outer['payload'];
    final checksum = outer['checksumHex'];
    if (payload is! String || checksum is! String) {
      throw const FormatException('malformed state');
    }
    final digest = await Sha256().hash(utf8.encode(payload));
    if (!_constantTimeEquals(_hex(digest.bytes), checksum.toLowerCase())) {
      throw const FormatException('state checksum mismatch');
    }
    final json = jsonDecode(payload);
    if (json is! Map || json['version'] != 1) {
      throw const FormatException('unsupported state version');
    }
    final sessionId = json['sessionId'];
    final peerFingerprint = json['peerFingerprint'];
    final totalBytes = json['totalBytes'];
    final verifiedBytes = json['verifiedBytes'];
    final phaseName = json['phase'];
    final updatedAtRaw = json['updatedAt'];
    final generation = json['generation'];
    if (sessionId is! String ||
        peerFingerprint is! String ||
        totalBytes is! int ||
        verifiedBytes is! int ||
        phaseName is! String ||
        updatedAtRaw is! String ||
        generation is! int) {
      throw const FormatException('malformed state fields');
    }
    final phase = ForegroundTransferPhase.values
        .where((p) => p.name == phaseName)
        .firstOrNull;
    if (phase == null) throw const FormatException('unknown phase');
    return ForegroundTransferState(
      sessionId: sessionId,
      peerFingerprint: peerFingerprint,
      totalBytes: totalBytes,
      verifiedBytes: verifiedBytes,
      phase: phase,
      updatedAt: DateTime.parse(updatedAtRaw),
      generation: generation,
    );
  }

  static String _hex(List<int> bytes) =>
      bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

  static bool _constantTimeEquals(String a, String b) {
    if (a.length != b.length) return false;
    var diff = 0;
    for (var i = 0; i < a.length; i++) {
      diff |= a.codeUnitAt(i) ^ b.codeUnitAt(i);
    }
    return diff == 0;
  }
}

/// What the app may do with a recovered state on next launch.
class ForegroundRecoveryDecision {
  const ForegroundRecoveryDecision({
    required this.resumable,
    required this.requiresPeerReauthentication,
    required this.mayRestartServiceAlone,
    required this.reason,
  });

  final bool resumable;
  final bool requiresPeerReauthentication;
  final bool mayRestartServiceAlone;
  final String reason;
}

/// Pure recovery policy. An `active` state found at launch means the
/// previous process died without a lifecycle callback, so it is
/// treated exactly like an explicit interruption.
ForegroundRecoveryDecision decideForegroundRecovery(
  ForegroundTransferState state, {
  required DateTime now,
  Duration ttl = const Duration(days: 7),
}) {
  if (state.phase.isTerminal) {
    return ForegroundRecoveryDecision(
      resumable: false,
      requiresPeerReauthentication: false,
      mayRestartServiceAlone: false,
      reason: 'transfer is ${state.phase.name}; nothing to resume',
    );
  }
  if (now.difference(state.updatedAt) > ttl) {
    return const ForegroundRecoveryDecision(
      resumable: false,
      requiresPeerReauthentication: false,
      mayRestartServiceAlone: false,
      reason: 'durable transfer state expired; start a new session',
    );
  }
  return ForegroundRecoveryDecision(
    resumable: true,
    requiresPeerReauthentication:
        ForegroundServiceContract.resumeRequiresPeerReauthentication,
    mayRestartServiceAlone:
        ForegroundServiceContract.serviceMayRestartAlone,
    reason: state.phase == ForegroundTransferPhase.active
        ? 'previous process died mid-transfer; resume only after peer '
            're-authentication from verified progress'
        : 'transfer was ${state.phase.name}; resume only after peer '
            're-authentication from verified progress',
  );
}
