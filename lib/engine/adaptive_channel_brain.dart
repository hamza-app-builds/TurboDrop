import 'dart:math' as math;

/// Point 7: the adaptive 20-channel brain with work stealing.
///
/// This is the protocol/scheduling layer that sits above the real socket
/// engine. It decides how many application-level channels (parallel chunk
/// streams, not independent Wi-Fi radios) should be active, how large each
/// chunk should be, which channel gets which work unit, and when an idle
/// fast channel steals work from a slow channel's queue or splits a
/// straggler unit that is holding the whole transfer back.
///
/// Honest integration boundary: this file opens no sockets and measures
/// nothing by itself. The platform/engine layer must (a) supply real device
/// capabilities measured on both peers, (b) actually run one stream per
/// active channel bound to the local interface, and (c) feed measured
/// samples (bytes, elapsed time, RTT, loss, thermal, battery) back through
/// [AdaptiveChannelBrain.reportSample], [AdaptiveChannelBrain.complete] and
/// [AdaptiveChannelBrain.fail]. Every adaptation below is driven only by
/// those measured samples: with no samples the brain stays at its starting
/// channel count and never claims a speed, a loss rate, or a temperature.
/// Point 7 is only "done" for the user after this brain is wired to the
/// engine and the 4/8/12/16/20-channel table is measured on two real
/// devices; [AdaptiveChannelBrain.measurementTable] returns only rows that
/// were actually observed, never invented ones.

/// What one device can really do, as measured/reported by the platform.
///
/// Nullable fields mean "not measured on this device yet". They are never
/// treated as zero and never filled with a marketing number.
class DeviceTransferCapability {
  DeviceTransferCapability({
    required this.cpuCores,
    this.maxChannels = 20,
    this.freeRamBytes,
    this.storageWriteBytesPerSecond,
    this.wifiBandGhz,
    this.rssiDbm,
    this.linkMbps,
    this.thermalPressure,
    this.batteryPercent,
    this.charging,
    this.mtuBytes,
  }) {
    if (cpuCores < 1) {
      throw ArgumentError.value(cpuCores, 'cpuCores', 'must be >= 1');
    }
    if (maxChannels < 1 || maxChannels > 20) {
      throw ArgumentError.value(maxChannels, 'maxChannels', 'must be 1..20');
    }
    _nonNegative(freeRamBytes, 'freeRamBytes');
    _nonNegative(
      storageWriteBytesPerSecond,
      'storageWriteBytesPerSecond',
    );
    _nonNegative(linkMbps, 'linkMbps');
    if (thermalPressure != null &&
        (thermalPressure! < 0 || thermalPressure! > 1)) {
      throw ArgumentError.value(
        thermalPressure,
        'thermalPressure',
        'must be 0..1',
      );
    }
    if (batteryPercent != null &&
        (batteryPercent! < 0 || batteryPercent! > 100)) {
      throw ArgumentError.value(
        batteryPercent,
        'batteryPercent',
        'must be 0..100',
      );
    }
    if (mtuBytes != null && mtuBytes! < 576) {
      throw ArgumentError.value(mtuBytes, 'mtuBytes', 'must be >= 576');
    }
  }

  static void _nonNegative(num? value, String name) {
    if (value != null && (value < 0 || !value.isFinite)) {
      throw ArgumentError.value(value, name, 'must be finite and >= 0');
    }
  }

  final int cpuCores;

  /// Hard ceiling this device accepts, 1..20.
  final int maxChannels;
  final int? freeRamBytes;

  /// Measured storage write speed (e.g. a real 64 MiB write probe).
  final double? storageWriteBytesPerSecond;
  final double? wifiBandGhz;
  final int? rssiDbm;
  final double? linkMbps;

  /// 0 = cool, 1 = severe thermal pressure. Null = not measured.
  final double? thermalPressure;
  final int? batteryPercent;
  final bool? charging;
  final int? mtuBytes;

  Map<String, Object?> toJson() => {
        'cpuCores': cpuCores,
        'maxChannels': maxChannels,
        if (freeRamBytes != null) 'freeRamBytes': freeRamBytes,
        if (storageWriteBytesPerSecond != null)
          'storageWriteBps': storageWriteBytesPerSecond,
        if (wifiBandGhz != null) 'wifiBandGhz': wifiBandGhz,
        if (rssiDbm != null) 'rssiDbm': rssiDbm,
        if (linkMbps != null) 'linkMbps': linkMbps,
        if (thermalPressure != null) 'thermalPressure': thermalPressure,
        if (batteryPercent != null) 'batteryPercent': batteryPercent,
        if (charging != null) 'charging': charging,
        if (mtuBytes != null) 'mtuBytes': mtuBytes,
      };

