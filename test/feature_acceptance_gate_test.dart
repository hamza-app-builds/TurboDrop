import 'package:flutter_test/flutter_test.dart';
import 'package:turbodrop/engine/feature_acceptance_gate.dart';

final candidateAt = DateTime(2026, 12, 28, 12);
const candidateCommit = 'abc123';

FeatureAcceptanceGate gate() => FeatureAcceptanceGate(
      candidateCommit: candidateCommit,
      candidateAt: candidateAt,
    );

StageEvidence ev(
  GateStage stage, {
  bool passed = true,
  String commit = candidateCommit,
  DateTime? at,
  String? runId,
  String? device,
}) =>
    StageEvidence(
      stage: stage,
      passed: passed,
      commitSha: commit,
      recordedAt: at ?? candidateAt.subtract(const Duration(hours: 2)),
      runId: runId ?? (stage == GateStage.ciGreen ? '350' : null),
      deviceModel:
          device ?? (stage == GateStage.realDevice ? 'Pixel 8' : null),
    );

List<StageEvidence> fullEvidence() =>
    [for (final s in GateStage.values) ev(s)];

FeatureSubmission feature(List<StageEvidence> evidence,
        {List<StageWaiver> waivers = const [], int point = 7}) =>
    FeatureSubmission(
      point: point,
      nameAr: 'عقل القنوات',
      evidence: evidence,
      waivers: waivers,
    );

DeviceMeasurement device({
  String id = 'dev-a',
  DeviceRole role = DeviceRole.sender,
  String build = 'v3.1.3+1',
  int? cellular = 0,
  bool integrity = true,
  bool resume = true,
  bool completed = true,
  DateTime? at,
  List<ChannelTierMeasurement>? tiers,
}) =>
    DeviceMeasurement(
      deviceId: id,
      model: id == 'dev-a' ? 'Pixel 8' : 'Galaxy A55',
      osVersion: 'Android 15',
      role: role,
      appBuild: build,
      measuredAt: at ?? candidateAt.subtract(const Duration(days: 1)),
      tiers: tiers ??
          [
            for (final c in [4, 8, 12, 16, 20])
              ChannelTierMeasurement(
                channels: c,
                megaBytesPerSecond: 10.0 + c,
                p95RttMs: 40,
                maxTempCelsius: 39,
              ),
          ],
      cellularBytes: cellular,
      integrityVerified: integrity,
      resumeAfterInterruptionVerified: resume,
      completed: completed,
    );

TwoDeviceMeasurementGate deviceGate() => TwoDeviceMeasurementGate(
      candidateBuild: 'v3.1.3+1',
      candidateAt: candidateAt,
    );

