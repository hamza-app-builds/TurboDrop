import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:turbodrop/core/themes.dart';
import 'package:turbodrop/engine/live_metrics.dart';
import 'package:turbodrop/widgets/live_metrics_panel.dart';

LiveMetricsSample sample({
  required int second,
  required int transferred,
  int total = 100 * 1024 * 1024,
  double speed = 10,
  int lanes = 8,
  List<double> laneSpeeds = const [],
  double? thermal,
  int? battery,
  double? rtt,
  double? loss,
  int? cellular,
}) {
  return LiveMetricsSample(
    at: DateTime.utc(2026).add(Duration(seconds: second)),
    transferredBytes: transferred,
    totalBytes: total,
    speedMBps: speed,
    activeLanes: lanes,
    laneSpeedsMBps: laneSpeeds,
    thermalPressure: thermal,
    batteryPercent: battery,
    roundTripMs: rtt,
    packetLossPercent: loss,
    cellularBytes: cellular,
  );
}

void main() {
  group('LiveMetricsTracker', () {
    test('empty snapshot invents nothing', () {
      final snap = LiveMetricsTracker().snapshot;
      expect(snap.sampleCount, 0);
      expect(snap.cellularBytes, isNull);
      expect(snap.cellularBytesMeasured, isFalse);
      expect(snap.etaSeconds, isNull);
      expect(snap.reason, SlowdownReason.none);
    });

    test('peak, average, EWMA and ETA come from measured samples', () {
      final tracker = LiveMetricsTracker(ewmaAlpha: 0.5);
      tracker.add(sample(second: 0, transferred: 0, speed: 10));
      final snap = tracker.add(
        sample(second: 2, transferred: 20 * 1024 * 1024, speed: 20),
      );
      expect(snap.peakSpeedMBps, 20);
      expect(snap.averageSpeedMBps, closeTo(10, 0.001));
      expect(snap.smoothedSpeedMBps, closeTo(15, 0.001));
      // 80 MB remaining at smoothed 15 MB/s -> 6 s (ceil).
      expect(snap.etaSeconds, 6);
      expect(snap.speedHistoryMBps.length, 2);
    });

    test('history is a bounded ring buffer', () {
      final tracker = LiveMetricsTracker(historyCapacity: 3);
      for (var i = 0; i < 6; i++) {
        tracker.add(sample(second: i, transferred: i * 1024, speed: i + 1));
      }
      expect(tracker.snapshot.speedHistoryMBps.length, 3);
      expect(tracker.snapshot.sampleCount, 6);
    });

    test('measured zero cellular is distinct from unmeasured', () {
      final unmeasured = LiveMetricsTracker()
        ..add(sample(second: 0, transferred: 0));
      expect(unmeasured.snapshot.cellularBytesMeasured, isFalse);

      final measuredZero = LiveMetricsTracker()
        ..add(sample(second: 0, transferred: 0, cellular: 0));
      expect(measuredZero.snapshot.cellularBytesMeasured, isTrue);
      expect(measuredZero.snapshot.cellularBytes, 0);
    });

    test('stall is diagnosed after 5s without byte progress', () {
      final tracker = LiveMetricsTracker();
      tracker.add(sample(second: 0, transferred: 1024, speed: 5));
      tracker.add(sample(second: 3, transferred: 1024, speed: 0));
      final snap = tracker.add(sample(second: 6, transferred: 1024, speed: 0));
      expect(snap.reason, SlowdownReason.stalled);
    });

    test('measured platform causes win over generic collapse', () {
      final hot = LiveMetricsTracker()
        ..add(sample(second: 0, transferred: 0, speed: 50, thermal: 0.9));
      expect(hot.snapshot.reason, SlowdownReason.thermal);

      final lossy = LiveMetricsTracker()
        ..add(sample(second: 0, transferred: 0, speed: 50, loss: 7));
      expect(lossy.snapshot.reason, SlowdownReason.packetLoss);

      final slow = LiveMetricsTracker()
        ..add(sample(second: 0, transferred: 0, speed: 50, rtt: 400));
      expect(slow.snapshot.reason, SlowdownReason.highLatency);
    });

    test('lane imbalance needs a measured per-lane breakdown', () {
      final tracker = LiveMetricsTracker();
      final snap = tracker.add(
        sample(
          second: 0,
          transferred: 0,
          speed: 10,
          laneSpeeds: const [9.5, 0.2, 0.2, 0.1],
        ),
      );
      expect(snap.reason, SlowdownReason.laneImbalance);
      expect(snap.hasLaneBreakdown, isTrue);
    });

    test('speed collapse below 35% of peak is diagnosed', () {
      final tracker = LiveMetricsTracker(ewmaAlpha: 1);
      tracker.add(sample(second: 0, transferred: 0, speed: 40));
      final snap = tracker.add(
        sample(second: 1, transferred: 40 * 1024 * 1024, speed: 10),
      );
      expect(snap.reason, SlowdownReason.speedCollapse);
    });

    test('completed transfer reports no slowdown and zero ETA', () {
      final tracker = LiveMetricsTracker();
      final snap = tracker.add(
        sample(second: 0, transferred: 100 * 1024 * 1024, speed: 0, lanes: 0),
      );
      expect(snap.reason, SlowdownReason.none);
      expect(snap.etaSeconds, 0);
    });

    test('invalid samples are rejected', () {
      final tracker = LiveMetricsTracker();
      expect(
        () => tracker.add(sample(second: 0, transferred: 0, speed: -1)),
        throwsArgumentError,
      );
      tracker.add(sample(second: 5, transferred: 0));
      expect(
        () => tracker.add(sample(second: 4, transferred: 0)),
        throwsArgumentError,
      );
    });
  });

  group('LiveMetricsPanel', () {
    Future<void> pumpPanel(
      WidgetTester tester,
      LiveMetricsSnapshot snapshot,
    ) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: LiveMetricsPanel(
              snapshot: snapshot,
              theme: TurboThemes.all.first,
              isArabic: true,
            ),
          ),
        ),
      );
    }

    testWidgets('unmeasured telemetry is labelled, never zero-claimed',
        (tester) async {
      final tracker = LiveMetricsTracker()
        ..add(sample(second: 0, transferred: 0, speed: 12));
      await pumpPanel(tester, tracker.snapshot);
      expect(find.byKey(const ValueKey('live-metrics-panel')), findsOneWidget);
      expect(find.text('غير مقاس'), findsWidgets);
      expect(find.textContaining('صفر باقة'), findsNothing);
      expect(find.textContaining('12.0 MB/s'), findsWidgets);
    });

    testWidgets('measured zero cellular shows the zero-data claim',
        (tester) async {
      final tracker = LiveMetricsTracker()
        ..add(sample(second: 0, transferred: 0, speed: 12, cellular: 0));
      await pumpPanel(tester, tracker.snapshot);
      expect(find.textContaining('صفر باقة'), findsOneWidget);
    });
  });
}