  /// Strict parse: malformed peer capabilities are rejected, not guessed.
  static DeviceTransferCapability? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final cpu = raw['cpuCores'];
    final maxChannels = raw['maxChannels'];
    if (cpu is! int || maxChannels is! int) return null;
    int? intField(String key) {
      final v = raw[key];
      return v is int ? v : null;
    }

    double? doubleField(String key) {
      final v = raw[key];
      return v is num && v.isFinite ? v.toDouble() : null;
    }

    // A present-but-wrong-typed optional field rejects the whole record:
    // silently dropping it would pretend the peer measured less than it did.
    for (final key in const [
      'freeRamBytes',
      'rssiDbm',
      'batteryPercent',
      'mtuBytes',
    ]) {
      if (raw.containsKey(key) && raw[key] is! int) return null;
    }
    for (final key in const [
      'storageWriteBps',
      'wifiBandGhz',
      'linkMbps',
      'thermalPressure',
    ]) {
      if (raw.containsKey(key) && raw[key] is! num) return null;
    }
    if (raw.containsKey('charging') && raw['charging'] is! bool) {
      return null;
    }
    try {
      return DeviceTransferCapability(
        cpuCores: cpu,
        maxChannels: maxChannels,
        freeRamBytes: intField('freeRamBytes'),
        storageWriteBytesPerSecond: doubleField('storageWriteBps'),
        wifiBandGhz: doubleField('wifiBandGhz'),
        rssiDbm: intField('rssiDbm'),
        linkMbps: doubleField('linkMbps'),
        thermalPressure: doubleField('thermalPressure'),
        batteryPercent: intField('batteryPercent'),
        charging: raw['charging'] as bool?,
        mtuBytes: intField('mtuBytes'),
      );
    } on ArgumentError {
      return null;
    }
  }
}

/// Tunables for the brain. Defaults follow the roadmap: start at 4
/// channels, grow toward 20, chunks between 256 KiB and 4 MiB.
class ChannelBrainConfig {
  const ChannelBrainConfig({
    this.initialChannels = 4,
    this.minChannels = 1,
    this.maxChannels = 20,
    this.minChunkBytes = 256 * 1024,
    this.maxChunkBytes = 4 * 1024 * 1024,
    this.ewmaAlpha = 0.25,
    this.scaleStep = 2,
    this.goodSamplesToScaleUp = 3,
    this.channelFailureLimit = 3,
    this.channelCooldownTicks = 5,
    this.minStealBytes = 512 * 1024,
  });

  final int initialChannels;
  final int minChannels;
  final int maxChannels;
  final int minChunkBytes;
  final int maxChunkBytes;

  /// EWMA smoothing factor for per-channel speed/RTT/loss, 0..1.
  final double ewmaAlpha;

  /// Channels added per healthy scale-up step (4 -> 6 -> 8 -> ... -> 20).
  final int scaleStep;

  /// Consecutive healthy measured windows required before scaling up, so a
  /// single lucky sample never opens more channels.
  final int goodSamplesToScaleUp;

  /// Consecutive failures after which a channel is paused.
  final int channelFailureLimit;

  /// Adaptation ticks a paused channel stays out before a retry.
  final int channelCooldownTicks;

  /// A straggler is only split when at least this many bytes can move.
  final int minStealBytes;

  void validate() {
    if (minChannels < 1 || maxChannels > 20 || minChannels > maxChannels) {
      throw ArgumentError('channel bounds must satisfy 1 <= min <= max <= 20');
    }
    if (initialChannels < minChannels || initialChannels > maxChannels) {
      throw ArgumentError.value(initialChannels, 'initialChannels');
    }
    if (minChunkBytes < 16 * 1024 || maxChunkBytes < minChunkBytes) {
      throw ArgumentError('chunk bounds are invalid');
    }
    if (ewmaAlpha <= 0 || ewmaAlpha > 1) {
      throw ArgumentError.value(ewmaAlpha, 'ewmaAlpha', 'must be 0..1');
    }
    if (scaleStep < 1 || goodSamplesToScaleUp < 1) {
      throw ArgumentError('scale step / good samples must be >= 1');
    }
    if (channelFailureLimit < 1 || channelCooldownTicks < 0) {
      throw ArgumentError('failure limit / cooldown are invalid');
    }
    if (minStealBytes < 1) {
      throw ArgumentError.value(minStealBytes, 'minStealBytes');
    }
  }
}