void main() {
  group('point 33 feature gate', () {
    test('full passing evidence on candidate commit is accepted', () {
      final d = gate().judge(feature(fullEvidence()));
      expect(d.accepted, isTrue);
      expect(d.blockersAr, isEmpty);
    });

    test('protocol unit alone stays partial: missing stages block by name',
        () {
      final d = gate().judge(feature([ev(GateStage.unit)]));
      expect(d.accepted, isFalse);
      expect(d.blockersAr.length, GateStage.values.length - 1);
      expect(d.blockersAr.join(), contains('تكامل واجهة ومحرك'));
      expect(d.blockersAr.join(), contains('جهاز حقيقي'));
    });

    test('newest failure overrides an older pass', () {
      final evidence = fullEvidence()
        ..add(ev(GateStage.securityLeak,
            passed: false, at: candidateAt.subtract(const Duration(hours: 1))));
      final d = gate().judge(feature(evidence));
      expect(d.accepted, isFalse);
      expect(d.blockersAr.join(), contains('أمان وتسريب'));
    });

    test('CI green on another commit does not prove the candidate', () {
      final evidence = [
        for (final s in GateStage.values)
          ev(s, commit: s == GateStage.ciGreen ? 'other999' : candidateCommit),
      ];
      final d = gate().judge(feature(evidence));
      expect(d.accepted, isFalse);
      expect(d.blockersAr.join(), contains('commit آخر'));
    });

    test('CI without run id and device without model block', () {
      final evidence = [
        for (final s in GateStage.values)
          StageEvidence(
            stage: s,
            passed: true,
            commitSha: candidateCommit,
            recordedAt: candidateAt.subtract(const Duration(hours: 1)),
          ),
      ];
      final d = gate().judge(feature(evidence));
      expect(d.accepted, isFalse);
      expect(d.blockersAr.length, 2);
    });

    test('stale evidence blocks', () {
      final evidence = [
        for (final s in GateStage.values)
          ev(s, at: candidateAt.subtract(const Duration(days: 30))),
      ];
      expect(gate().judge(feature(evidence)).accepted, isFalse);
    });

    test('waiver covers a waivable stage openly, never security or CI', () {
      final waiver = StageWaiver(
        stage: GateStage.documentation,
        reasonAr: 'التوثيق يلحق قبل النشر العام',
        approvedBy: 'جعفر',
        expiresAt: candidateAt.add(const Duration(days: 3)),
      );
      final withoutDocs = [
        for (final s in GateStage.values)
          if (s != GateStage.documentation) ev(s),
      ];
      final d = gate().judge(feature(withoutDocs, waivers: [waiver]));
      expect(d.accepted, isTrue);
      expect(d.waivedAr.single, contains('توثيق'));

      final securityWaiver = StageWaiver(
        stage: GateStage.securityLeak,
        reasonAr: 'مستعجل',
        approvedBy: 'جعفر',
        expiresAt: candidateAt.add(const Duration(days: 3)),
      );
      final withoutSecurity = [
        for (final s in GateStage.values)
          if (s != GateStage.securityLeak) ev(s),
      ];
      expect(
        gate()
            .judge(feature(withoutSecurity, waivers: [securityWaiver]))
            .accepted,
        isFalse,
      );
    });

    test('expired waiver does not cover', () {
      final waiver = StageWaiver(
        stage: GateStage.documentation,
        reasonAr: 'قديم',
        approvedBy: 'جعفر',
        expiresAt: candidateAt.subtract(const Duration(days: 1)),
      );
      final withoutDocs = [
        for (final s in GateStage.values)
          if (s != GateStage.documentation) ev(s),
      ];
      expect(
          gate().judge(feature(withoutDocs, waivers: [waiver])).accepted,
          isFalse);
    });

    test('release blocks on absent checklist point and duplicates', () {
      final d = gate().judgeRelease(
        [feature(fullEvidence(), point: 7), feature(fullEvidence(), point: 7)],
        checklistPoints: {7, 8},
      );
      expect(d.accepted, isFalse);
      expect(d.blockersAr.join(), contains('غائبة'));
      expect(d.blockersAr.join(), contains('مرتين'));
    });

    test('release accepted only when every point accepted', () {
      final d = gate().judgeRelease(
        [feature(fullEvidence(), point: 7), feature(fullEvidence(), point: 8)],
        checklistPoints: {7, 8},
      );
      expect(d.accepted, isTrue);
    });
  });

  group('point 34 two-device measurements', () {
    test('two distinct devices, all tiers, zero measured cellular: accepted',
        () {
      final d = deviceGate().judge([
        device(),
        device(id: 'dev-b', role: DeviceRole.receiver),
      ]);
      expect(d.accepted, isTrue);
      expect(d.blockersAr, isEmpty);
    });

    test('same device twice is not two devices', () {
      final d = deviceGate().judge([
        device(),
        device(role: DeviceRole.receiver),
      ]);
      expect(d.accepted, isFalse);
      expect(d.blockersAr.join(), contains('جهاز واحد'));
    });

    test('unmeasured cellular blocks the zero-data claim', () {
      final d = deviceGate().judge([
        device(cellular: null),
        device(id: 'dev-b', role: DeviceRole.receiver),
      ]);
      expect(d.accepted, isFalse);
      expect(d.blockersAr.join(), contains('غير مقاسة'));
    });

    test('any cellular byte, heat, missing tier, or wrong build blocks', () {
      final hot = [
        for (final c in [4, 8, 12, 16])
          ChannelTierMeasurement(
              channels: c,
              megaBytesPerSecond: 20,
              p95RttMs: 40,
              maxTempCelsius: 39),
        const ChannelTierMeasurement(
            channels: 20,
            megaBytesPerSecond: 20,
            p95RttMs: 40,
            maxTempCelsius: 52),
      ];
      final d = deviceGate().judge([
        device(cellular: 1024, tiers: hot),
        device(id: 'dev-b', role: DeviceRole.receiver, build: 'old'),
      ]);
      expect(d.accepted, isFalse);
      final text = d.blockersAr.join();
      expect(text, contains('الباقة'));
      expect(text, contains('حرارة'));
      expect(text, contains('بناء غير المرشح'));
    });

    test('missing tier and unproven resume block by name', () {
      final partial = [
        const ChannelTierMeasurement(
            channels: 4,
            megaBytesPerSecond: 20,
            p95RttMs: 40,
            maxTempCelsius: 39),
      ];
      final d = deviceGate().judge([
        device(tiers: partial, resume: false),
        device(id: 'dev-b', role: DeviceRole.receiver),
      ]);
      expect(d.accepted, isFalse);
      expect(d.blockersAr.join(), contains('قنوات 20'));
      expect(d.blockersAr.join(), contains('الاستئناف'));
    });
  });
}