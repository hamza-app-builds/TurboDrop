import 'package:flutter_test/flutter_test.dart';
import 'package:turbodrop/engine/adaptive_channel_brain.dart';

DeviceTransferCapability device({
  int cpuCores = 16,
  int maxChannels = 20,
  int? freeRamBytes,
}) {
  return DeviceTransferCapability(
    cpuCores: cpuCores,
    maxChannels: maxChannels,
    freeRamBytes: freeRamBytes,
  );
}

AdaptiveChannelBrain brain({
  DeviceTransferCapability? local,
  DeviceTransferCapability? peer,
}) {
  return AdaptiveChannelBrain(
    local: local ?? device(),
    peer: peer ?? device(),
  );
}

List<ChannelWorkUnit> units(int count, {int bytes = 1024 * 1024}) => [
      for (var i = 0; i < count; i++)
        ChannelWorkUnit(id: 'u$i', bytes: bytes, offset: i * bytes),
    ];

void healthySample(AdaptiveChannelBrain b, {int channelId = 0}) {
  b.reportSample(
    channelId,
    bytes: 1024 * 1024,
    elapsed: const Duration(milliseconds: 100),
    rttMs: 20,
    lossRate: 0,
    thermalPressure: 0.2,
    batteryPercent: 90,
    charging: true,
  );
}

