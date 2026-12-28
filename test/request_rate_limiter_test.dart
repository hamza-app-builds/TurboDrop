import 'package:flutter_test/flutter_test.dart';
import 'package:turbodrop/engine/request_rate_limiter.dart';

void main() {
  test('limits bursts per remote peer and recovers after the sliding window', () {
    final limiter = SlidingWindowRateLimiter(
      maxRequests: 2,
      window: const Duration(seconds: 10),
    );
    final start = DateTime.utc(2026, 12, 28, 7);

    expect(limiter.allow('192.0.2.10', now: start), isTrue);
    expect(
      limiter.allow('192.0.2.10', now: start.add(const Duration(seconds: 1))),
      isTrue,
    );
    expect(
      limiter.allow('192.0.2.10', now: start.add(const Duration(seconds: 2))),
      isFalse,
    );

    // A different remote peer has an independent budget.
    expect(limiter.allow('192.0.2.11', now: start), isTrue);

    // The first request has aged out of the 10-second window.
    expect(
      limiter.allow('192.0.2.10', now: start.add(const Duration(seconds: 10))),
      isTrue,
    );
  });

  test('rejects an empty key and can be reset explicitly', () {
    final limiter = SlidingWindowRateLimiter(
      maxRequests: 1,
      window: const Duration(seconds: 10),
    );
    final now = DateTime.utc(2026, 12, 28, 7);

    expect(limiter.allow(''), isFalse);
    expect(limiter.allow('peer', now: now), isTrue);
    expect(limiter.allow('peer', now: now), isFalse);
    limiter.clear();
    expect(limiter.allow('peer', now: now), isTrue);
  });
}