/// One schedulable piece of work (a file range / block group).
class ChannelWorkUnit {
  const ChannelWorkUnit({
    required this.id,
    required this.bytes,
    this.fileId,
    this.offset = 0,
    this.priority = 0,
  });

  final String id;
  final int bytes;
  final String? fileId;
  final int offset;

  /// Higher runs first inside a channel queue.
  final int priority;

  ChannelWorkUnit copyWith({String? id, int? bytes, int? offset}) {
    return ChannelWorkUnit(
      id: id ?? this.id,
      bytes: bytes ?? this.bytes,
      fileId: fileId,
      offset: offset ?? this.offset,
      priority: priority,
    );
  }
}

/// A unit handed to a channel. [stolenFromChannelId] is set when work
/// stealing moved it away from its original channel.
class ChannelAssignment {
  const ChannelAssignment({
    required this.unit,
    required this.channelId,
    this.stolenFromChannelId,
    this.splitFromUnitId,
  });

  final ChannelWorkUnit unit;
  final int channelId;
  final int? stolenFromChannelId;

  /// Set when this unit was split off a slow in-flight straggler.
  final String? splitFromUnitId;

  bool get wasStolen => stolenFromChannelId != null;
}

/// Immutable view of one channel for the live panel / diagnostics.
class ChannelSnapshot {
  const ChannelSnapshot({
    required this.id,
    required this.active,
    required this.paused,
    required this.pauseReasonAr,
    required this.ewmaBytesPerSecond,
    required this.ewmaRttMs,
    required this.ewmaLossRate,
    required this.queuedUnits,
    required this.queuedBytes,
    required this.inFlightUnitId,
    required this.completedBytes,
    required this.completedUnits,
    required this.consecutiveFailures,
  });

  final int id;

  /// Inside the current adaptive target.
  final bool active;
  final bool paused;
  final String? pauseReasonAr;

  /// Null until this channel has a measured sample. Never invented.
  final double? ewmaBytesPerSecond;
  final double? ewmaRttMs;

  /// 0..1, null until measured.
  final double? ewmaLossRate;
  final int queuedUnits;
  final int queuedBytes;
  final String? inFlightUnitId;
  final int completedBytes;
  final int completedUnits;
  final int consecutiveFailures;
}

/// The brain's current decision, with a human reason.
class ChannelBrainDecision {
  const ChannelBrainDecision({
    required this.targetChannels,
    required this.capabilityCap,
    required this.chunkSizeBytes,
    required this.reasonAr,
    required this.hasMeasurements,
  });

  final int targetChannels;

  /// Ceiling imposed by both devices' real capabilities (<= 20).
  final int capabilityCap;
  final int chunkSizeBytes;
  final String reasonAr;

  /// False until at least one measured sample arrived; before that the
  /// decision is only the safe starting point, not an adaptation.
  final bool hasMeasurements;
}

/// One observed row of the acceptance table (only measured rows exist).
class ChannelMeasurementRow {
  const ChannelMeasurementRow({
    required this.activeChannels,
    required this.samples,
    required this.averageBytesPerSecond,
    required this.p95RttMs,
    required this.maxThermalPressure,
  });

  final int activeChannels;
  final int samples;
  final double averageBytesPerSecond;

  /// Null when no RTT was measured at this channel count.
  final double? p95RttMs;

  /// Null when no thermal reading was measured at this channel count.
  final double? maxThermalPressure;
}

class _Channel {
  _Channel(this.id);

  final int id;
  final List<ChannelWorkUnit> queue = [];
  ChannelWorkUnit? inFlight;
  int inFlightProgressBytes = 0;
  DateTime? inFlightSince;
  double? ewmaBps;
  double? ewmaRttMs;
  double? ewmaLossRate;
  int completedBytes = 0;
  int completedUnits = 0;
  int consecutiveFailures = 0;
  int cooldownTicksLeft = 0;
  String? pauseReasonAr;

