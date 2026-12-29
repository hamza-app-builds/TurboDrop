/// User-facing transfer priority and adaptive lane policy.
///
/// A "lane" is an application-level concurrent HTTP range/chunk request,
/// not an independent Wi-Fi radio channel. Shared Wi-Fi airtime and router
/// capacity still constrain all traffic.
enum TransferPriority { transferFirst, internetFirst, balanced }

enum TransferLaneSelection {
  automatic,
  lanes4,
  lanes8,
  lanes12,
  lanes16,
  lanes20,
}

extension TransferLaneSelectionValue on TransferLaneSelection {
  int? get requestedLanes => switch (this) {
    TransferLaneSelection.automatic => null,
    TransferLaneSelection.lanes4 => 4,
    TransferLaneSelection.lanes8 => 8,
    TransferLaneSelection.lanes12 => 12,
    TransferLaneSelection.lanes16 => 16,
    TransferLaneSelection.lanes20 => 20,
  };
}

class TransferNetworkSnapshot {
  const TransferNetworkSnapshot({
    required this.peerMaxStreams,
    required this.estimatedMbps,
    this.roundTripMs,
    this.packetLossPercent,
    this.thermalPressure = 0,
    this.batteryPercent,
    this.internetBusy = false,
    this.retryRatePercent,
    this.measuredThroughputMbps,
  });

  final int peerMaxStreams;
  final int estimatedMbps;
  final double? roundTripMs;
  final double? packetLossPercent;

  /// 0 = cool, 1 = severe thermal pressure.
  final double thermalPressure;

  /// Measured device battery percentage; null when the platform does not expose it.
  final int? batteryPercent;

  /// True only when the user/device has an actual signal that other traffic
  /// is active. Do not infer this from a single speed estimate.
  final bool internetBusy;

  /// Measured share of chunk attempts that had to be retried, 0–100
  /// (TD-010). Null when no transfer has produced retry accounting yet;
  /// never synthesize it from RTT/loss estimates.
  final double? retryRatePercent;

  /// Throughput actually measured on a recent transfer, in Mbit/s
  /// (TD-010). Null when unmeasured. When present it bounds the
  /// automatic lane choice below the (possibly optimistic) link
  /// estimate; it is not a promise of future speed.
  final double? measuredThroughputMbps;
}

class TransferPolicyDecision {
  const TransferPolicyDecision({
    required this.applicationLanes,
    required this.priority,
    required this.isAutomatic,
    required this.reason,
  });

  final int applicationLanes;
  final TransferPriority priority;
  final bool isAutomatic;
  final String reason;
}

class TransferPolicy {
  const TransferPolicy._();

