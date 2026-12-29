import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:turbodrop/engine/pairing_candidate_runner.dart';
import 'package:turbodrop/engine/turbo_engine.dart';

void main() {
  test('hanging candidate times out and the next candidate succeeds', () async {
    final attempts = <String>[];
    final watch = Stopwatch()..start();
    final outcome = await redeemPairingCandidates(
      candidateIps: const ['192.168.99.99', '192.168.1.20'],
      perCandidateTimeout: const Duration(milliseconds: 150),
      totalTimeout: const Duration(seconds: 2),
      attempt: (ip) {
        attempts.add(ip);
        if (ip.endsWith('.99')) {
          return Completer<PairingRedeemResult>().future;
        }
        return Future.value(
          const PairingRedeemResult(
            sessionToken: '0123456789abcdef0123456789abcdef',
          ),
        );
      },
    );
    watch.stop();
    expect(outcome.ok, isTrue);
    expect(attempts, ['192.168.99.99', '192.168.1.20']);
    expect(watch.elapsed, lessThan(const Duration(seconds: 1)));
  });

  test('unanimous ticket rejection stops without retry rounds', () async {
    var calls = 0;
    final outcome = await redeemPairingCandidates(
      candidateIps: const ['192.168.1.20', '192.168.43.1'],
      attempt: (_) async {
        calls++;
        return const PairingRedeemResult(
          failure: PairingRedeemFailure.ticketRejected,
        );
      },
    );
    expect(outcome.ok, isFalse);
    expect(outcome.sawTicketRejection, isTrue);
    expect(outcome.sawUnreachable, isFalse);
    expect(calls, 2);
  });

  test('transient failure retries the same claim path until success', () async {
    var calls = 0;
    final outcome = await redeemPairingCandidates(
      candidateIps: const ['192.168.1.20'],
      totalTimeout: const Duration(seconds: 2),
      backoff: (_) => const Duration(milliseconds: 10),
      attempt: (_) async {
        calls++;
        return calls < 3
            ? const PairingRedeemResult(
                failure: PairingRedeemFailure.unreachable,
              )
            : const PairingRedeemResult(
                sessionToken: '0123456789abcdef0123456789abcdef',
              );
      },
    );
    expect(outcome.ok, isTrue);
    expect(calls, 3);
  });
}
