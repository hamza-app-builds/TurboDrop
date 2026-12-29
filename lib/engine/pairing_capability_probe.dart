import 'dart:math' as math;

import 'adaptive_channel_brain.dart';

/// Point 6: measuring both devices' capabilities at pairing time.
///
/// When two devices pair, each side measures itself (CPU, free RAM, a real
/// storage-write probe, Wi-Fi band/RSSI/link speed, temperature, battery,
/// MTU) plus the path between them (RTT/loss pings), exchanges one signed-
/// session snapshot, and both sides derive the same bottleneck verdict that
/// feeds the point-7 channel brain.
///
/// Honest integration boundary: this file measures nothing by itself and
/// opens no sockets or files. The platform layer must run the actual probes
/// (a real write+fsync of [CapabilityProbePlan.storageProbeBytes], real
/// ping packets on the local interface, real OS readings) and hand the raw
/// results in. Everything derived here comes only from those measurements:
/// an unmeasured field stays null, a stale snapshot is rejected instead of
/// trusted, and no speed is ever invented. Point 6 is only "done" for the
/// user after the probes run on two real devices at pairing and the
/// exchanged snapshot visibly drives the starting channel count.

/// How big the pairing probes are allowed to be. Bounded so pairing stays
/// fast and never surprises the user with a huge write or a long wait.
class CapabilityProbePlan {
  CapabilityProbePlan({
    this.storageProbeBytes = 64 * 1024 * 1024,
    this.pingSamples = 10,
    this.probeDeadline = const Duration(seconds: 5),
    this.snapshotFreshness = const Duration(minutes: 2),
  }) {
    if (storageProbeBytes < 1024 * 1024 ||
        storageProbeBytes > 256 * 1024 * 1024) {
      throw ArgumentError.value(
        storageProbeBytes,
        'storageProbeBytes',
        'must be 1..256 MiB',
      );
    }
    if (pingSamples < 3 || pingSamples > 50) {
      throw ArgumentError.value(pingSamples, 'pingSamples', 'must be 3..50');
    }
    if (probeDeadline <= Duration.zero ||
        probeDeadline > const Duration(seconds: 30)) {
      throw ArgumentError.value(
        probeDeadline,
        'probeDeadline',
        'must be 0..30s',
      );
    }
    if (snapshotFreshness <= Duration.zero ||
        snapshotFreshness > const Duration(minutes: 15)) {
      throw ArgumentError.value(
        snapshotFreshness,
        'snapshotFreshness',
        'must be 0..15min',
      );
    }
  }

  /// Real bytes the platform writes (and fsyncs) to time storage.
  final int storageProbeBytes;

  /// Ping packets sent to the peer on the local interface.
  final int pingSamples;

  /// Whole-probe budget; past it the snapshot ships what was measured.
  final Duration probeDeadline;

  /// A snapshot older than this is stale and must be re-measured.
  final Duration snapshotFreshness;
}

/// Raw result of the storage write probe, as timed by the platform.
class StorageProbeResult {
  StorageProbeResult({
    required this.bytesWritten,
    required this.elapsed,
    required this.fsyncIncluded,
  }) {
    if (bytesWritten < 0) {
      throw ArgumentError.value(bytesWritten, 'bytesWritten', 'must be >= 0');
    }
    if (elapsed.isNegative) {
      throw ArgumentError.value(elapsed, 'elapsed', 'must not be negative');
    }
  }

  final int bytesWritten;
  final Duration elapsed;

  /// False means the timing may only have measured the page cache, so the
  /// result is reported but never trusted as a storage ceiling.
  final bool fsyncIncluded;

  /// Measured write speed, or null when the probe proves nothing: too few
  /// bytes, no elapsed time, no fsync, or an implausible rate that means
  /// the cache answered instead of the storage.
  double? get trustedBytesPerSecond {
    if (!fsyncIncluded) return null;
    if (bytesWritten < 1024 * 1024) return null;
    final seconds = elapsed.inMicroseconds / Duration.microsecondsPerSecond;
    if (seconds <= 0) return null;
    final rate = bytesWritten / seconds;
    // 20 GiB/s is beyond any phone storage; treat it as a cache artifact.
    if (rate > 20 * 1024 * 1024 * 1024) return null;
    return rate;
  }
}

