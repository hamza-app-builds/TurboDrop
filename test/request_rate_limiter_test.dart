import 'package:flutter_test/flutter_test.dart';
import 'package:turbodrop/engine/request_rate_limiter.dart';

void main() {
  test('sliding window limiter blocks bursts per key and recovers', () {
    final limiter = SlidingWindowRateLimiter(
      maxRequests: 3,
      window: const Duration(seconds: 10),
    );
    final t0 = DateTime.fromMillisecondsSinceEpoch(1700000000000);
    expect(limiter.allow('192.168.1.5', now: t0), isTrue);
    expect(limiter.allow('192.168.1.5', now: t0), isTrue);
    expect(limiter.allow('192.168.1.5', now: t0), isTrue);
    expect(limiter.allow('192.168.1.5', now: t0), isFalse);
    // A different peer is unaffected.
    expect(limiter.allow('192.168.1.6', now: t0), isTrue);
    // After the window slides past, the first peer recovers.
    expect(
      limiter.allow('192.168.1.5', now: t0.add(const Duration(seconds: 11))),
      isTrue,
    );
    expect(limiter.allow('', now: t0), isFalse);
  });
}
