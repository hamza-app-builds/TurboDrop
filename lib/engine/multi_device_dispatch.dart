/// Point 35 — simultaneous sends to several devices, different content each.
///
/// Complements `MultiRecipientFairScheduler` (round-robin chunk order) with
/// the layer it deliberately does not own: one independent job per device,
/// each bound to its own authenticated session and its own payload manifest,
/// weighted-fair sharing of the channel budget, and per-device
/// pause/resume/cancel/fail/retry that never disturbs the other devices.
///
/// This is a protocol unit. It does not open sockets or encrypt; the caller
/// feeds each job's chunks through that device's own session (AEAD per
/// chunk) and reports measured bytes back via [recordProgress]. A job whose
/// session or payload does not match its binding is rejected, so content
/// prepared for one device can never be dispatched to another.
enum DispatchJobState { queued, active, paused, failed, done, cancelled }

/// Immutable description of what one device receives.
class DevicePayload {
  DevicePayload({
    required this.payloadId,
    required this.fileCount,
    required this.totalBytes,
  }) {
    if (payloadId.trim().isEmpty || fileCount < 1 || totalBytes < 1) {
      throw ArgumentError('Invalid device payload.');
    }
  }

  final String payloadId;
  final int fileCount;
  final int totalBytes;
}

/// Read-only per-device snapshot for UI progress. Contains no secrets.
class DispatchJobStatus {
  const DispatchJobStatus({
    required this.peerId,
    required this.payloadId,
    required this.state,
    required this.sentBytes,
    required this.totalBytes,
    required this.allocatedChannels,
    required this.failureReason,
  });

  final String peerId;
  final String payloadId;
  final DispatchJobState state;
  final int sentBytes;
  final int totalBytes;
  final int allocatedChannels;
  final String? failureReason;

  double get fraction =>
      totalBytes == 0 ? 0 : (sentBytes / totalBytes).clamp(0.0, 1.0);
}

class _Job {
  _Job({
    required this.peerId,
    required this.sessionId,
    required this.payload,
    required this.weight,
  });

  final String peerId;
  final String sessionId;
  final DevicePayload payload;
  final int weight;
  DispatchJobState state = DispatchJobState.queued;
  int sentBytes = 0;
  String? failureReason;
}

class MultiDeviceDispatch {
  MultiDeviceDispatch({this.channelBudget = 20}) {
    if (channelBudget < 1 || channelBudget > 20) {
      throw ArgumentError.value(channelBudget, 'channelBudget');
    }
  }

  /// Total smart channels shared by all simultaneous devices (point 7).
  final int channelBudget;

  final Map<String, _Job> _jobs = {};
  final Map<String, String> _peerBySession = {};

  /// Registers one device with its own session and its own content.
  /// [weight] is the user's priority share (1 = normal, higher = more of
  /// the channel budget). A session already bound to another device, or a
  /// second active job for the same device, is rejected.
  void addDevice({
    required String peerId,
    required String sessionId,
    required DevicePayload payload,
    int weight = 1,
  }) {
    if (peerId.trim().isEmpty || sessionId.trim().isEmpty || weight < 1) {
      throw ArgumentError('Invalid dispatch device.');
    }
    final owner = _peerBySession[sessionId];
    if (owner != null && owner != peerId) {
      throw StateError('A session must not be shared across devices.');
    }
    final existing = _jobs[peerId];
    if (existing != null &&
        existing.state != DispatchJobState.done &&
        existing.state != DispatchJobState.cancelled) {
      throw StateError('Device already has an unfinished job.');
    }
    _peerBySession[sessionId] = peerId;
    _jobs[peerId] = _Job(
      peerId: peerId,
      sessionId: sessionId,
      payload: payload,
      weight: weight,
    );
  }

  /// Starts (or resumes) every queued/paused job. Returns the channel
  /// allocation each active device may use right now.
  Map<String, int> startAll() {
    for (final job in _jobs.values) {
      if (job.state == DispatchJobState.queued ||
          job.state == DispatchJobState.paused) {
        job.state = DispatchJobState.active;
      }
    }
    return channelAllocation();
  }

