/// Point 21 — smart deferred sending (protocol unit, no platform calls).
///
/// Decides whether a queued transfer may run now, must pause, or must wait,
/// based on charging state, a night window, battery level and thermal
/// pressure. The platform layer supplies [DeviceSnapshot] readings; this
/// unit only applies policy, so every rule is unit-testable.
///
/// Hysteresis prevents flapping: a running job pauses at the pause
/// thresholds, but a paused job only resumes once readings recover past
/// the stricter resume thresholds.
library;

enum ScheduleAction { run, pause, wait }

enum ScheduleReason {
  ready,
  notCharging,
  outsideNightWindow,
  batteryLow,
  batteryRecovering,
  thermalHigh,
  thermalRecovering,
}

/// A daily window in local time, e.g. 23:00–06:00 (wraps midnight).
class NightWindow {
  const NightWindow({required this.startHour, required this.endHour})
      : assert(startHour >= 0 && startHour <= 23),
        assert(endHour >= 0 && endHour <= 23);

  final int startHour;
  final int endHour;

  bool contains(DateTime time) {
    final hour = time.hour;
    if (startHour == endHour) return true; // full day
    if (startHour < endHour) return hour >= startHour && hour < endHour;
    return hour >= startHour || hour < endHour; // wraps midnight
  }

  /// Next moment at or after [from] when the window opens.
  DateTime nextOpening(DateTime from) {
    if (contains(from)) return from;
    var candidate = DateTime(from.year, from.month, from.day, startHour);
    if (!candidate.isAfter(from)) {
      candidate = candidate.add(const Duration(days: 1));
    }
    return candidate;
  }

  Map<String, Object?> toJson() => {'start': startHour, 'end': endHour};

  factory NightWindow.fromJson(Map<String, Object?> json) => NightWindow(
        startHour: (json['start'] as num).toInt().clamp(0, 23),
        endHour: (json['end'] as num).toInt().clamp(0, 23),
      );
}

class SmartSchedulePolicy {
  const SmartSchedulePolicy({
    this.requireCharging = true,
    this.nightWindow,
    this.pauseBelowBatteryPercent = 25,
    this.resumeAtBatteryPercent = 40,
    this.pauseAboveThermal = 0.75,
    this.resumeBelowThermal = 0.5,
  })  : assert(pauseBelowBatteryPercent >= 0 &&
            pauseBelowBatteryPercent <= 100),
        assert(resumeAtBatteryPercent >= pauseBelowBatteryPercent &&
            resumeAtBatteryPercent <= 100),
        assert(pauseAboveThermal > 0 && pauseAboveThermal <= 1),
        assert(resumeBelowThermal >= 0 &&
            resumeBelowThermal <= pauseAboveThermal);

  final bool requireCharging;

  /// Null means any time of day is allowed.
  final NightWindow? nightWindow;

  final int pauseBelowBatteryPercent;
  final int resumeAtBatteryPercent;

  /// Thermal pressure 0 (cool) to 1 (severe), same scale as
  /// TransferNetworkSnapshot.thermalPressure.
  final double pauseAboveThermal;
  final double resumeBelowThermal;

  Map<String, Object?> toJson() => {
        'requireCharging': requireCharging,
        'nightWindow': nightWindow?.toJson(),
        'pauseBelowBatteryPercent': pauseBelowBatteryPercent,
        'resumeAtBatteryPercent': resumeAtBatteryPercent,
        'pauseAboveThermal': pauseAboveThermal,
        'resumeBelowThermal': resumeBelowThermal,
      };

  factory SmartSchedulePolicy.fromJson(Map<String, Object?> json) {
    final window = json['nightWindow'];
    return SmartSchedulePolicy(
      requireCharging: json['requireCharging'] as bool? ?? true,
      nightWindow: window is Map
          ? NightWindow.fromJson(window.cast<String, Object?>())
          : null,
      pauseBelowBatteryPercent:
          (json['pauseBelowBatteryPercent'] as num?)?.toInt() ?? 25,
      resumeAtBatteryPercent:
          (json['resumeAtBatteryPercent'] as num?)?.toInt() ?? 40,
      pauseAboveThermal:
          (json['pauseAboveThermal'] as num?)?.toDouble() ?? 0.75,
      resumeBelowThermal:
          (json['resumeBelowThermal'] as num?)?.toDouble() ?? 0.5,
    );
  }
}

