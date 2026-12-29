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
  test('bounds attacker-controlled keys without evicting active rate windows', () {
    final limiter = SlidingWindowRateLimiter(
      maxRequests: 2,
      window: const Duration(seconds: 10),
      maxTrackedKeys: 2,
    );
    final t0 = DateTime.fromMillisecondsSinceEpoch(1700000000000);

    expect(limiter.allow('peer-a', now: t0), isTrue);
    expect(limiter.allow('peer-a', now: t0), isTrue);
    expect(limiter.allow('peer-a', now: t0), isFalse);
    expect(limiter.allow('peer-b', now: t0), isTrue);
    expect(limiter.trackedKeyCount, 2);

    // A new source cannot evict a still-active peer and reset its budget.
    expect(limiter.allow('peer-c', now: t0), isFalse);
    expect(limiter.allow('peer-a', now: t0), isFalse);
    expect(limiter.trackedKeyCount, 2);

    // Once the window expires, stale keys are pruned and capacity recovers.
    final afterWindow = t0.add(const Duration(seconds: 11));
    expect(limiter.allow('peer-c', now: afterWindow), isTrue);
    expect(limiter.trackedKeyCount, 1);
  });

  test('clear releases all tracked peer keys', () {
    final limiter = SlidingWindowRateLimiter(
      maxRequests: 1,
      window: const Duration(seconds: 10),
      maxTrackedKeys: 2,
    );
    final t0 = DateTime.fromMillisecondsSinceEpoch(1700000000000);
    expect(limiter.allow('peer-a', now: t0), isTrue);
    expect(limiter.trackedKeyCount, 1);
    limiter.clear();
    expect(limiter.trackedKeyCount, 0);
  });

}
