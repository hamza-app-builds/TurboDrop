import 'zero_data_guard.dart';

/// T1 — data guard actually wired into every send/receive.
///
/// AppController owns one instance from construction (not only after a
/// pairing pipeline exists) and consults it before any byte moves and
/// on every network-path change. A cellular / metered / unbound /
/// non-local path refuses the start and latches a stop mid-transfer,
/// so a switch to mobile data halts new files instead of draining
/// the bundle. The authenticated [TransferPipeline] keeps its own
/// guard for block-level checks; this coordinator is the always-on
/// gate for the engine paths that existed before it.
class DataGuardCoordinator {
  DataGuardCoordinator({ZeroDataGuard? guard})
      : _guard = guard ?? ZeroDataGuard();

  final ZeroDataGuard _guard;
  String? _activeSessionId;
  bool _stopped = false;
  String? _stopCode;

  bool get active => _activeSessionId != null && !_stopped;
  bool get stopped => _stopped;
  String? get stopCode => _stopCode;
  ZeroDataProof get proof => _guard.proof();

  /// Gate a send or receive session. Refuses (and does not start)
  /// unless [path] is a bound local path to a local [peerAddress].
  ZeroDataDecision begin({
    required String sessionId,
    required String peerAddress,
    required NetworkPathSnapshot? path,
  }) {
    if (path == null) {
      _stopped = true;
      _stopCode = 'path_lost';
      return const ZeroDataDecision(
        ZeroDataAction.stop,
        'path_lost',
        'المسار المحلي غير مؤكد، فلم يبدأ النقل لحماية الباقة.',
      );
    }
    final decision = _guard.begin(
      sessionId: sessionId,
      peerAddress: peerAddress,
      path: path,
    );
    if (decision.allowed) {
      _activeSessionId = sessionId;
      _stopped = false;
      _stopCode = null;
    } else {
      _stopped = true;
      _stopCode = decision.code;
    }
    return decision;
  }

  /// OS network-change entry point. Switching to mobile data (or any
  /// non-local/unbound path) latches the stop; callers must not start
  /// new files after a stop decision.
  ZeroDataDecision onPathChange(NetworkPathSnapshot? path) {
    final decision = _guard.onPathChange(path);
    if (!decision.allowed) {
      _stopped = true;
      _stopCode = decision.code;
    }
    return decision;
  }

  /// Per-file re-check inside a running session.
  bool get mayStartNextFile => active;

  void end() {
    _guard.end();
    _activeSessionId = null;
  }
}