class DeviceSnapshot {
  const DeviceSnapshot({
    required this.now,
    required this.isCharging,
    required this.batteryPercent,
    this.thermalPressure = 0,
  });

  final DateTime now;
  final bool isCharging;

  /// 0–100. Unknown readings must be passed as 0 so policy fails closed
  /// when charging is required; callers that cannot read battery should
  /// disable [SmartSchedulePolicy.requireCharging] explicitly.
  final int batteryPercent;
  final double thermalPressure;
}

class ScheduleDecision {
  const ScheduleDecision(this.action, this.reason, {this.retryAt});

  final ScheduleAction action;
  final ScheduleReason reason;

  /// Earliest known time to re-check, when it can be computed (night
  /// window). Null when recovery depends on device state changes.
  final DateTime? retryAt;

  bool get mayRun => action == ScheduleAction.run;
}

class SmartScheduler {
  const SmartScheduler._();

  /// [wasRunning] selects hysteresis thresholds: running jobs pause at
  /// the pause thresholds; waiting/paused jobs resume only past the
  /// resume thresholds.
  static ScheduleDecision decide({
    required SmartSchedulePolicy policy,
    required DeviceSnapshot device,
    required bool wasRunning,
  }) {
    final window = policy.nightWindow;
    if (window != null && !window.contains(device.now)) {
      return ScheduleDecision(
        wasRunning ? ScheduleAction.pause : ScheduleAction.wait,
        ScheduleReason.outsideNightWindow,
        retryAt: window.nextOpening(device.now),
      );
    }
    if (policy.requireCharging && !device.isCharging) {
      return ScheduleDecision(
        wasRunning ? ScheduleAction.pause : ScheduleAction.wait,
        ScheduleReason.notCharging,
      );
    }
    final battery = device.batteryPercent.clamp(0, 100);
    if (wasRunning) {
      if (battery < policy.pauseBelowBatteryPercent) {
        return const ScheduleDecision(
            ScheduleAction.pause, ScheduleReason.batteryLow);
      }
      if (device.thermalPressure > policy.pauseAboveThermal) {
        return const ScheduleDecision(
            ScheduleAction.pause, ScheduleReason.thermalHigh);
      }
    } else {
      // While charging, a rising battery may start below the resume
      // level; only block when not charging toward recovery.
      if (!device.isCharging && battery < policy.resumeAtBatteryPercent) {
        return const ScheduleDecision(
            ScheduleAction.wait, ScheduleReason.batteryRecovering);
      }
      if (device.thermalPressure > policy.resumeBelowThermal) {
        return const ScheduleDecision(
            ScheduleAction.wait, ScheduleReason.thermalRecovering);
      }
    }
    return const ScheduleDecision(ScheduleAction.run, ScheduleReason.ready);
  }
}

/// A queued deferred transfer. Ordering: earlier deadline first, then
/// higher priority, then insertion order (stable by [sequence]).
class ScheduledJob {
  const ScheduledJob({
    required this.id,
    required this.sequence,
    this.priority = 0,
    this.deadline,
  });

  final String id;
  final int sequence;
  final int priority;
  final DateTime? deadline;
}

class ScheduledJobQueue {
  ScheduledJobQueue([Iterable<ScheduledJob> jobs = const []])
      : _jobs = List.of(jobs);

  final List<ScheduledJob> _jobs;

  void add(ScheduledJob job) => _jobs.add(job);
  bool remove(String id) {
    final before = _jobs.length;
    _jobs.removeWhere((job) => job.id == id);
    return _jobs.length != before;
  }

  int get length => _jobs.length;

  /// Jobs in execution order. When [decision] forbids running, returns
  /// empty so callers cannot accidentally start work.
  List<ScheduledJob> runnable(ScheduleDecision decision) {
    if (!decision.mayRun) return const [];
    final sorted = List.of(_jobs)
      ..sort((a, b) {
        final ad = a.deadline, bd = b.deadline;
        if (ad != null && bd != null) {
          final byDeadline = ad.compareTo(bd);
          if (byDeadline != 0) return byDeadline;
        } else if (ad != null) {
          return -1;
        } else if (bd != null) {
          return 1;
        }
        final byPriority = b.priority.compareTo(a.priority);
        if (byPriority != 0) return byPriority;
        return a.sequence.compareTo(b.sequence);
      });
    return List.unmodifiable(sorted);
  }
}