/// Raw ping outcomes toward the peer: one RTT per answered packet.
class PathProbeResult {
  PathProbeResult({required this.sent, required this.rtts}) {
    if (sent < 1) {
      throw ArgumentError.value(sent, 'sent', 'must be >= 1');
    }
    if (rtts.length > sent) {
      throw ArgumentError('more replies than packets sent');
    }
    for (final rtt in rtts) {
      if (rtt.isNegative) {
        throw ArgumentError.value(rtt, 'rtts', 'must not be negative');
      }
    }
  }

  final int sent;
  final List<Duration> rtts;

  double get lossFraction => 1 - rtts.length / sent;

  List<double> get _sortedMs =>
      [for (final r in rtts) r.inMicroseconds / 1000]..sort();

  /// Median RTT in ms, or null when nothing answered.
  double? get medianRttMs {
    final values = _sortedMs;
    if (values.isEmpty) return null;
    final mid = values.length ~/ 2;
    return values.length.isOdd
        ? values[mid]
        : (values[mid - 1] + values[mid]) / 2;
  }

  /// p95 RTT in ms (nearest-rank), or null when nothing answered.
  double? get p95RttMs {
    final values = _sortedMs;
    if (values.isEmpty) return null;
    final rank = (0.95 * values.length).ceil();
    return values[math.max(0, math.min(values.length - 1, rank - 1))];
  }

  /// Mean absolute step between consecutive RTTs, or null under 2 replies.
  double? get jitterMs {
    if (rtts.length < 2) return null;
    var total = 0.0;
    for (var i = 1; i < rtts.length; i++) {
      total += (rtts[i] - rtts[i - 1]).inMicroseconds.abs() / 1000;
    }
    return total / (rtts.length - 1);
  }
}

/// One device's measured snapshot, bound to the pairing session so a
/// snapshot from another pairing (or an old replay) can never be reused.
class CapabilitySnapshot {
  CapabilitySnapshot({
    required this.sessionId,
    required this.sequence,
    required this.measuredAt,
    required this.capability,
    this.path,
  }) {
    if (sessionId.isEmpty) {
      throw ArgumentError.value(sessionId, 'sessionId', 'must not be empty');
    }
    if (sequence < 0) {
      throw ArgumentError.value(sequence, 'sequence', 'must be >= 0');
    }
  }

  final String sessionId;

  /// Monotonic per session; an older sequence is a replay.
  final int sequence;
  final DateTime measuredAt;
  final DeviceTransferCapability capability;
  final PathProbeResult? path;

  bool isFreshAt(DateTime now, Duration freshness) {
    final age = now.difference(measuredAt);
    return !age.isNegative && age <= freshness;
  }

  Map<String, Object?> toJson() => {
        'sessionId': sessionId,
        'sequence': sequence,
        'measuredAtMs': measuredAt.millisecondsSinceEpoch,
        'capability': capability.toJson(),
        if (path != null)
          'path': {
            'sent': path!.sent,
            'rttMicros': [for (final r in path!.rtts) r.inMicroseconds],
          },
      };

  /// Strict parse: a malformed peer snapshot is rejected whole.
  static CapabilitySnapshot? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final sessionId = raw['sessionId'];
    final sequence = raw['sequence'];
    final measuredAtMs = raw['measuredAtMs'];
    if (sessionId is! String || sessionId.isEmpty) return null;
    if (sequence is! int || sequence < 0) return null;
    if (measuredAtMs is! int) return null;
    final capability = DeviceTransferCapability.fromJson(raw['capability']);
    if (capability == null) return null;
    PathProbeResult? path;
    if (raw.containsKey('path')) {
      final rawPath = raw['path'];
      if (rawPath is! Map) return null;
      final sent = rawPath['sent'];
      final rttMicros = rawPath['rttMicros'];
      if (sent is! int || sent < 1) return null;
      if (rttMicros is! List) return null;
      final rtts = <Duration>[];
      for (final value in rttMicros) {
        if (value is! int || value < 0) return null;
        rtts.add(Duration(microseconds: value));
      }
      if (rtts.length > sent) return null;
      path = PathProbeResult(sent: sent, rtts: rtts);
    }
    return CapabilitySnapshot(
      sessionId: sessionId,
      sequence: sequence,
      measuredAt: DateTime.fromMillisecondsSinceEpoch(measuredAtMs),
      capability: capability,
      path: path,
    );
  }
}

