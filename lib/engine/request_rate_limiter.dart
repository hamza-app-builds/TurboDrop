import 'dart:collection';

/// Per-key sliding-window request limiter for authenticated transfer writes.
class SlidingWindowRateLimiter {
  SlidingWindowRateLimiter({
    required this.maxRequests,
    required this.window,
    this.maxTrackedKeys = 4096,
  })  : assert(maxRequests > 0),
        assert(window > Duration.zero),
        assert(maxTrackedKeys > 0);

  final int maxRequests;
  final Duration window;

  /// Hard memory bound for attacker-controlled remote-address keys.
  /// When full, expired keys are pruned; if all slots are still active, a
  /// previously unseen key is rejected rather than evicting an active peer
  /// and silently granting it a fresh rate-limit window.
  final int maxTrackedKeys;
  final Map<String, Queue<int>> _timestampsByKey = {};

  int get trackedKeyCount => _timestampsByKey.length;

  bool allow(String key, {DateTime? now}) {
    if (key.isEmpty) return false;
    final timestamp = (now ?? DateTime.now()).microsecondsSinceEpoch;
    final cutoff = timestamp - window.inMicroseconds;
    var timestamps = _timestampsByKey[key];

    if (timestamps == null) {
      if (_timestampsByKey.length >= maxTrackedKeys) {
        _timestampsByKey.removeWhere((_, requests) {
          while (requests.isNotEmpty && requests.first <= cutoff) {
            requests.removeFirst();
          }
          return requests.isEmpty;
        });
      }
      // Fail closed under key churn. Never evict a live peer's window.
      if (_timestampsByKey.length >= maxTrackedKeys) return false;
      timestamps = Queue<int>();
      _timestampsByKey[key] = timestamps;
    } else {
      while (timestamps.isNotEmpty && timestamps.first <= cutoff) {
        timestamps.removeFirst();
      }
    }

    if (timestamps.length >= maxRequests) return false;
    timestamps.addLast(timestamp);
    return true;
  }

  void clear() => _timestampsByKey.clear();
}
