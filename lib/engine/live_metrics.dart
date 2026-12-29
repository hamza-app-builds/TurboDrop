/// Point 29 — live measurement dashboard model.
///
/// Pure, testable aggregation of *measured* transfer samples. Nothing here
/// invents telemetry: a value the platform did not measure stays null and
/// the UI must render it as "not measured", never as zero. In particular a
/// cellular-byte count of 0 is only meaningful when [cellularBytesMeasured]
/// is true; otherwise the dashboard must not claim "zero data usage".
library;

/// Why the transfer is slower than its observed peak, in plain terms.
enum SlowdownReason {
  /// No slowdown detected, or not enough samples yet.
  none,

  /// Bytes stopped moving while items are still transferring.
  stalled,

  /// Current speed collapsed far below the observed peak.
  speedCollapse,

  /// Measured thermal pressure is high.
  thermal,

  /// Measured battery level is low.
  lowBattery,

  /// Measured round-trip time is high.
  highLatency,

  /// Measured packet loss is high.
  packetLoss,

  /// One lane carries almost everything while others idle.
  laneImbalance,
}

/// One measured instant of a transfer session.
class LiveMetricsSample {
  const LiveMetricsSample({
    required this.at,
    required this.transferredBytes,
    required this.totalBytes,
    required this.speedMBps,
    required this.activeLanes,
    this.laneSpeedsMBps = const [],
    this.thermalPressure,
    this.batteryPercent,
    this.roundTripMs,
    this.packetLossPercent,
    this.cellularBytes,
  });

  final DateTime at;
  final int transferredBytes;
  final int totalBytes;

  /// Measured aggregate speed at this instant (MB/s).
  final double speedMBps;

  /// Number of application lanes actively transferring.
  final int activeLanes;

  /// Measured per-lane speeds when the engine reports them; empty when it
  /// does not. Never synthesize a distribution from the aggregate.
  final List<double> laneSpeedsMBps;

  /// 0 = cool, 1 = severe. Null when unmeasured.
  final double? thermalPressure;

  /// 0–100. Null when unmeasured.
  final int? batteryPercent;

  final double? roundTripMs;
  final double? packetLossPercent;

  /// Cellular bytes attributed to this process/session. Null when the
  /// platform cannot measure it — null must not be displayed as zero.
  final int? cellularBytes;
}

/// Immutable snapshot the dashboard renders.
class LiveMetricsSnapshot {
  const LiveMetricsSnapshot({
    required this.currentSpeedMBps,
    required this.smoothedSpeedMBps,
    required this.peakSpeedMBps,
    required this.averageSpeedMBps,
    required this.activeLanes,
    required this.laneSpeedsMBps,
    required this.etaSeconds,
    required this.reason,
    required this.speedHistoryMBps,
    required this.thermalPressure,
    required this.batteryPercent,
    required this.roundTripMs,
    required this.packetLossPercent,
    required this.cellularBytes,
    required this.sampleCount,
  });

  final double currentSpeedMBps;

  /// EWMA of measured speed; steadier than the raw instant value.
  final double smoothedSpeedMBps;
  final double peakSpeedMBps;

  /// Total measured bytes moved / elapsed measured time.
  final double averageSpeedMBps;
  final int activeLanes;

  /// Empty when per-lane measurement is unavailable.
  final List<double> laneSpeedsMBps;

  /// Null when it cannot be estimated from measured speed.
  final int? etaSeconds;
  final SlowdownReason reason;

  /// Recent smoothed speeds, oldest first, for a sparkline.
  final List<double> speedHistoryMBps;

  final double? thermalPressure;
  final int? batteryPercent;
  final double? roundTripMs;
  final double? packetLossPercent;

  /// Null = unmeasured (do not claim zero usage). 0 = measured zero.
  final int? cellularBytes;
  final int sampleCount;

  bool get cellularBytesMeasured => cellularBytes != null;
  bool get hasLaneBreakdown => laneSpeedsMBps.isNotEmpty;
}

/// Aggregates [LiveMetricsSample]s into [LiveMetricsSnapshot]s.
class LiveMetricsTracker {
  LiveMetricsTracker({this.historyCapacity = 60, this.ewmaAlpha = 0.35}) {
    if (historyCapacity < 2) {
      throw ArgumentError.value(historyCapacity, 'historyCapacity');
    }
    if (ewmaAlpha <= 0 || ewmaAlpha > 1) {
      throw ArgumentError.value(ewmaAlpha, 'ewmaAlpha');
    }
  }

  final int historyCapacity;
  final double ewmaAlpha;

  final List<double> _history = [];
  LiveMetricsSample? _first;
  LiveMetricsSample? _last;
  double? _smoothed;
  double _peak = 0;
  int _sampleCount = 0;
  DateTime? _lastProgressAt;

  int get sampleCount => _sampleCount;

  void reset() {
    _history.clear();
    _first = null;
    _last = null;
    _smoothed = null;
    _peak = 0;
    _sampleCount = 0;
    _lastProgressAt = null;
  }