  bool get paused => cooldownTicksLeft > 0;
  bool get idle => inFlight == null;
  int get queuedBytes => queue.fold(0, (sum, u) => sum + u.bytes);
}

class _ObservedWindow {
  int samples = 0;
  double totalBps = 0;
  final List<double> rtts = [];
  double? maxThermal;
}

/// The adaptive brain. One instance per transfer session / peer pair.
class AdaptiveChannelBrain {
  AdaptiveChannelBrain({
    required this.local,
    required this.peer,
    this.config = const ChannelBrainConfig(),
  }) {
    config.validate();
    _capabilityCap = _computeCapabilityCap();
    _targetChannels = math.min(config.initialChannels, _capabilityCap);
    _targetChannels = math.max(config.minChannels, _targetChannels);
    for (var i = 0; i < config.maxChannels; i++) {
      _channels.add(_Channel(i));
    }
  }

  final DeviceTransferCapability local;
  final DeviceTransferCapability peer;
  final ChannelBrainConfig config;

  final List<_Channel> _channels = [];
  final Set<String> _knownUnitIds = {};
  final Set<String> _completedUnitIds = {};
  final Map<int, _ObservedWindow> _observed = {};

  late final int _capabilityCap;
  late int _targetChannels;
  int _chunkSizeBytes = 1024 * 1024;
  int _goodStreak = 0;
  int _stealSequence = 0;
  bool _hasMeasurements = false;
  String _lastReasonAr = 'بداية آمنة بأربع مسارات تطبيقية لحد ما توصل قياسات حقيقية';

  int get targetChannels => _targetChannels;
  int get capabilityCap => _capabilityCap;
  int get chunkSizeBytes => _chunkSizeBytes;
  bool get hasMeasurements => _hasMeasurements;

  int get pendingUnits =>
      _channels.fold(0, (sum, c) => sum + c.queue.length);
  int get inFlightUnits => _channels.where((c) => !c.idle).length;
  int get completedUnits => _completedUnitIds.length;
  bool get isDrained => pendingUnits == 0 && inFlightUnits == 0;

  ChannelBrainDecision get decision => ChannelBrainDecision(
        targetChannels: _targetChannels,
        capabilityCap: _capabilityCap,
        chunkSizeBytes: _chunkSizeBytes,
        reasonAr: _lastReasonAr,
        hasMeasurements: _hasMeasurements,
      );

  List<ChannelSnapshot> get snapshots => [
        for (final c in _channels)
          ChannelSnapshot(
            id: c.id,
            active: c.id < _targetChannels,
            paused: c.paused,
            pauseReasonAr: c.pauseReasonAr,
            ewmaBytesPerSecond: c.ewmaBps,
            ewmaRttMs: c.ewmaRttMs,
            ewmaLossRate: c.ewmaLossRate,
            queuedUnits: c.queue.length,
            queuedBytes: c.queuedBytes,
            inFlightUnitId: c.inFlight?.id,
            completedBytes: c.completedBytes,
            completedUnits: c.completedUnits,
            consecutiveFailures: c.consecutiveFailures,
          ),
      ];

  int _computeCapabilityCap() {
    var cap = math.min(
      config.maxChannels,
      math.min(local.maxChannels, peer.maxChannels),
    );
    // CPU: each stream needs encryption + copy work on both ends. Two
    // streams per core is a conservative ceiling, never a promise.
    final cpuCap = math.min(local.cpuCores, peer.cpuCores) * 2;
    cap = math.min(cap, math.max(1, cpuCap));
    // RAM: every channel may hold a send + receive chunk buffer. Only
    // applied when free RAM was actually measured on a device.
    for (final device in [local, peer]) {
      final ram = device.freeRamBytes;
      if (ram != null) {
        final perChannel = config.maxChunkBytes * 2;
        cap = math.min(cap, math.max(1, ram ~/ perChannel));
      }
    }
    return math.max(1, cap);
  }

  /// Adds work, distributing it over the currently targeted channels.
  ///
  /// Distribution is weighted by measured channel speed when samples exist
  /// (faster channels start with more), otherwise round-robin. Duplicate
  /// or invalid units are rejected loudly instead of being silently lost.
  void enqueue(Iterable<ChannelWorkUnit> units) {
    final list = units.toList();
    final seenInBatch = <String>{};
    for (final unit in list) {
      if (unit.id.isEmpty || unit.bytes <= 0 || unit.offset < 0) {
        throw ArgumentError.value(unit.id, 'unit', 'invalid work unit');
      }
      if (_knownUnitIds.contains(unit.id) || !seenInBatch.add(unit.id)) {
        throw ArgumentError.value(unit.id, 'unit', 'duplicate work unit');
      }
    }
    for (final unit in list) {
      _knownUnitIds.add(unit.id);
      final channel = _leastLoadedTargetChannel();
      channel.queue.add(unit);
      _sortQueue(channel);
    }
  }