/// Builds a snapshot from platform readings plus probe results. Every
/// reading the platform could not take stays null — never guessed.
CapabilitySnapshot assembleSnapshot({
  required String sessionId,
  required int sequence,
  required DateTime measuredAt,
  required int cpuCores,
  int maxChannels = 20,
  int? freeRamBytes,
  StorageProbeResult? storageProbe,
  double? wifiBandGhz,
  int? rssiDbm,
  double? linkMbps,
  double? thermalPressure,
  int? batteryPercent,
  bool? charging,
  int? mtuBytes,
  PathProbeResult? path,
}) {
  return CapabilitySnapshot(
    sessionId: sessionId,
    sequence: sequence,
    measuredAt: measuredAt,
    path: path,
    capability: DeviceTransferCapability(
      cpuCores: cpuCores,
      maxChannels: maxChannels,
      freeRamBytes: freeRamBytes,
      storageWriteBytesPerSecond: storageProbe?.trustedBytesPerSecond,
      wifiBandGhz: wifiBandGhz,
      rssiDbm: rssiDbm,
      linkMbps: linkMbps,
      thermalPressure: thermalPressure,
      batteryPercent: batteryPercent,
      charging: charging,
      mtuBytes: mtuBytes,
    ),
  );
}

/// The shared verdict both sides derive from the two snapshots.
class PairingCapabilityVerdict {
  const PairingCapabilityVerdict({
    required this.startingChannels,
    required this.channelCeiling,
    required this.bottleneckBytesPerSecond,
    required this.warningsAr,
  });

  /// Conservative channel count to start with; the brain adapts upward
  /// only on measured samples.
  final int startingChannels;

  /// Hard ceiling from both devices' declared limits, 1..20.
  final int channelCeiling;

  /// Slowest measured ceiling among storage writes and link speeds, or
  /// null when nothing was measured — never an invented number.
  final double? bottleneckBytesPerSecond;

  final List<String> warningsAr;
}

enum PairingProbeState { idle, measuring, exchanged, agreed, failed }

/// Pairing-time exchange state machine for one session.
///
/// Local snapshot goes out, the peer's comes in; agreement requires both,
/// fresh, same session, and a peer sequence that is not a replay. Any
/// violation fails closed with an Arabic reason instead of silently
/// trusting numbers from another pairing or another minute.
class PairingCapabilityExchange {
  PairingCapabilityExchange({
    required this.sessionId,
    CapabilityProbePlan? plan,
  }) : plan = plan ?? CapabilityProbePlan() {
    if (sessionId.isEmpty) {
      throw ArgumentError.value(sessionId, 'sessionId', 'must not be empty');
    }
  }

  final String sessionId;
  final CapabilityProbePlan plan;

  PairingProbeState _state = PairingProbeState.idle;
  CapabilitySnapshot? _local;
  CapabilitySnapshot? _peer;
  int _lastPeerSequence = -1;
  String? _failureAr;

  PairingProbeState get state => _state;
  String? get failureAr => _failureAr;

  void beginMeasuring() {
    if (_state != PairingProbeState.idle) {
      throw StateError('measuring already started');
    }
    _state = PairingProbeState.measuring;
  }

  void submitLocal(CapabilitySnapshot snapshot) {
    if (_state != PairingProbeState.measuring) {
      throw StateError('not measuring');
    }
    if (snapshot.sessionId != sessionId) {
      _fail('قياس محلي من جلسة اقتران مختلفة');
      return;
    }
    _local = snapshot;
    if (_peer != null) _state = PairingProbeState.exchanged;
  }

