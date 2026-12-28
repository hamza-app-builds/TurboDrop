import 'dart:collection';

/// Per-key sliding-window request limiter for authenticated transfer writes.
class SlidingWindowRateLimiter {
  SlidingWindowRateLimiter({
    required this.maxRequests,
    required this.window,
  }) : assert(maxRequests > 0), assert(window > Duration.zero);

  final int maxRequests;
  final Duration window;
  final Map<String, Queue<int>> _timestampsByKey = {};

  bool allow(String key, {DateTime? now}) {
    if (key.isEmpty) return false;
    final timestamp = (now ?? DateTime.now()).microsecondsSinceEpoch;
    final cutoff = timestamp - window.inMicroseconds;
    final timestamps = _timestampsByKey.putIfAbsent(key, Queue<int>.new);
    while (timestamps.isNotEmpty && timestamps.first <= cutoff) {
      timestamps.removeFirst();
    }
    if (timestamps.length >= maxRequests) return false;
    timestamps.addLast(timestamp);
    return true;
  }

  void clear() => _timestampsByKey.clear();
}