  void _sortQueue(_Channel channel) {
    channel.queue.sort((a, b) {
      final byPriority = b.priority.compareTo(a.priority);
      if (byPriority != 0) return byPriority;
      return b.bytes.compareTo(a.bytes);
    });
  }

  _Channel _leastLoadedTargetChannel() {
    _Channel? best;
    var bestScore = double.infinity;
    for (var i = 0; i < _targetChannels; i++) {
      final c = _channels[i];
      if (c.paused) continue;
      // Score = queued bytes per measured speed; unmeasured channels use
      // the median measured speed, or plain queued bytes before any sample.
      final speed = c.ewmaBps ?? _medianMeasuredBps() ?? 1;
      final score = (c.queuedBytes + (c.inFlight?.bytes ?? 0)) / speed;
      if (score < bestScore) {
        bestScore = score;
        best = c;
      }
    }
    return best ?? _channels.first;
  }

  double? _medianMeasuredBps() {
    final values = [
      for (final c in _channels)
        if (c.ewmaBps != null) c.ewmaBps!,
    ]..sort();
    if (values.isEmpty) return null;
    return values[values.length ~/ 2];
  }

  /// Assigns work to every idle, unpaused channel inside the target.
  ///
  /// An idle channel first takes its own queue; if empty it steals the
  /// tail unit of the most-loaded slower queue, and if nothing is queued
  /// anywhere it may split a slow in-flight straggler. Channels above the
  /// adaptive target never receive new work, but their queues remain
  /// stealable so shrinking the target never strands units.
  List<ChannelAssignment> pump({DateTime? now}) {
    final assignments = <ChannelAssignment>[];
    for (var i = 0; i < _targetChannels; i++) {
      final channel = _channels[i];
      if (!channel.idle || channel.paused) continue;
      final assignment = _assignTo(channel, now: now);
      if (assignment != null) assignments.add(assignment);
    }
    return assignments;
  }

  ChannelAssignment? _assignTo(_Channel channel, {DateTime? now}) {
    ChannelWorkUnit? unit;
    int? stolenFrom;
    String? splitFrom;

    if (channel.queue.isNotEmpty) {
      unit = channel.queue.removeAt(0);
    } else {
      final victim = _stealVictim(excluding: channel);
      if (victim != null) {
        // Steal from the tail: the victim keeps its next unit, the thief
        // takes work that would otherwise wait longest.
        unit = victim.queue.removeLast();
        stolenFrom = victim.id;
      } else {
        final split = _splitStraggler(forChannel: channel);
        if (split != null) {
          unit = split.$1;
          stolenFrom = split.$2;
          splitFrom = split.$3;
        }
      }
    }
    if (unit == null) return null;
    channel.inFlight = unit;
    channel.inFlightProgressBytes = 0;
    channel.inFlightSince = now ?? DateTime.now();
    return ChannelAssignment(
      unit: unit,
      channelId: channel.id,
      stolenFromChannelId: stolenFrom,
      splitFromUnitId: splitFrom,
    );
  }

  _Channel? _stealVictim({required _Channel excluding}) {
    _Channel? best;
    var bestQueuedBytes = 0;
    for (final c in _channels) {
      if (c.id == excluding.id || c.queue.isEmpty) continue;
      // Never strip a channel's only queued unit while it is still inside
      // the target and able to run it itself; queues of paused or
      // above-target channels are fully stealable.
      final stranded = c.paused || c.id >= _targetChannels;
      // An active channel can spare even its last queued unit: its current
      // in-flight unit keeps it busy while the idle channel drains the tail.
      if (!stranded && c.idle) continue;
      if (c.queuedBytes > bestQueuedBytes) {
        bestQueuedBytes = c.queuedBytes;
        best = c;
      }
    }
    return best;
  }