  static TransferPolicyDecision decide({
    required TransferPriority priority,
    required TransferLaneSelection selection,
    required TransferNetworkSnapshot network,
    required int profileMaxStreams,
  }) {
    final peerCap = network.peerMaxStreams.clamp(1, 20).toInt();
    final profileCap = profileMaxStreams.clamp(1, 20).toInt();
    final hardwareCap = peerCap < profileCap ? peerCap : profileCap;

    var priorityCap = switch (priority) {
      TransferPriority.transferFirst => 20,
      TransferPriority.balanced => 8,
      TransferPriority.internetFirst => 4,
    };

    final loss = (network.packetLossPercent ?? 0).clamp(0, 100).toDouble();
    final rtt = network.roundTripMs;
    final thermal = network.thermalPressure.clamp(0, 1).toDouble();
    final battery = network.batteryPercent?.clamp(0, 100);

    // Back off quickly on congestion/heat. These are app-level limits only.
    if (loss >= 5 || (rtt != null && rtt >= 250)) {
      priorityCap = priorityCap < 2 ? priorityCap : 2;
    } else if (loss >= 2 || (rtt != null && rtt >= 150) || thermal >= 0.8) {
      priorityCap = priorityCap < 4 ? priorityCap : 4;
    } else if (thermal >= 0.6) {
      priorityCap = priorityCap < 6 ? priorityCap : 6;
    }

    if (battery != null && battery <= 10) {
      priorityCap = priorityCap < 2 ? priorityCap : 2;
    } else if (battery != null && battery <= 20) {
      priorityCap = priorityCap < 4 ? priorityCap : 4;
    }

    if (priority == TransferPriority.internetFirst && network.internetBusy) {
      priorityCap = priorityCap < 2 ? priorityCap : 2;
    }

    // TD-010: measured chunk-retry pressure is direct evidence the
    // current lane count is hurting delivery; back off hard. Invalid
    // readings (NaN/negative) are treated as unavailable, not as 0%.
    final rawRetry = network.retryRatePercent;
    final retryRate = (rawRetry != null && rawRetry.isFinite && rawRetry >= 0)
        ? rawRetry.clamp(0, 100).toDouble()
        : null;
    if (retryRate != null && retryRate >= 20) {
      priorityCap = priorityCap < 2 ? priorityCap : 2;
    } else if (retryRate != null && retryRate >= 10) {
      priorityCap = priorityCap < 4 ? priorityCap : 4;
    } else if (retryRate != null && retryRate >= 5) {
      priorityCap = priorityCap < 6 ? priorityCap : 6;
    }

    // TD-010: measured throughput bounds the automatic choice. A link
    // estimate alone must not open 20 lanes on a path that recently
    // delivered far less; equally, a fast measurement never raises
    // lanes above the estimate-based choice.
    final rawThroughput = network.measuredThroughputMbps;
    final measuredMbps =
        (rawThroughput != null && rawThroughput.isFinite && rawThroughput > 0)
        ? rawThroughput
        : null;
    final effectiveMbps = measuredMbps == null
        ? network.estimatedMbps
        : (measuredMbps < network.estimatedMbps
              ? measuredMbps.floor()
              : network.estimatedMbps);

    final requested = selection.requestedLanes;
    // estimatedMbps == 0 means "unknown" (QR peers carry no link
    // estimate), not a measured 0 Mbit/s link. Treating unknown as the
    // slowest bucket pinned real transfers to 2 lanes and was a direct
    // cause of the ~1 MB/s device speed. Unknown starts at a balanced
    // 6 lanes; measured throughput/retry telemetry then bounds it.
    final linkUnknown = measuredMbps == null && network.estimatedMbps <= 0;
    var chosen =
        requested ??
        _automaticChoice(
          estimatedMbps: effectiveMbps,
          hardwareCap: hardwareCap,
          priorityCap: priorityCap,
          linkUnknown: linkUnknown,
        );

    if (chosen > hardwareCap) chosen = hardwareCap;
    if (chosen > priorityCap) chosen = priorityCap;
    if (chosen < 1) chosen = 1;

    final automatic = selection == TransferLaneSelection.automatic;
    final appliedSignals = <String>[
      if (network.roundTripMs != null) 'RTT',
      if (network.packetLossPercent != null) 'packet loss',
      if (network.thermalPressure > 0) 'thermal',
      if (network.batteryPercent != null) 'battery',
      if (network.internetBusy) 'internet contention',
      if (retryRate != null) 'chunk retry rate',
      if (measuredMbps != null) 'measured throughput',
    ];
    final telemetryNote = appliedSignals.isNotEmpty
        ? 'live telemetry applied: ${appliedSignals.join(', ')}'
        : 'live RTT, packet-loss, thermal, and internet-contention telemetry is unavailable; no telemetry-based backoff was applied';
    final reason = automatic
        ? 'Auto selected $chosen app-level lanes from peer capability, link estimate, and priority; $telemetryNote.'
        : 'Requested ${requested ?? chosen} lanes; effective limit is $chosen after peer and priority caps; $telemetryNote.';

    return TransferPolicyDecision(
      applicationLanes: chosen,
      priority: priority,
      isAutomatic: automatic,
      reason: reason,
    );
  }

  static int _automaticChoice({
    required int estimatedMbps,
    required int hardwareCap,
    required int priorityCap,
    bool linkUnknown = false,
  }) {
    final byLink = linkUnknown
        ? 6
        : switch (estimatedMbps) {
            < 25 => 2,
            < 80 => 4,
            < 180 => 8,
            < 400 => 12,
            < 800 => 16,
            _ => 20,
          };
    var chosen = byLink;
    if (chosen > hardwareCap) chosen = hardwareCap;
    if (chosen > priorityCap) chosen = priorityCap;
    return chosen < 1 ? 1 : chosen;
  }
}
