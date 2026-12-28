import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:turbodrop/engine/foreground_transfer_state.dart';
import 'package:turbodrop/engine/foreground_transfer_state_io.dart';

ForegroundTransferState state({
  ForegroundTransferPhase phase = ForegroundTransferPhase.active,
  int verifiedBytes = 40,
  DateTime? updatedAt,
}) =>
    ForegroundTransferState(
      sessionId: 'sess-1',
      peerFingerprint: 'peer-fp',
      totalBytes: 100,
      verifiedBytes: verifiedBytes,
      phase: phase,
      updatedAt: updatedAt ?? DateTime.utc(2026, 12, 28, 12),
    );

void main() {
  // TD-009: contract constants match the native service declaration.
  test('contract matches Android service and manifest declaration', () {
    final kotlin = File(
      'android/app/src/main/kotlin/com/turbodrop/turbodrop/'
      'TransferForegroundService.kt',
    ).readAsStringSync();
    final manifest =
        File('android/app/src/main/AndroidManifest.xml').readAsStringSync();

    expect(ForegroundServiceContract.androidServiceType, 'dataSync');
    expect(manifest, contains('android:foregroundServiceType="dataSync"'));
    expect(manifest, contains('android:name=".TransferForegroundService"'));
    // The service is not exported to other apps.
    final serviceBlock = RegExp(
      r'<service[^>]*TransferForegroundService[^>]*/>',
    ).firstMatch(manifest)!.group(0)!;
    expect(serviceBlock, contains('android:exported="false"'));

    expect(kotlin, contains(ForegroundServiceContract.androidStartMode));
    expect(kotlin, isNot(contains('START_STICKY')));
    expect(kotlin, isNot(contains('START_REDELIVER_INTENT')));
    // Android 15+ timeout and destruction both remove the notification.
    expect(kotlin, contains('override fun onTimeout'));
    expect(kotlin, contains('STOP_FOREGROUND_REMOVE'));
    expect(ForegroundServiceContract.serviceMayRestartAlone, isFalse);
    expect(
      ForegroundServiceContract.resumeRequiresPeerReauthentication,
      isTrue,
    );
  });

  test('progress is monotonic and completion needs every byte verified', () {
    final active = state();
    expect(active.recordVerifiedBytes(40).verifiedBytes, 40);
    expect(active.recordVerifiedBytes(100).complete().phase,
        ForegroundTransferPhase.completed);
    expect(() => active.recordVerifiedBytes(39), throwsArgumentError);
    expect(() => active.recordVerifiedBytes(101), throwsArgumentError);
    expect(() => active.complete(), throwsStateError);
    final interrupted =
        active.interrupt(ForegroundTransferPhase.interruptedTimeout);
    expect(() => interrupted.recordVerifiedBytes(50), throwsStateError);
    // Terminal states ignore late lifecycle callbacks.
    final done = state(verifiedBytes: 100).complete();
    expect(
      done.interrupt(ForegroundTransferPhase.interruptedTaskRemoved).phase,
      ForegroundTransferPhase.completed,
    );
  });

  test('recovery policy: interrupted/active resume only after re-auth', () {
    final now = DateTime.utc(2026, 12, 28, 13);
    for (final phase in [
      ForegroundTransferPhase.active, // found at launch = process death
      ForegroundTransferPhase.interruptedTimeout,
      ForegroundTransferPhase.interruptedTaskRemoved,
      ForegroundTransferPhase.interruptedProcessDeath,
    ]) {
      final decision = decideForegroundRecovery(state(phase: phase), now: now);
      expect(decision.resumable, isTrue, reason: '$phase');
      expect(decision.requiresPeerReauthentication, isTrue, reason: '$phase');
      expect(decision.mayRestartServiceAlone, isFalse, reason: '$phase');
    }
    for (final phase in [
      ForegroundTransferPhase.completed,
      ForegroundTransferPhase.cancelled,
    ]) {
      final decision = decideForegroundRecovery(
        state(phase: phase, verifiedBytes: 100),
        now: now,
      );
      expect(decision.resumable, isFalse, reason: '$phase');
    }
    final expired = decideForegroundRecovery(
      state(updatedAt: DateTime.utc(2026, 12, 1)),
      now: now,
    );
    expect(expired.resumable, isFalse);
    expect(expired.reason, contains('expired'));
  });

  test('durable store round-trips atomically and fails closed on tamper',
      () async {
    final dir = await Directory.systemTemp.createTemp('td_fg_state');
    addTearDown(() async {
      if (await dir.exists()) await dir.delete(recursive: true);
    });
    final file = File('${dir.path}/nested/state.json');
    final store = ForegroundTransferStateStore(file: file);
    expect(await store.load(), isNull);

    final interrupted = state()
        .recordVerifiedBytes(64, now: DateTime.utc(2026, 12, 28, 12, 5))
        .interrupt(
          ForegroundTransferPhase.interruptedTimeout,
          now: DateTime.utc(2026, 12, 28, 12, 6),
        );
    await store.save(interrupted);
    // A fresh store over the same file models process restart.
    final restored = await ForegroundTransferStateStore(file: file).load();
    expect(restored, isNotNull);
    expect(restored!.sessionId, 'sess-1');
    expect(restored.peerFingerprint, 'peer-fp');
    expect(restored.verifiedBytes, 64);
    expect(restored.phase, ForegroundTransferPhase.interruptedTimeout);
    expect(restored.generation, interrupted.generation);
    expect(await File('${file.path}.tmp').exists(), isFalse);

    // Tampered durable state is rejected whole and left in place.
    final raw = await file.readAsString();
    await file.writeAsString(raw.replaceFirst('64', '99'), flush: true);
    await expectLater(store.load(), throwsFormatException);
    expect(await file.exists(), isTrue);

    await store.clear();
    expect(await store.load(), isNull);
  });
}