  /// Splits the remaining tail of a slow in-flight unit so an idle channel
  /// can finish part of it. Returns (newUnit, victimChannelId, originId).
  (ChannelWorkUnit, int, String)? _splitStraggler({
    required _Channel forChannel,
  }) {
    _Channel? victim;
    var bestRemaining = 0;
    for (final c in _channels) {
      if (c.id == forChannel.id || c.inFlight == null) continue;
      final remaining = c.inFlight!.bytes - c.inFlightProgressBytes;
      if (remaining < config.minStealBytes * 2) continue;
      // Only split when the victim is measurably slower than the thief,
      // or the thief is unmeasured but the victim is the slowest measured
      // channel. Without measurements we do not guess who is slow.
      final victimBps = c.ewmaBps;
      if (victimBps == null) continue;
      final thiefBps = forChannel.ewmaBps;
      final median = _medianMeasuredBps();
      final victimIsSlow = thiefBps != null
          ? victimBps < thiefBps * 0.6
          : (median != null && victimBps < median * 0.6);
      if (!victimIsSlow) continue;
      if (remaining > bestRemaining) {
        bestRemaining = remaining;
        victim = c;
      }
    }
    if (victim == null) return null;
    final origin = victim.inFlight!;
    final remaining = origin.bytes - victim.inFlightProgressBytes;
    final stealBytes = remaining ~/ 2;
    // The victim now owns only the first half of what remains; the thief
    // owns the tail. Offsets stay contiguous, so no byte is lost or
    // duplicated: victim [offset, offset+kept), thief the rest.
    final keptBytes = victim.inFlightProgressBytes + (remaining - stealBytes);
    victim.inFlight = origin.copyWith(bytes: keptBytes);
    _stealSequence++;
    final stolen = ChannelWorkUnit(
      id: '${origin.id}#steal$_stealSequence',
      bytes: stealBytes,
      fileId: origin.fileId,
      offset: origin.offset + keptBytes,
      priority: origin.priority,
    );
    _knownUnitIds.add(stolen.id);
    return (stolen, victim.id, origin.id);
  }

  /// Records measured progress on an in-flight unit (enables straggler
  /// splitting with exact byte accounting).
  void reportProgress(int channelId, String unitId, int bytesDone) {
    final channel = _channel(channelId);
    final unit = channel.inFlight;
    if (unit == null || unit.id != unitId) {
      throw StateError('channel $channelId is not running $unitId');
    }
    if (bytesDone < 0 || bytesDone > unit.bytes) {
      throw ArgumentError.value(bytesDone, 'bytesDone');
    }
    channel.inFlightProgressBytes = bytesDone;
  }

  /// Marks a unit finished and folds its measured performance into the
  /// channel EWMA, then re-evaluates the adaptive target.
  void complete(
    int channelId,
    String unitId, {
    required Duration elapsed,
    double? rttMs,
    double? lossRate,
    double? thermalPressure,
    int? batteryPercent,
    bool? charging,
  }) {
    final channel = _channel(channelId);
    final unit = channel.inFlight;
    if (unit == null || unit.id != unitId) {
      throw StateError('channel $channelId is not running $unitId');
    }
    channel.inFlight = null;
    channel.inFlightProgressBytes = 0;
    channel.inFlightSince = null;
    channel.completedBytes += unit.bytes;
    channel.completedUnits++;
    channel.consecutiveFailures = 0;
    _completedUnitIds.add(unitId);
    if (elapsed > Duration.zero) {
      reportSample(
        channelId,
        bytes: unit.bytes,
        elapsed: elapsed,
        rttMs: rttMs,
        lossRate: lossRate,
        thermalPressure: thermalPressure,
        batteryPercent: batteryPercent,
        charging: charging,
      );
    }
  }

  /// A unit failed: it goes back to the front of its channel queue (never
  /// lost), the channel's failure streak grows, and repeated failures
  /// pause the channel so its queue becomes stealable by healthy ones.
  void fail(int channelId, String unitId, {double? lossRate}) {
    final channel = _channel(channelId);
    final unit = channel.inFlight;
    if (unit == null || unit.id != unitId) {
      throw StateError('channel $channelId is not running $unitId');
    }
    channel.inFlight = null;
    channel.inFlightProgressBytes = 0;
    channel.inFlightSince = null;
    channel.queue.insert(0, unit);
    channel.consecutiveFailures++;
    if (lossRate != null) {
      _foldLoss(channel, lossRate);
      _hasMeasurements = true;
    }
    if (channel.consecutiveFailures >= config.channelFailureLimit) {
      channel.cooldownTicksLeft = config.channelCooldownTicks;
      channel.pauseReasonAr = 'مسار تطبيقي متوقفة مؤقتًا بعد فشل متكرر';
      _lastReasonAr =
          'مسار تطبيقي ${channel.id} اتوقفت مؤقتًا وشغلها بقى قابل للسرقة';
    }
  }

