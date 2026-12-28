import 'package:flutter_test/flutter_test.dart';
import 'package:turbodrop/engine/smart_schedule.dart';

void main() {
  const policy = SmartSchedulePolicy(
    nightWindow: NightWindow(startHour: 23, endHour: 6),
  );

  DeviceSnapshot at(int hour,
          {bool charging = true, int battery = 80, double thermal = 0.2}) =>
      DeviceSnapshot(
        now: DateTime(2026, 12, 28, hour),
        isCharging: charging,
        batteryPercent: battery,
        thermalPressure: thermal,
      );

  test('runs at night while charging with healthy battery and temperature',
      () {
    final d = SmartScheduler.decide(
        policy: policy, device: at(1), wasRunning: false);
    expect(d.action, ScheduleAction.run);
    expect(d.reason, ScheduleReason.ready);
  });

  test('waits outside the night window and reports the next opening', () {
    final d = SmartScheduler.decide(
        policy: policy, device: at(14), wasRunning: false);
    expect(d.action, ScheduleAction.wait);
    expect(d.reason, ScheduleReason.outsideNightWindow);
    expect(d.retryAt, DateTime(2026, 12, 28, 23));
  });

  test('running job pauses when the window closes or charger unplugs', () {
    expect(
      SmartScheduler.decide(policy: policy, device: at(7), wasRunning: true)
          .action,
      ScheduleAction.pause,
    );
    final unplugged = SmartScheduler.decide(
        policy: policy, device: at(1, charging: false), wasRunning: true);
    expect(unplugged.action, ScheduleAction.pause);
    expect(unplugged.reason, ScheduleReason.notCharging);
  });

  test('battery hysteresis: pause below 25, no resume until 40 unplugged',
      () {
    const open = SmartSchedulePolicy(requireCharging: false);
    expect(
      SmartScheduler.decide(
              policy: open,
              device: at(1, charging: false, battery: 24),
              wasRunning: true)
          .reason,
      ScheduleReason.batteryLow,
    );
    expect(
      SmartScheduler.decide(
              policy: open,
              device: at(1, charging: false, battery: 30),
              wasRunning: false)
          .reason,
      ScheduleReason.batteryRecovering,
    );
    expect(
      SmartScheduler.decide(
              policy: open,
              device: at(1, charging: false, battery: 40),
              wasRunning: false)
          .mayRun,
      isTrue,
    );
    // Charging toward recovery may start below the resume level.
    expect(
      SmartScheduler.decide(
              policy: policy, device: at(1, battery: 30), wasRunning: false)
          .mayRun,
      isTrue,
    );
  });

  test('thermal hysteresis: pause above 0.75, resume below 0.5', () {
    expect(
      SmartScheduler.decide(
              policy: policy, device: at(1, thermal: 0.8), wasRunning: true)
          .reason,
      ScheduleReason.thermalHigh,
    );
    expect(
      SmartScheduler.decide(
              policy: policy, device: at(1, thermal: 0.6), wasRunning: false)
          .reason,
      ScheduleReason.thermalRecovering,
    );
    expect(
      SmartScheduler.decide(
              policy: policy, device: at(1, thermal: 0.5), wasRunning: false)
          .mayRun,
      isTrue,
    );
  });

  test('night window wraps midnight; equal hours mean full day', () {
    const w = NightWindow(startHour: 23, endHour: 6);
    expect(w.contains(DateTime(2026, 1, 1, 23)), isTrue);
    expect(w.contains(DateTime(2026, 1, 1, 5)), isTrue);
    expect(w.contains(DateTime(2026, 1, 1, 6)), isFalse);
    expect(w.contains(DateTime(2026, 1, 1, 22)), isFalse);
    const allDay = NightWindow(startHour: 0, endHour: 0);
    expect(allDay.contains(DateTime(2026, 1, 1, 15)), isTrue);
  });

  test('policy survives a JSON round trip', () {
    final restored = SmartSchedulePolicy.fromJson(policy.toJson());
    expect(restored.requireCharging, isTrue);
    expect(restored.nightWindow?.startHour, 23);
    expect(restored.nightWindow?.endHour, 6);
    expect(restored.pauseBelowBatteryPercent, 25);
    expect(restored.resumeBelowThermal, 0.5);
  });

  test('queue orders by deadline, priority, then sequence; blocked = empty',
      () {
    final queue = ScheduledJobQueue([
      const ScheduledJob(id: 'late', sequence: 0, priority: 9),
      ScheduledJob(
          id: 'due', sequence: 1, deadline: DateTime(2026, 12, 29)),
      const ScheduledJob(id: 'normal', sequence: 2),
    ]);
    const run = ScheduleDecision(ScheduleAction.run, ScheduleReason.ready);
    expect(queue.runnable(run).map((j) => j.id),
        ['due', 'late', 'normal']);
    const wait =
        ScheduleDecision(ScheduleAction.wait, ScheduleReason.notCharging);
    expect(queue.runnable(wait), isEmpty);
    expect(queue.remove('late'), isTrue);
    expect(queue.length, 2);
  });
}