  LiveMetricsSnapshot add(LiveMetricsSample sample) {
    if (!sample.speedMBps.isFinite || sample.speedMBps < 0) {
      throw ArgumentError.value(sample.speedMBps, 'speedMBps');
    }
    if (sample.transferredBytes < 0 || sample.totalBytes < 0) {
      throw ArgumentError('byte counts must not be negative');
    }
    final previous = _last;
    if (previous != null && sample.at.isBefore(previous.at)) {
      throw ArgumentError('samples must arrive in chronological order');
    }

    _first ??= sample;
    if (previous == null ||
        sample.transferredBytes > previous.transferredBytes) {
      _lastProgressAt = sample.at;
    }
    _last = sample;
    _sampleCount++;

    _smoothed = _smoothed == null
        ? sample.speedMBps
        : ewmaAlpha * sample.speedMBps + (1 - ewmaAlpha) * _smoothed!;
    if (sample.speedMBps > _peak) _peak = sample.speedMBps;

    _history.add(_smoothed!);
    while (_history.length > historyCapacity) {
      _history.removeAt(0);
    }

    return snapshot;
  }

  LiveMetricsSnapshot get snapshot {
    final last = _last;
    if (last == null) {
      return const LiveMetricsSnapshot(
        currentSpeedMBps: 0,
        smoothedSpeedMBps: 0,
        peakSpeedMBps: 0,
        averageSpeedMBps: 0,
        activeLanes: 0,
        laneSpeedsMBps: [],
        etaSeconds: null,
        reason: SlowdownReason.none,
        speedHistoryMBps: [],
        thermalPressure: null,
        batteryPercent: null,
        roundTripMs: null,
        packetLossPercent: null,
        cellularBytes: null,
        sampleCount: 0,
      );
    }

    final first = _first!;
    final elapsedSeconds =
        last.at.difference(first.at).inMilliseconds / 1000.0;
    final movedBytes = last.transferredBytes - first.transferredBytes;
    final average = elapsedSeconds > 0 && movedBytes > 0
        ? movedBytes / (1024 * 1024) / elapsedSeconds
        : 0.0;

    final remaining = last.totalBytes - last.transferredBytes;
    int? eta;
    final smoothed = _smoothed ?? 0;
    if (remaining > 0 && smoothed > 0) {
      final seconds = remaining / (smoothed * 1024 * 1024);
      if (seconds.isFinite && seconds > 0 && seconds <= 604800) {
        eta = seconds.ceil().clamp(1, 604800);
      }
    } else if (remaining <= 0 && last.totalBytes > 0) {
      eta = 0;
    }

    return LiveMetricsSnapshot(
      currentSpeedMBps: last.speedMBps,
      smoothedSpeedMBps: smoothed,
      peakSpeedMBps: _peak,
      averageSpeedMBps: average,
      activeLanes: last.activeLanes,
      laneSpeedsMBps: List.unmodifiable(last.laneSpeedsMBps),
      etaSeconds: eta,
      reason: _diagnose(last),
      speedHistoryMBps: List.unmodifiable(_history),
      thermalPressure: last.thermalPressure,
      batteryPercent: last.batteryPercent,
      roundTripMs: last.roundTripMs,
      packetLossPercent: last.packetLossPercent,
      cellularBytes: last.cellularBytes,
      sampleCount: _sampleCount,
    );
  }

  SlowdownReason _diagnose(LiveMetricsSample last) {
    final remaining = last.totalBytes - last.transferredBytes;
    if (remaining <= 0 || last.activeLanes <= 0) {
      return SlowdownReason.none;
    }
    // Measured platform causes first: they explain, not just describe.
    if ((last.thermalPressure ?? 0) >= 0.8) return SlowdownReason.thermal;
    if (last.batteryPercent != null && last.batteryPercent! <= 15) {
      return SlowdownReason.lowBattery;
    }
    if ((last.packetLossPercent ?? 0) >= 5) {
      return SlowdownReason.packetLoss;
    }
    if ((last.roundTripMs ?? 0) >= 250) return SlowdownReason.highLatency;

    final lastProgress = _lastProgressAt;
    if (lastProgress != null &&
        _sampleCount >= 3 &&
        last.at.difference(lastProgress).inSeconds >= 5) {
      return SlowdownReason.stalled;
    }

    final lanes = last.laneSpeedsMBps;
    if (lanes.length >= 4) {
      final total = lanes.fold<double>(0, (a, b) => a + b);
      final fastest = lanes.reduce((a, b) => a > b ? a : b);
      if (total > 0 && fastest / total >= 0.9) {
        return SlowdownReason.laneImbalance;
      }
    }

    final smoothed = _smoothed ?? 0;
    if (_peak >= 1 && smoothed > 0 && smoothed < _peak * 0.35) {
      return SlowdownReason.speedCollapse;
    }
    return SlowdownReason.none;
  }
}