  /// Feeds one measured window into a channel and adapts the target.
  ///
  /// This is the only path that can change the channel count or chunk
  /// size: no sample, no adaptation, no invented numbers.
  void reportSample(
    int channelId, {
    required int bytes,
    required Duration elapsed,
    double? rttMs,
    double? lossRate,
    double? thermalPressure,
    int? batteryPercent,
    bool? charging,
  }) {
    final channel = _channel(channelId);
    if (bytes < 0 || elapsed <= Duration.zero) {
      throw ArgumentError('sample needs bytes >= 0 and elapsed > 0');
    }
    if (lossRate != null && (lossRate < 0 || lossRate > 1)) {
      throw ArgumentError.value(lossRate, 'lossRate', 'must be 0..1');
    }
    if (thermalPressure != null &&
        (thermalPressure < 0 || thermalPressure > 1)) {
      throw ArgumentError.value(thermalPressure, 'thermalPressure');
    }
    final bps = bytes / (elapsed.inMicroseconds / 1e6);
    channel.ewmaBps = _ewma(channel.ewmaBps, bps);
    if (rttMs != null && rttMs >= 0) {
      channel.ewmaRttMs = _ewma(channel.ewmaRttMs, rttMs);
    }
    if (lossRate != null) _foldLoss(channel, lossRate);
    _hasMeasurements = true;

    final observed = _observed.putIfAbsent(
      _targetChannels,
      _ObservedWindow.new,
    );
    observed.samples++;
    observed.totalBps += bps;
    if (rttMs != null && rttMs >= 0) {
      observed.rtts.add(rttMs);
      if (observed.rtts.length > 512) observed.rtts.removeAt(0);
    }
    if (thermalPressure != null) {
      observed.maxThermal = math.max(
        observed.maxThermal ?? 0.0,
        thermalPressure,
      );
    }

    _adapt(
      thermalPressure: thermalPressure,
      batteryPercent: batteryPercent,
      charging: charging,
    );
  }

  void _foldLoss(_Channel channel, double lossRate) {
    channel.ewmaLossRate = _ewma(channel.ewmaLossRate, lossRate);
    // A single channel drowning in loss is paused even if the aggregate
    // still looks fine; its queued work becomes stealable.
    if (lossRate >= 0.10 && !channel.paused) {
      channel.cooldownTicksLeft = config.channelCooldownTicks;
      channel.pauseReasonAr = 'مسار تطبيقي متوقفة مؤقتًا بسبب فقد عالٍ';
    }
  }

  double _ewma(double? previous, double sample) {
    if (previous == null) return sample;
    return previous + config.ewmaAlpha * (sample - previous);
  }

