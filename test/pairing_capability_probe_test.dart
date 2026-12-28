import 'package:flutter_test/flutter_test.dart';
import 'package:turbodrop/engine/pairing_capability_probe.dart';

final now = DateTime.fromMillisecondsSinceEpoch(1700000000000);

CapabilitySnapshot snapshot({
  String sessionId = 'pair-1',
  int sequence = 0,
  DateTime? measuredAt,
  int maxChannels = 20,
  StorageProbeResult? storageProbe,
  int? rssiDbm,
  double? linkMbps,
  PathProbeResult? path,
}) {
  return assembleSnapshot(
    sessionId: sessionId,
    sequence: sequence,
    measuredAt: measuredAt ?? now,
    cpuCores: 8,
    maxChannels: maxChannels,
    storageProbe: storageProbe,
    rssiDbm: rssiDbm,
    linkMbps: linkMbps,
    path: path,
  );
}

StorageProbeResult storage({
  int bytes = 64 * 1024 * 1024,
  Duration elapsed = const Duration(seconds: 1),
  bool fsync = true,
}) {
  return StorageProbeResult(
    bytesWritten: bytes,
    elapsed: elapsed,
    fsyncIncluded: fsync,
  );
}

void main() {
  test('storage probe only trusted with fsync and plausible rate', () {
    expect(storage().trustedBytesPerSecond, 64 * 1024 * 1024);
    expect(storage(fsync: false).trustedBytesPerSecond, isNull);
    expect(
      storage(bytes: 512 * 1024).trustedBytesPerSecond,
      isNull,
    );
    expect(
      storage(elapsed: const Duration(microseconds: 1))
          .trustedBytesPerSecond,
      isNull,
    );
    expect(storage(elapsed: Duration.zero).trustedBytesPerSecond, isNull);
  });

  test('path probe median p95 jitter and loss from real replies', () {
    final path = PathProbeResult(
      sent: 10,
      rtts: [
        for (var i = 1; i <= 8; i++) Duration(milliseconds: i * 10),
      ],
    );
    expect(path.lossFraction, closeTo(0.2, 1e-9));
    expect(path.medianRttMs, 45);
    expect(path.p95RttMs, 80);
    expect(path.jitterMs, 10);
    final silent = PathProbeResult(sent: 5, rtts: const []);
    expect(silent.medianRttMs, isNull);
    expect(silent.lossFraction, 1);
  });

  test('unmeasured readings stay null in the snapshot', () {
    final snap = snapshot();
    expect(snap.capability.freeRamBytes, isNull);
    expect(snap.capability.storageWriteBytesPerSecond, isNull);
    expect(snap.capability.rssiDbm, isNull);
  });

  test('snapshot JSON round trip and strict rejection', () {
    final snap = snapshot(
      sequence: 3,
      storageProbe: storage(),
      rssiDbm: -55,
      path: PathProbeResult(
        sent: 3,
        rtts: const [Duration(milliseconds: 5)],
      ),
    );
    final parsed = CapabilitySnapshot.fromJson(snap.toJson());
    expect(parsed, isNotNull);
    expect(parsed!.sequence, 3);
    expect(parsed.capability.rssiDbm, -55);
    expect(parsed.path!.rtts.single, const Duration(milliseconds: 5));
    expect(CapabilitySnapshot.fromJson({'sessionId': 'x'}), isNull);
    expect(CapabilitySnapshot.fromJson('nope'), isNull);
    final tampered = snap.toJson()..['sequence'] = -1;
    expect(CapabilitySnapshot.fromJson(tampered), isNull);
  });

  test('agree derives ceiling bottleneck and starting channels', () {
    final exchange = PairingCapabilityExchange(sessionId: 'pair-1')
      ..beginMeasuring()
      ..submitLocal(snapshot(storageProbe: storage(), linkMbps: 866))
      ..submitPeer(
        snapshot(
          maxChannels: 12,
          storageProbe: storage(elapsed: const Duration(seconds: 2)),
        ),
        now: now,
      );
    final verdict = exchange.agree(now: now);
    expect(exchange.state, PairingProbeState.agreed);
    expect(verdict.channelCeiling, 12);
    expect(verdict.startingChannels, 4);
    // Peer storage at 32 MiB/s is the slowest measured ceiling.
    expect(verdict.bottleneckBytesPerSecond, 32 * 1024 * 1024);
    expect(verdict.warningsAr, isEmpty);
  });

  test('no measured ceiling means null bottleneck and cautious start', () {
    final exchange = PairingCapabilityExchange(sessionId: 'pair-1')
      ..beginMeasuring()
      ..submitLocal(snapshot())
      ..submitPeer(snapshot(), now: now);
    final verdict = exchange.agree(now: now);
    expect(verdict.bottleneckBytesPerSecond, isNull);
    expect(verdict.startingChannels, 2);
    expect(verdict.warningsAr, isNotEmpty);
  });

  test('weak signal and packet loss warn and lower the start', () {
    final exchange = PairingCapabilityExchange(sessionId: 'pair-1')
      ..beginMeasuring()
      ..submitLocal(snapshot(
        storageProbe: storage(),
        path: PathProbeResult(
          sent: 10,
          rtts: const [Duration(milliseconds: 20)],
        ),
      ))
      ..submitPeer(snapshot(rssiDbm: -82), now: now);
    final verdict = exchange.agree(now: now);
    expect(verdict.startingChannels, 2);
    expect(verdict.warningsAr.length, greaterThanOrEqualTo(2));
  });

  test('foreign session snapshot fails closed', () {
    final exchange = PairingCapabilityExchange(sessionId: 'pair-1')
      ..beginMeasuring()
      ..submitPeer(snapshot(sessionId: 'other'), now: now);
    expect(exchange.state, PairingProbeState.failed);
    expect(exchange.failureAr, isNotNull);
  });

  test('stale peer snapshot is rejected', () {
    final exchange = PairingCapabilityExchange(sessionId: 'pair-1')
      ..beginMeasuring()
      ..submitPeer(
        snapshot(measuredAt: now.subtract(const Duration(minutes: 5))),
        now: now,
      );
    expect(exchange.state, PairingProbeState.failed);
  });

  test('replayed peer sequence is rejected', () {
    final exchange = PairingCapabilityExchange(sessionId: 'pair-1')
      ..beginMeasuring()
      ..submitPeer(snapshot(sequence: 2), now: now)
      ..submitPeer(snapshot(sequence: 2), now: now);
    expect(exchange.state, PairingProbeState.failed);
  });

  test('agree before both snapshots throws', () {
    final exchange = PairingCapabilityExchange(sessionId: 'pair-1')
      ..beginMeasuring()
      ..submitLocal(snapshot());
    expect(() => exchange.agree(now: now), throwsStateError);
  });

  test('probe plan bounds are enforced', () {
    expect(
      () => CapabilityProbePlan(storageProbeBytes: 1024),
      throwsArgumentError,
    );
    expect(() => CapabilityProbePlan(pingSamples: 1), throwsArgumentError);
    expect(CapabilityProbePlan().storageProbeBytes, 64 * 1024 * 1024);
  });
}