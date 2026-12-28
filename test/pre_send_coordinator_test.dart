import 'package:flutter_test/flutter_test.dart';
import 'package:turbodrop/engine/guest_session.dart';
import 'package:turbodrop/engine/live_metrics.dart';
import 'package:turbodrop/engine/multi_device_dispatch.dart';
import 'package:turbodrop/engine/pre_send_coordinator.dart';
import 'package:turbodrop/engine/smart_compression_planner.dart';
import 'package:turbodrop/engine/smart_schedule.dart';
import 'package:turbodrop/engine/transfer_assistant.dart';
import 'package:turbodrop/engine/transfer_memory.dart';

void main() {
  final now = DateTime(2026, 12, 28, 12);

  PreSendTarget target(
    String peer, {
    int? freeBytes = 100000000,
    int weight = 1,
    String? guestToken,
    String? guestIdentity,
  }) =>
      PreSendTarget(
        peerId: peer,
        sessionId: 'session-$peer',
        name: 'جهاز $peer',
        freeBytes: freeBytes,
        trusted: true,
        weight: weight,
        guestToken: guestToken,
        guestIdentity: guestIdentity,
      );

  TransferMemory seededMemory() => TransferMemory(events: [
        for (var i = 0; i < 3; i++)
          TransferEvent(
            peerId: 'peer-a',
            kind: TransferKind.documents,
            bytes: 1000,
            at: now.subtract(Duration(hours: i)),
          ),
      ]);

  group('happy path wires all eight units', () {
    test(
        'preview+assistant+compression+memory+dispatch+metrics, '
        'memory recorded once on completion', () {
      final memory = seededMemory();
      final coordinator =
          PreSendCoordinator(memory: memory, clock: () => now);

      // Live metrics measured before sending feed ETA + forecast.
      coordinator.recordMetricsSample(
          speedMBps: 10, at: now.subtract(const Duration(seconds: 5)));

      final plan = coordinator.prepare(
        selection: const [
          PreSendFile(
              name: 'report.txt', bytes: 200000, pinned: true),
          PreSendFile(
              name: 'copy-a.txt', bytes: 5000, contentHash: 'h1'),
          PreSendFile(
              name: 'copy-b.txt', bytes: 5000, contentHash: 'h1'),
          PreSendFile(name: 'skip.txt', bytes: 9999, excluded: true),
        ],
        targets: [target('peer-a'), target('peer-b', weight: 3)],
        measuredCandidates: const [
          MeasuredCompressionCandidate(
            itemName: 'report.txt',
            codecId: 'gzip',
            level: 6,
            outputBytes: 50000,
            compressionMs: 120,
            lossless: true,
            verifiedRoundTrip: true,
          ),
        ],
      );

      expect(plan.canSend, isTrue);
      expect(coordinator.phase, PreSendPhase.ready);
      // Assistant: pinned first, exact-duplicate copy last, excluded out.
      expect(plan.orderedFileNames.first, 'report.txt');
      expect(plan.orderedFileNames.last, 'copy-b.txt');
      expect(plan.orderedFileNames, isNot(contains('skip.txt')));
      expect(plan.assistant.duplicates, hasLength(1));
      // Compression: only the measured winner shrinks effective bytes.
      expect(plan.compression.unmeasuredCount, 0);
      for (final t in plan.targets) {
        expect(t.preview.totalBytes, 210000);
        expect(t.preview.effectiveBytes, 60000);
        expect(t.preview.savedBytes, 150000);
        // ETA from measured 10 MB/s = 80 Mbit/s.
        expect(t.preview.etaSeconds, closeTo(60000 * 8 / 80000000, 1e-9));
      }
      // Memory suggestion annotates peer-a only.
      expect(plan.suggestions.first.peerId, 'peer-a');
      expect(plan.targets.first.memorySuggestion, isNotNull);
      expect(plan.targets.last.memorySuggestion, isNull);

      final started =
          coordinator.start(confirmedFingerprint: plan.fingerprint);
      expect(started.started, isTrue);
      expect(coordinator.phase, PreSendPhase.dispatching);
      // Dispatch: full channel budget split, heavier peer gets more.
      final alloc = started.channelAllocation;
      expect(alloc.values.fold<int>(0, (a, b) => a + b), 20);
      expect(alloc['peer-b']!, greaterThan(alloc['peer-a']!));

      // Metrics sample defaults to aggregate dispatch progress.
      coordinator.recordProgress('peer-a', sentBytes: 30000);
      final snapshot = coordinator.recordMetricsSample(
          speedMBps: 8, at: now.add(const Duration(seconds: 5)));
      expect(snapshot.sampleCount, 2);
      expect(snapshot.etaSeconds, isNotNull);

      final before = memory.eventCount;
      coordinator.recordProgress('peer-a', sentBytes: 60000);
      expect(coordinator.phase, PreSendPhase.dispatching);
      coordinator.recordProgress('peer-b', sentBytes: 60000);
      expect(coordinator.phase, PreSendPhase.completed);
      // One memory event per completed non-guest target, exactly once.
      expect(memory.eventCount, before + 2);
      expect(
        memory.events.last.kind,
        TransferKind.documents,
      );
    });

    test('fingerprint mismatch fails closed, nothing dispatched', () {
      final coordinator = PreSendCoordinator(clock: () => now);
      final plan = coordinator.prepare(
        selection: const [PreSendFile(name: 'a.txt', bytes: 1000)],
        targets: [target('peer-a')],
      );
      final result =
          coordinator.start(confirmedFingerprint: 'deadbeef');
      expect(result.started, isFalse);
      expect(coordinator.phase, PreSendPhase.ready);
      expect(coordinator.state.dispatchStatuses, isEmpty);
      // Correct confirmation still works afterwards.
      expect(
          coordinator
              .start(confirmedFingerprint: plan.fingerprint)
              .started,
          isTrue);
    });

    test('one target without free space blocks the whole send', () {
      final coordinator = PreSendCoordinator(clock: () => now);
      final plan = coordinator.prepare(
        selection: const [PreSendFile(name: 'a.txt', bytes: 5000)],
        targets: [target('peer-a'), target('peer-b', freeBytes: 100)],
      );
      expect(plan.targets.first.preview.canSend, isTrue);
      expect(plan.canSend, isFalse);
      expect(coordinator.phase, PreSendPhase.blocked);
      final result =
          coordinator.start(confirmedFingerprint: plan.fingerprint);
      expect(result.started, isFalse);
      expect(coordinator.state.dispatchStatuses, isEmpty);
    });

    test('duplicate peer/session bindings are blockers', () {
      final coordinator = PreSendCoordinator(clock: () => now);
      final plan = coordinator.prepare(
        selection: const [PreSendFile(name: 'a.txt', bytes: 1000)],
        targets: [
          target('peer-a'),
          const PreSendTarget(
              peerId: 'peer-a',
              sessionId: 'session-peer-a',
              name: 'مكرر',
              freeBytes: 100000),
        ],
      );
      expect(plan.canSend, isFalse);
      expect(plan.blockersAr, isNotEmpty);
    });

    test('per-peer pause reallocates channels, others unaffected', () {
      final coordinator = PreSendCoordinator(clock: () => now);
      final plan = coordinator.prepare(
        selection: const [PreSendFile(name: 'a.txt', bytes: 9000)],
        targets: [target('peer-a'), target('peer-b')],
      );
      coordinator.start(confirmedFingerprint: plan.fingerprint);
      coordinator.pausePeer('peer-a');
      expect(coordinator.statusOf('peer-a').state,
          DispatchJobState.paused);
      expect(coordinator.statusOf('peer-b').allocatedChannels, 20);
      expect(coordinator.resumePeer('peer-a'), isTrue);
      coordinator.failPeer('peer-a', 'انقطع الاتصال');
      expect(coordinator.statusOf('peer-b').state,
          DispatchJobState.active);
      coordinator.retryPeer('peer-a');
      expect(coordinator.statusOf('peer-a').state,
          DispatchJobState.active);
    });

    test('fully-on-receiver target needs no dispatch job', () {
      final memory = TransferMemory();
      final coordinator =
          PreSendCoordinator(memory: memory, clock: () => now);
      final plan = coordinator.prepare(
        selection: const [
          PreSendFile(
              name: 'a.txt', bytes: 4000, receiverHasBytes: 4000),
        ],
        targets: [target('peer-a')],
      );
      expect(plan.targets.single.preview.effectiveBytes, 0);
      final result =
          coordinator.start(confirmedFingerprint: plan.fingerprint);
      expect(result.started, isTrue);
      expect(coordinator.phase, PreSendPhase.completed);
      expect(coordinator.state.dispatchStatuses, isEmpty);
      // Nothing moved, so nothing is learned.
      expect(memory.eventCount, 0);
    });
  });

  group('compression honesty', () {
    test('unmeasured items recommend trials and promise no saving', () {
      final coordinator = PreSendCoordinator(clock: () => now);
      final plan = coordinator.prepare(
        selection: const [
          PreSendFile(name: 'big.txt', bytes: 200000),
          PreSendFile(name: 'photo.jpg', bytes: 200000),
        ],
        targets: [target('peer-a')],
      );
      expect(plan.compression.unmeasuredCount, 1);
      expect(plan.compressionTrials.map((t) => t.itemName),
          contains('big.txt'));
      expect(plan.compressionTrials.map((t) => t.itemName),
          isNot(contains('photo.jpg')));
      expect(plan.targets.single.preview.effectiveBytes, 400000);
      expect(plan.targets.single.preview.savedBytes, 0);
    });

    test('unverified candidate never shrinks the preview', () {
      final coordinator = PreSendCoordinator(clock: () => now);
      final plan = coordinator.prepare(
        selection: const [PreSendFile(name: 'big.txt', bytes: 200000)],
        targets: [target('peer-a')],
        measuredCandidates: const [
          MeasuredCompressionCandidate(
            itemName: 'big.txt',
            codecId: 'gzip',
            level: 6,
            outputBytes: 1000,
            compressionMs: 10,
            lossless: true,
            verifiedRoundTrip: false,
          ),
        ],
      );
      expect(plan.targets.single.preview.effectiveBytes, 200000);
    });
  });

  group('guest session', () {

    test('preview consumes no quota; start consumes once; '
        'guest never recorded in memory', () {
      final memory = TransferMemory();
      final auth = GuestSessionAuthority(clock: () => now);
      final grant = auth.issue(
        peerIdentity: 'guest-1',
        permissions: const {GuestPermission.receiveFromHost},
        maxFiles: 5,
        maxBytes: 1000000,
      );
      final coordinator = PreSendCoordinator(
          memory: memory, guestAuthority: auth, clock: () => now);
      PreSendPlan prepare() => coordinator.prepare(
            selection: const [
              PreSendFile(name: 'a.txt', bytes: 3000),
              PreSendFile(name: 'b.txt', bytes: 2000),
            ],
            targets: [
              target('guest-peer',
                  guestToken: grant.token, guestIdentity: 'guest-1'),
            ],
          );
      final plan = prepare();
      prepare(); // re-preview must not spend quota
      expect(plan.canSend, isTrue);
      expect(auth.status!.remainingFiles, 5);
      expect(auth.status!.remainingBytes, 1000000);

      final fresh = prepare();
      expect(
          coordinator
              .start(confirmedFingerprint: fresh.fingerprint)
              .started,
          isTrue);
      expect(auth.status!.remainingFiles, 3);
      expect(auth.status!.remainingBytes, 1000000 - 5000);

      coordinator.recordProgress('guest-peer', sentBytes: 5000);
      expect(coordinator.phase, PreSendPhase.completed);
      expect(memory.eventCount, 0);
    });

    test('over-quota guest plan is blocked and quota untouched', () {
      final auth = GuestSessionAuthority(clock: () => now);
      final grant = auth.issue(
        peerIdentity: 'guest-1',
        permissions: const {GuestPermission.receiveFromHost},
        maxFiles: 5,
        maxBytes: 1000,
      );
      final coordinator =
          PreSendCoordinator(guestAuthority: auth, clock: () => now);
      final plan = coordinator.prepare(
        selection: const [PreSendFile(name: 'a.txt', bytes: 5000)],
        targets: [
          target('guest-peer',
              guestToken: grant.token, guestIdentity: 'guest-1'),
        ],
      );
      expect(plan.canSend, isFalse);
      expect(
          coordinator
              .start(confirmedFingerprint: plan.fingerprint)
              .started,
          isFalse);
      expect(auth.status!.remainingBytes, 1000);
      expect(coordinator.state.dispatchStatuses, isEmpty);
    });

    test('guest without receive permission is blocked', () {
      final auth = GuestSessionAuthority(clock: () => now);
      final grant = auth.issue(
        peerIdentity: 'guest-1',
        permissions: const {GuestPermission.sendToHost},
      );
      final coordinator =
          PreSendCoordinator(guestAuthority: auth, clock: () => now);
      final plan = coordinator.prepare(
        selection: const [PreSendFile(name: 'a.txt', bytes: 100)],
        targets: [
          target('guest-peer',
              guestToken: grant.token, guestIdentity: 'guest-1'),
        ],
      );
      expect(plan.canSend, isFalse);
      expect(plan.targets.single.blockersAr, isNotEmpty);
    });
  });

  group('smart schedule', () {
    const policy = SmartSchedulePolicy(
      requireCharging: true,
      nightWindow: NightWindow(startHour: 23, endHour: 6),
    );

    DeviceSnapshot at(int hour) => DeviceSnapshot(
          now: DateTime(2026, 12, 28, hour),
          isCharging: true,
          batteryPercent: 90,
        );

    test('deferred confirmed send starts on tick inside the window',
        () {
      final coordinator =
          PreSendCoordinator(schedulePolicy: policy, clock: () => now);
      final plan = coordinator.prepare(
        selection: const [PreSendFile(name: 'a.txt', bytes: 1000)],
        targets: [target('peer-a')],
        device: at(12),
      );
      expect(plan.canSend, isTrue);
      expect(plan.isDeferred, isTrue);
      expect(coordinator.phase, PreSendPhase.deferred);

      final result =
          coordinator.start(confirmedFingerprint: plan.fingerprint);
      expect(result.started, isFalse);
      expect(result.phase, PreSendPhase.deferred);
      expect(coordinator.state.queuedJobIds, ['pre-send']);
      expect(coordinator.state.dispatchStatuses, isEmpty);

      expect(coordinator.tick(at(13)).started, isFalse);
      expect(coordinator.phase, PreSendPhase.deferred);

      final started = coordinator.tick(at(23));
      expect(started.started, isTrue);
      expect(coordinator.phase, PreSendPhase.dispatching);
      expect(coordinator.state.queuedJobIds, isEmpty);
    });

    test('policy without device readings fails closed', () {
      final coordinator =
          PreSendCoordinator(schedulePolicy: policy, clock: () => now);
      final plan = coordinator.prepare(
        selection: const [PreSendFile(name: 'a.txt', bytes: 1000)],
        targets: [target('peer-a')],
      );
      expect(plan.canSend, isFalse);
      expect(coordinator.phase, PreSendPhase.blocked);
    });

    test('measured thermal pressure pauses dispatch; recovery resumes',
        () {
      final coordinator = PreSendCoordinator(
        schedulePolicy: const SmartSchedulePolicy(requireCharging: false),
        clock: () => now,
      );
      final plan = coordinator.prepare(
        selection: const [PreSendFile(name: 'a.txt', bytes: 9000)],
        targets: [target('peer-a')],
        device: DeviceSnapshot(
            now: now, isCharging: true, batteryPercent: 90),
      );
      coordinator.start(confirmedFingerprint: plan.fingerprint);
      expect(coordinator.phase, PreSendPhase.dispatching);

      final snapshot = coordinator.recordMetricsSample(
        speedMBps: 2,
        thermalPressure: 0.9,
        batteryPercent: 90,
        isCharging: true,
        at: now.add(const Duration(seconds: 10)),
      );
      expect(snapshot.reason, SlowdownReason.thermal);
      expect(coordinator.phase, PreSendPhase.paused);
      expect(coordinator.resumePeer('peer-a'), isFalse);

      coordinator.tick(
        DeviceSnapshot(
          now: now.add(const Duration(minutes: 5)),
          isCharging: true,
          batteryPercent: 90,
          thermalPressure: 0.2,
        ),
        resumeWhenAllowed: true,
      );
      expect(coordinator.phase, PreSendPhase.dispatching);
    });
  });

  group('assistant + memory edges', () {
    test('high interruption risk surfaces in the plan', () {
      final coordinator = PreSendCoordinator(clock: () => now);
      final plan = coordinator.prepare(
        selection: const [PreSendFile(name: 'a.txt', bytes: 1000)],
        targets: [target('peer-a')],
        link: const LinkConditions(
          rssiDbm: -85,
          lossRate: 0.1,
          rttMs: 400,
          batteryPercent: 10,
          charging: false,
          thermalLevel: 0.9,
        ),
      );
      expect(plan.assistant.forecast.level, RiskLevel.high);
      expect(plan.notesAr, isNotEmpty);
    });

    test('disabled memory suggests and records nothing', () {
      final memory = seededMemory()..enabled = false;
      final coordinator =
          PreSendCoordinator(memory: memory, clock: () => now);
      final plan = coordinator.prepare(
        selection: const [PreSendFile(name: 'a.txt', bytes: 1000)],
        targets: [target('peer-a')],
      );
      expect(plan.suggestions, isEmpty);
      coordinator.start(confirmedFingerprint: plan.fingerprint);
      final before = memory.eventCount;
      coordinator.recordProgress('peer-a', sentBytes: 1000);
      expect(coordinator.phase, PreSendPhase.completed);
      expect(memory.eventCount, before);
    });

    test('empty selection and no targets are blocked', () {
      final coordinator = PreSendCoordinator(clock: () => now);
      final plan = coordinator.prepare(selection: const [], targets: const []);
      expect(plan.canSend, isFalse);
      expect(coordinator.phase, PreSendPhase.blocked);
    });
  });
}