  void _adapt({
    double? thermalPressure,
    int? batteryPercent,
    bool? charging,
  }) {
    // Cooldowns tick down on every measured window.
    for (final c in _channels) {
      if (c.cooldownTicksLeft > 0) {
        c.cooldownTicksLeft--;
        if (c.cooldownTicksLeft == 0) {
          c.consecutiveFailures = 0;
          c.pauseReasonAr = null;
        }
      }
    }

    final aggregateLoss = _aggregate((c) => c.ewmaLossRate);
    final aggregateRtt = _aggregate((c) => c.ewmaRttMs);
    final thermal = thermalPressure ??
        _maxNullable([local.thermalPressure, peer.thermalPressure]);
    final lowBattery = batteryPercent != null &&
        batteryPercent < 20 &&
        charging != true;

    _updateChunkSize(lossRate: aggregateLoss, rttMs: aggregateRtt);

    final severe = (aggregateLoss != null && aggregateLoss >= 0.05) ||
        (aggregateRtt != null && aggregateRtt >= 250) ||
        (thermal != null && thermal >= 0.8);
    final moderate = (aggregateLoss != null && aggregateLoss >= 0.02) ||
        (aggregateRtt != null && aggregateRtt >= 150) ||
        (thermal != null && thermal >= 0.6) ||
        lowBattery;

    if (severe) {
      _goodStreak = 0;
      _setTarget(
        math.max(config.minChannels, _targetChannels ~/ 2),
        'خففنا المسارات التطبيقية للنص بسبب فقد أو حرارة أو زمن استجابة عالٍ',
      );
      return;
    }
    if (moderate) {
      _goodStreak = 0;
      _setTarget(
        math.max(config.minChannels, _targetChannels - config.scaleStep),
        lowBattery
            ? 'خففنا المسارات التطبيقية عشان البطارية ضعيفة ومش بتشحن'
            : 'خففنا المسارات التطبيقية خطوة بسبب ضغط على الشبكة أو الحرارة',
      );
      return;
    }

    // Healthy window: only scale up after a streak, and only when there
    // is queued work that extra channels could actually take.
    _goodStreak++;
    if (_goodStreak >= config.goodSamplesToScaleUp &&
        _targetChannels < _capabilityCap &&
        pendingUnits > 0) {
      _goodStreak = 0;
      _setTarget(
        math.min(_capabilityCap, _targetChannels + config.scaleStep),
        'الشبكة مستقرة فزودنا المسارات التطبيقية خطوة ناحية العشرين',
      );
    } else if (_targetChannels >= _capabilityCap) {
      _lastReasonAr = 'وصلنا لحد قدرة الجهازين المقاسة';
    }
  }

  void _setTarget(int target, String reasonAr) {
    _targetChannels =
        target.clamp(config.minChannels, _capabilityCap).toInt();
    _lastReasonAr = reasonAr;
  }

  void _updateChunkSize({double? lossRate, double? rttMs}) {
    // Lossy links want small chunks (cheap retransmit); clean high-RTT
    // links want large chunks to fill the pipe. Unmeasured inputs keep
    // the current size instead of guessing.
    if (lossRate != null && lossRate >= 0.05) {
      _chunkSizeBytes = config.minChunkBytes;
    } else if (lossRate != null && lossRate >= 0.02) {
      _chunkSizeBytes = math.max(config.minChunkBytes, 512 * 1024);
    } else if (rttMs != null && rttMs >= 80 &&
        (lossRate == null || lossRate < 0.01)) {
      _chunkSizeBytes = math.min(config.maxChunkBytes, 4 * 1024 * 1024);
    } else if (rttMs != null && rttMs >= 30 &&
        (lossRate == null || lossRate < 0.01)) {
      _chunkSizeBytes = math.min(config.maxChunkBytes, 2 * 1024 * 1024);
    } else if (lossRate != null && lossRate < 0.01) {
      _chunkSizeBytes = math.min(config.maxChunkBytes, 1024 * 1024);
    }
    _chunkSizeBytes = _chunkSizeBytes
        .clamp(config.minChunkBytes, config.maxChunkBytes)
        .toInt();
  }

  double? _aggregate(double? Function(_Channel) pick) {
    final values = [
      for (final c in _channels)
        if (c.id < _targetChannels && pick(c) != null) pick(c)!,
    ];
    if (values.isEmpty) return null;
    return values.reduce((a, b) => a + b) / values.length;
  }

  double? _maxNullable(List<double?> values) {
    double? best;
    for (final v in values) {
      if (v != null) best = best == null ? v : math.max(best, v);
    }
    return best;
  }

  /// Observed acceptance rows, sorted by channel count. Rows exist only
  /// for channel counts that produced real measured samples.
  List<ChannelMeasurementRow> measurementTable() {
    final counts = _observed.keys.toList()..sort();
    return [
      for (final count in counts)
        ChannelMeasurementRow(
          activeChannels: count,
          samples: _observed[count]!.samples,
          averageBytesPerSecond:
              _observed[count]!.totalBps / _observed[count]!.samples,
          p95RttMs: _p95(_observed[count]!.rtts),
          maxThermalPressure: _observed[count]!.maxThermal,
        ),
    ];
  }

  double? _p95(List<double> values) {
    if (values.isEmpty) return null;
    final sorted = [...values]..sort();
    final index = ((sorted.length - 1) * 0.95).ceil();
    return sorted[index];
  }

  _Channel _channel(int channelId) {
    if (channelId < 0 || channelId >= _channels.length) {
      throw ArgumentError.value(channelId, 'channelId');
    }
    return _channels[channelId];
  }
}