import 'dart:async';

import 'turbo_engine.dart';

class PairingCandidateOutcome {
  const PairingCandidateOutcome({
    required this.result,
    required this.attemptedIps,
    required this.sawTicketRejection,
    required this.sawUnreachable,
    required this.sawRateLimit,
  });

  final PairingRedeemResult? result;
  final List<String> attemptedIps;
  final bool sawTicketRejection;
  final bool sawUnreachable;
  final bool sawRateLimit;

  bool get ok => result?.ok == true;
}

/// Tries pairing candidates in order with a hard timeout per candidate.
///
/// A hanging/dead candidate can never block authentication forever or
/// consume the ticket on the real peer: the same claim id is reused, so
/// redemption stays idempotent. Rounds repeat only while at least one
/// failure is transient (unreachable/rate-limited) and the deadline has
/// not passed; unanimous definitive ticket rejection stops immediately.
Future<PairingCandidateOutcome> redeemPairingCandidates({
  required List<String> candidateIps,
  required Future<PairingRedeemResult> Function(String ip) attempt,
  Duration perCandidateTimeout = const Duration(seconds: 5),
  Duration totalTimeout = const Duration(seconds: 30),
  Duration Function(int round)? backoff,
  void Function(String ip, int round)? onAttempt,
  Future<void> Function(Duration duration)? delay,
}) async {
  final attempted = <String>[];
  var sawTicketRejection = false;
  var sawUnreachable = false;
  var sawRateLimit = false;
  final deadline = DateTime.now().add(totalTimeout);
  final wait = delay ?? Future<void>.delayed;
  var round = 0;

  while (candidateIps.isNotEmpty) {
    round++;
    var rejectedThisRound = 0;
    var transientThisRound = 0;
    for (final ip in candidateIps) {
      attempted.add(ip);
      onAttempt?.call(ip, round);
      PairingRedeemResult result;
      try {
        result = await attempt(ip).timeout(perCandidateTimeout);
      } on TimeoutException {
        result = const PairingRedeemResult(
          failure: PairingRedeemFailure.unreachable,
        );
      }
      if (result.ok) {
        return PairingCandidateOutcome(
          result: result,
          attemptedIps: attempted,
          sawTicketRejection: sawTicketRejection,
          sawUnreachable: sawUnreachable,
          sawRateLimit: sawRateLimit,
        );
      }
      switch (result.failure) {
        case PairingRedeemFailure.ticketRejected:
          sawTicketRejection = true;
          rejectedThisRound++;
        case PairingRedeemFailure.rateLimited:
          sawRateLimit = true;
          transientThisRound++;
        case PairingRedeemFailure.invalid:
        case PairingRedeemFailure.unreachable:
        case null:
          sawUnreachable = true;
          transientThisRound++;
      }
    }
    if (rejectedThisRound == candidateIps.length && transientThisRound == 0) {
      break;
    }
    if (!DateTime.now().isBefore(deadline)) break;
    await wait(
      backoff?.call(round) ??
          Duration(milliseconds: 800 * (round < 4 ? round : 4)),
    );
  }

  return PairingCandidateOutcome(
    result: null,
    attemptedIps: attempted,
    sawTicketRejection: sawTicketRejection,
    sawUnreachable: sawUnreachable,
    sawRateLimit: sawRateLimit,
  );
}