  /// Weighted-fair split of [channelBudget] across active jobs.
  ///
  /// Every active device gets at least one channel while the budget
  /// allows; the remainder follows weights by largest remainder, so a
  /// priority device speeds up without starving the others. Paused,
  /// failed, done and cancelled jobs hold no channels, freeing them for
  /// the devices still sending.
  Map<String, int> channelAllocation() {
    final active = _jobs.values
        .where((j) => j.state == DispatchJobState.active)
        .toList();
    if (active.isEmpty) return const {};
    final result = <String, int>{};
    if (active.length >= channelBudget) {
      // More devices than channels: highest weights first, rest wait with
      // zero channels but stay active and are served as slots free up.
      final sorted = [...active]
        ..sort((a, b) => b.weight.compareTo(a.weight));
      for (var i = 0; i < sorted.length; i++) {
        result[sorted[i].peerId] = i < channelBudget ? 1 : 0;
      }
      return Map.unmodifiable(result);
    }
    var remaining = channelBudget;
    for (final job in active) {
      result[job.peerId] = 1;
      remaining--;
    }
    final totalWeight = active.fold(0, (sum, j) => sum + j.weight);
    final remainders = <String, double>{};
    for (final job in active) {
      final exact = remaining * job.weight / totalWeight;
      final whole = exact.floor();
      result[job.peerId] = result[job.peerId]! + whole;
      remainders[job.peerId] = exact - whole;
    }
    var leftover =
        channelBudget - result.values.fold(0, (sum, v) => sum + v);
    final byRemainder = [...active]
      ..sort((a, b) =>
          remainders[b.peerId]!.compareTo(remainders[a.peerId]!));
    var i = 0;
    while (leftover > 0) {
      final peer = byRemainder[i % byRemainder.length].peerId;
      result[peer] = result[peer]! + 1;
      leftover--;
      i++;
    }
    return Map.unmodifiable(result);
  }

  /// Records measured bytes sent to one device. The [sessionId] and
  /// [payloadId] must match the job's binding; a mismatch means content
  /// is crossing between devices and is rejected outright. Reaching the
  /// payload size completes only that device.
  void recordProgress(
    String peerId, {
    required String sessionId,
    required String payloadId,
    required int sentBytes,
  }) {
    final job = _require(peerId);
    if (job.sessionId != sessionId || job.payload.payloadId != payloadId) {
      throw StateError('Content does not belong to this device job.');
    }
    if (job.state != DispatchJobState.active) {
      throw StateError('Job is not active.');
    }
    if (sentBytes < job.sentBytes || sentBytes > job.payload.totalBytes) {
      throw ArgumentError.value(sentBytes, 'sentBytes');
    }
    job.sentBytes = sentBytes;
    if (sentBytes == job.payload.totalBytes) {
      job.state = DispatchJobState.done;
    }
  }

  void pause(String peerId) {
    final job = _require(peerId);
    if (job.state == DispatchJobState.active) {
      job.state = DispatchJobState.paused;
    }
  }

  void resume(String peerId) {
    final job = _require(peerId);
    if (job.state == DispatchJobState.paused ||
        job.state == DispatchJobState.queued) {
      job.state = DispatchJobState.active;
    }
  }

  /// Cancels one device only; its channels return to the pool.
  void cancel(String peerId) {
    final job = _require(peerId);
    if (job.state != DispatchJobState.done) {
      job.state = DispatchJobState.cancelled;
    }
  }

  /// Marks one device failed with a user-visible reason. Others keep
  /// sending; [retry] resumes this device from its recorded progress.
  void fail(String peerId, String reason) {
    final job = _require(peerId);
    if (job.state == DispatchJobState.active ||
        job.state == DispatchJobState.paused) {
      job.state = DispatchJobState.failed;
      job.failureReason = reason;
    }
  }

  void retry(String peerId) {
    final job = _require(peerId);
    if (job.state == DispatchJobState.failed) {
      job.state = DispatchJobState.active;
      job.failureReason = null;
    }
  }

  DispatchJobStatus statusOf(String peerId) {
    final job = _require(peerId);
    return DispatchJobStatus(
      peerId: job.peerId,
      payloadId: job.payload.payloadId,
      state: job.state,
      sentBytes: job.sentBytes,
      totalBytes: job.payload.totalBytes,
      allocatedChannels: channelAllocation()[peerId] ?? 0,
      failureReason: job.failureReason,
    );
  }

  List<DispatchJobStatus> get statuses =>
      _jobs.keys.map(statusOf).toList(growable: false);

  bool get allFinished => _jobs.values.every((j) =>
      j.state == DispatchJobState.done ||
      j.state == DispatchJobState.cancelled);

  _Job _require(String peerId) {
    final job = _jobs[peerId];
    if (job == null) throw ArgumentError.value(peerId, 'peerId');
    return job;
  }
}