  void submitPeer(CapabilitySnapshot snapshot, {required DateTime now}) {
    if (_state != PairingProbeState.measuring &&
        _state != PairingProbeState.exchanged) {
      throw StateError('not accepting peer snapshot');
    }
    if (snapshot.sessionId != sessionId) {
      _fail('قياس الجهاز الآخر من جلسة اقتران مختلفة');
      return;
    }
    if (snapshot.sequence <= _lastPeerSequence) {
      _fail('قياس مكرر أو قديم من الجهاز الآخر');
      return;
    }
    if (!snapshot.isFreshAt(now, plan.snapshotFreshness)) {
      _fail('قياس الجهاز الآخر قديم ويحتاج إعادة قياس');
      return;
    }
    _lastPeerSequence = snapshot.sequence;
    _peer = snapshot;
    if (_local != null) _state = PairingProbeState.exchanged;
  }

  void _fail(String reasonAr) {
    _state = PairingProbeState.failed;
    _failureAr = reasonAr;
  }

  /// Derives the verdict once both snapshots are in. Both devices run the
  /// same derivation on the same two snapshots, so they agree without
  /// another round trip.
  PairingCapabilityVerdict agree({required DateTime now}) {
    if (_state != PairingProbeState.exchanged ||
        _local == null ||
        _peer == null) {
      throw StateError('both snapshots are required before agreeing');
    }
    if (!_local!.isFreshAt(now, plan.snapshotFreshness)) {
      _fail('القياس المحلي قديم ويحتاج إعادة قياس');
      throw StateError(_failureAr!);
    }
    final local = _local!.capability;
    final peer = _peer!.capability;
    final ceiling = math.min(local.maxChannels, peer.maxChannels);

    final ceilings = <double>[
      if (local.storageWriteBytesPerSecond != null)
        local.storageWriteBytesPerSecond!,
      if (peer.storageWriteBytesPerSecond != null)
        peer.storageWriteBytesPerSecond!,
      if (local.linkMbps != null) local.linkMbps! * 1000 * 1000 / 8,
      if (peer.linkMbps != null) peer.linkMbps! * 1000 * 1000 / 8,
    ];
    final bottleneck =
        ceilings.isEmpty ? null : ceilings.reduce(math.min);

    final warnings = <String>[];
    void warnDevice(DeviceTransferCapability device, String who) {
      final rssi = device.rssiDbm;
      if (rssi != null && rssi < -75) {
        warnings.add('إشارة واي فاي ضعيفة عند $who ($rssi dBm)');
      }
      final thermal = device.thermalPressure;
      if (thermal != null && thermal >= 0.8) {
        warnings.add('$who سخن؛ السرعة قد تنخفض لحمايته');
      }
      final battery = device.batteryPercent;
      if (battery != null && battery < 20 && device.charging != true) {
        warnings.add('بطارية $who منخفضة ($battery٪) دون شحن');
      }
      final storage = device.storageWriteBytesPerSecond;
      if (storage != null && storage < 20 * 1024 * 1024) {
        warnings.add('كتابة تخزين $who بطيئة وقد تحد السرعة');
      }
    }

    warnDevice(local, 'جهازك');
    warnDevice(peer, 'الجهاز الآخر');
    final path = _local!.path ?? _peer!.path;
    if (path != null && path.lossFraction >= 0.2) {
      warnings.add('فقد حزم ملحوظ بين الجهازين؛ قربّهما من بعضهما');
    }
    if (bottleneck == null) {
      warnings.add('لم يُقاس سقف سرعة فعلي بعد؛ البدء بحذر');
    }

    // Start low when anything measured says the pair is fragile; the
    // channel brain only grows on real samples either way.
    var starting = math.min(4, ceiling);
    final fragile = warnings.isNotEmpty ||
        (path != null && (path.p95RttMs ?? 0) >= 100);
    if (fragile) starting = math.min(2, ceiling);

    _state = PairingProbeState.agreed;
    return PairingCapabilityVerdict(
      startingChannels: starting,
      channelCeiling: ceiling,
      bottleneckBytesPerSecond: bottleneck,
      warningsAr: List.unmodifiable(warnings),
    );
  }
}