void main() {
  test('starts at four channels and invents nothing before measurements', () {
    final b = brain();
    expect(b.targetChannels, 4);
    expect(b.decision.hasMeasurements, isFalse);
    expect(b.measurementTable(), isEmpty);
    expect(b.snapshots.first.ewmaBytesPerSecond, isNull);
    expect(b.snapshots.first.ewmaLossRate, isNull);
  });

  test('capability cap respects the weaker peer, CPU, and measured RAM', () {
    expect(brain(peer: device(maxChannels: 6)).capabilityCap, 6);
    expect(brain(local: device(cpuCores: 2)).capabilityCap, 4);
    // 24 MiB free / (4 MiB chunk x2 buffers) = 3 channels.
    expect(
      brain(local: device(freeRamBytes: 24 * 1024 * 1024)).capabilityCap,
      3,
    );
    expect(brain().capabilityCap, 20);
  });

  test('healthy measured streaks grow 4 -> 20 and stop at the cap', () {
    final b = brain();
    b.enqueue(units(200));
    for (var i = 0; i < 24; i++) {
      healthySample(b);
    }
    expect(b.targetChannels, 20);
    for (var i = 0; i < 6; i++) {
      healthySample(b);
    }
    expect(b.targetChannels, 20);
    expect(b.decision.reasonAr, contains('قدرة الجهازين'));
  });

  test('one lucky sample does not scale up', () {
    final b = brain();
    b.enqueue(units(50));
    healthySample(b);
    healthySample(b);
    expect(b.targetChannels, 4);
    healthySample(b);
    expect(b.targetChannels, 6);
  });

  test('severe loss halves channels and shrinks chunks', () {
    final b = brain();
    b.enqueue(units(50));
    b.reportSample(
      0,
      bytes: 1024 * 1024,
      elapsed: const Duration(milliseconds: 100),
      rttMs: 40,
      lossRate: 0.06,
    );
    expect(b.targetChannels, 2);
    expect(b.chunkSizeBytes, 256 * 1024);
  });

  test('heat and low battery back off; clean high RTT grows chunks', () {
    final hot = brain();
    hot.enqueue(units(50));
    hot.reportSample(
      0,
      bytes: 1024 * 1024,
      elapsed: const Duration(milliseconds: 100),
      thermalPressure: 0.7,
    );
    expect(hot.targetChannels, 2);

    final lowBattery = brain();
    lowBattery.enqueue(units(50));
    lowBattery.reportSample(
      0,
      bytes: 1024 * 1024,
      elapsed: const Duration(milliseconds: 100),
      batteryPercent: 15,
      charging: false,
    );
    expect(lowBattery.targetChannels, 2);
    expect(lowBattery.decision.reasonAr, contains('البطارية'));

    final clean = brain();
    clean.enqueue(units(50));
    clean.reportSample(
      0,
      bytes: 1024 * 1024,
      elapsed: const Duration(milliseconds: 100),
      rttMs: 100,
      lossRate: 0,
    );
    expect(clean.chunkSizeBytes, 4 * 1024 * 1024);
  });

  test('idle channel steals the tail of a loaded queue', () {
    final b = brain();
    b.enqueue(units(12));
    final first = b.pump();
    expect(first.length, 4);
    // Drain channel 0 twice; the other channels still hold queued work.
    for (var round = 0; round < 2; round++) {
      final running = b.snapshots[0].inFlightUnitId!;
      b.complete(
        0,
        running,
        elapsed: const Duration(milliseconds: 100),
        rttMs: 20,
        lossRate: 0,
      );
      final next = b.pump();
      expect(next.single.channelId, 0);
      if (round == 1) {
        expect(next.single.wasStolen, isTrue);
        expect(next.single.stolenFromChannelId, isNot(0));
      }
    }
  });

  test('straggler split keeps byte accounting contiguous and complete', () {
    final b = brain();
    const mib = 1024 * 1024;
    b.enqueue(units(4, bytes: 8 * mib));
    b.pump();
    final slowUnit = b.snapshots[1].inFlightUnitId!;
    b.reportProgress(1, slowUnit, mib);
    // Channel 1 measured slow, channel 0 measured fast.
    b.reportSample(
      1,
      bytes: mib,
      elapsed: const Duration(seconds: 1),
      rttMs: 30,
      lossRate: 0,
    );
    final fastUnit = b.snapshots[0].inFlightUnitId!;
    b.complete(
      0,
      fastUnit,
      elapsed: const Duration(milliseconds: 800),
      rttMs: 20,
      lossRate: 0,
    );

    final stolen = b.pump().single;
    expect(stolen.channelId, 0);
    expect(stolen.splitFromUnitId, slowUnit);
    expect(stolen.stolenFromChannelId, 1);
    // Victim keeps progress 1 MiB + half of remaining 7 MiB = 4.5 MiB;
    // thief takes the 3.5 MiB tail right after it. No gap, no overlap.
    expect(stolen.unit.bytes, 7 * mib ~/ 2);
    final slowOffset = units(4, bytes: 8 * mib)
        .firstWhere((u) => u.id == slowUnit)
        .offset;
    expect(stolen.unit.offset, slowOffset + mib + 7 * mib ~/ 2);

    b.complete(
      1,
      slowUnit,
      elapsed: const Duration(seconds: 1),
      rttMs: 30,
      lossRate: 0,
    );
    expect(b.snapshots[1].completedBytes, mib + 7 * mib ~/ 2);
    b.complete(
      0,
      stolen.unit.id,
      elapsed: const Duration(milliseconds: 350),
      rttMs: 20,
      lossRate: 0,
    );
    expect(
      b.snapshots[0].completedBytes + b.snapshots[1].completedBytes,
      8 * mib + 8 * mib,
    );
  });

  test('repeated failures pause a channel and its work is stolen', () {
    final b = brain();
    b.enqueue(units(4));
    b.pump();
    for (var attempt = 0; attempt < 3; attempt++) {
      final running = b.snapshots[0].inFlightUnitId!;
      b.fail(0, running);
      if (attempt < 2) {
        expect(b.pump().single.channelId, 0);
      }
    }
    expect(b.snapshots[0].paused, isTrue);
    expect(b.snapshots[0].queuedUnits, 1);

    final other = b.snapshots[1].inFlightUnitId!;
    b.complete(
      1,
      other,
      elapsed: const Duration(milliseconds: 100),
      rttMs: 20,
      lossRate: 0,
    );
    final stolen = b.pump().single;
    expect(stolen.channelId, 1);
    expect(stolen.stolenFromChannelId, 0);
  });

  test('a channel drowning in loss is paused on its own', () {
    final b = brain();
    b.enqueue(units(8));
    b.reportSample(
      2,
      bytes: 1024 * 1024,
      elapsed: const Duration(milliseconds: 100),
      lossRate: 0.12,
    );
    expect(b.snapshots[2].paused, isTrue);
    expect(b.snapshots[2].pauseReasonAr, contains('فقد'));
  });

  test('measurement table contains only observed channel counts', () {
    final b = brain();
    b.enqueue(units(50));
    healthySample(b);
    healthySample(b);
    healthySample(b); // scales to 6 after this window
    healthySample(b);
    final table = b.measurementTable();
    expect(table.map((r) => r.activeChannels), [4, 6]);
    expect(table.first.samples, 3);
    expect(table.first.p95RttMs, 20);
    expect(table.first.maxThermalPressure, 0.2);
    expect(table.first.averageBytesPerSecond, greaterThan(0));
  });

  test('duplicate and invalid units are rejected without partial adds', () {
    final b = brain();
    b.enqueue(units(2));
    expect(() => b.enqueue(units(2)), throwsArgumentError);
    expect(
      () => b.enqueue(const [
        ChannelWorkUnit(id: 'x', bytes: 10),
        ChannelWorkUnit(id: 'x', bytes: 10),
      ]),
      throwsArgumentError,
    );
    expect(b.pendingUnits, 2);
    expect(
      () => b.enqueue(const [ChannelWorkUnit(id: 'bad', bytes: 0)]),
      throwsArgumentError,
    );
  });

  test('peer capability JSON round-trips and malformed records reject', () {
    final original = DeviceTransferCapability(
      cpuCores: 8,
      maxChannels: 12,
      freeRamBytes: 512 * 1024 * 1024,
      storageWriteBytesPerSecond: 400 * 1024 * 1024,
      wifiBandGhz: 5,
      rssiDbm: -55,
      linkMbps: 866,
      thermalPressure: 0.3,
      batteryPercent: 80,
      charging: true,
      mtuBytes: 1500,
    );
    final parsed = DeviceTransferCapability.fromJson(original.toJson());
    expect(parsed, isNotNull);
    expect(parsed!.cpuCores, 8);
    expect(parsed.maxChannels, 12);
    expect(parsed.rssiDbm, -55);
    expect(parsed.charging, isTrue);

    expect(DeviceTransferCapability.fromJson(null), isNull);
    expect(
      DeviceTransferCapability.fromJson({'cpuCores': '8', 'maxChannels': 4}),
      isNull,
    );
    expect(
      DeviceTransferCapability.fromJson({
        'cpuCores': 8,
        'maxChannels': 99,
      }),
      isNull,
    );
    expect(
      DeviceTransferCapability.fromJson({
        'cpuCores': 8,
        'maxChannels': 4,
        'batteryPercent': 'high',
      }),
      isNull,
    );
  });

  test('full drain: every unit completes exactly once through stealing', () {
    final b = brain();
    b.enqueue(units(40, bytes: 512 * 1024));
    var guard = 0;
    while (!b.isDrained && guard++ < 200) {
      final assignments = b.pump();
      if (assignments.isEmpty) {
        // Channels may be cooling down; a measured window ticks time on.
        healthySample(b);
        continue;
      }
      for (final a in assignments) {
        b.complete(
          a.channelId,
          a.unit.id,
          elapsed: const Duration(milliseconds: 50),
          rttMs: 15,
          lossRate: 0,
        );
      }
    }
    expect(b.isDrained, isTrue);
    expect(b.completedUnits, greaterThanOrEqualTo(40));
    final totalBytes = b.snapshots.fold<int>(
      0,
      (sum, s) => sum + s.completedBytes,
    );
    expect(totalBytes, 40 * 512 * 1024);
  });
}