import 'package:flutter_test/flutter_test.dart';
import 'package:turbodrop/engine/multi_device_dispatch.dart';

MultiDeviceDispatch threeDevices() {
  final dispatch = MultiDeviceDispatch();
  dispatch.addDevice(
    peerId: 'phone-A',
    sessionId: 'session-A',
    payload: DevicePayload(
        payloadId: 'photos-A', fileCount: 40, totalBytes: 4000),
  );
  dispatch.addDevice(
    peerId: 'tablet-B',
    sessionId: 'session-B',
    payload: DevicePayload(
        payloadId: 'game-B', fileCount: 3, totalBytes: 9000),
  );
  dispatch.addDevice(
    peerId: 'laptop-C',
    sessionId: 'session-C',
    payload: DevicePayload(
        payloadId: 'docs-C', fileCount: 12, totalBytes: 1200),
  );
  return dispatch;
}

void main() {
  test('different content per device stays bound to its own session', () {
    final dispatch = threeDevices();
    dispatch.startAll();
    // Content prepared for B must never be recorded against A.
    expect(
      () => dispatch.recordProgress('phone-A',
          sessionId: 'session-A', payloadId: 'game-B', sentBytes: 100),
      throwsStateError,
    );
    expect(
      () => dispatch.recordProgress('phone-A',
          sessionId: 'session-B', payloadId: 'photos-A', sentBytes: 100),
      throwsStateError,
    );
    dispatch.recordProgress('phone-A',
        sessionId: 'session-A', payloadId: 'photos-A', sentBytes: 1000);
    expect(dispatch.statusOf('phone-A').fraction, 0.25);
    expect(dispatch.statusOf('tablet-B').sentBytes, 0);
  });

  test('session reuse and duplicate unfinished jobs are rejected', () {
    final dispatch = threeDevices();
    expect(
      () => dispatch.addDevice(
        peerId: 'other',
        sessionId: 'session-A',
        payload:
            DevicePayload(payloadId: 'x', fileCount: 1, totalBytes: 10),
      ),
      throwsStateError,
    );
    expect(
      () => dispatch.addDevice(
        peerId: 'phone-A',
        sessionId: 'session-A2',
        payload:
            DevicePayload(payloadId: 'y', fileCount: 1, totalBytes: 10),
      ),
      throwsStateError,
    );
  });

  test('channels split fairly and priority weight speeds one device', () {
    final dispatch = MultiDeviceDispatch(channelBudget: 20);
    dispatch.addDevice(
      peerId: 'A',
      sessionId: 's-A',
      payload: DevicePayload(payloadId: 'a', fileCount: 1, totalBytes: 100),
      weight: 3,
    );
    dispatch.addDevice(
      peerId: 'B',
      sessionId: 's-B',
      payload: DevicePayload(payloadId: 'b', fileCount: 1, totalBytes: 100),
    );
    final allocation = dispatch.startAll();
    expect(allocation.values.fold(0, (s, v) => s + v), 20);
    expect(allocation['A']! > allocation['B']!, isTrue);
    expect(allocation['B']! >= 1, isTrue);
  });

  test('pause, cancel and fail affect only their own device', () {
    final dispatch = threeDevices();
    dispatch.startAll();
    dispatch.pause('phone-A');
    expect(dispatch.statusOf('phone-A').allocatedChannels, 0);
    expect(dispatch.statusOf('tablet-B').allocatedChannels, greaterThan(0));

    dispatch.fail('tablet-B', 'انقطع الاتصال');
    expect(dispatch.statusOf('tablet-B').state, DispatchJobState.failed);
    expect(dispatch.statusOf('laptop-C').state, DispatchJobState.active);
    // Freed channels go to the device still sending.
    expect(dispatch.statusOf('laptop-C').allocatedChannels, 20);

    dispatch.retry('tablet-B');
    expect(dispatch.statusOf('tablet-B').state, DispatchJobState.active);
    dispatch.resume('phone-A');
    dispatch.cancel('laptop-C');
    expect(dispatch.statusOf('laptop-C').state,
        DispatchJobState.cancelled);
    expect(dispatch.statusOf('phone-A').state, DispatchJobState.active);
  });

  test('completion is per device and progress cannot go backwards', () {
    final dispatch = threeDevices();
    dispatch.startAll();
    dispatch.recordProgress('laptop-C',
        sessionId: 'session-C', payloadId: 'docs-C', sentBytes: 1200);
    expect(dispatch.statusOf('laptop-C').state, DispatchJobState.done);
    expect(dispatch.allFinished, isFalse);
    dispatch.recordProgress('phone-A',
        sessionId: 'session-A', payloadId: 'photos-A', sentBytes: 500);
    expect(
      () => dispatch.recordProgress('phone-A',
          sessionId: 'session-A', payloadId: 'photos-A', sentBytes: 400),
      throwsArgumentError,
    );
    expect(
      () => dispatch.recordProgress('phone-A',
          sessionId: 'session-A', payloadId: 'photos-A', sentBytes: 99999),
      throwsArgumentError,
    );
  });

  test('more devices than channels: highest weights served first', () {
    final dispatch = MultiDeviceDispatch(channelBudget: 2);
    for (var i = 0; i < 4; i++) {
      dispatch.addDevice(
        peerId: 'dev-$i',
        sessionId: 's-$i',
        payload:
            DevicePayload(payloadId: 'p-$i', fileCount: 1, totalBytes: 10),
        weight: i + 1,
      );
    }
    final allocation = dispatch.startAll();
    expect(allocation.values.fold(0, (s, v) => s + v), 2);
    expect(allocation['dev-3'], 1);
    expect(allocation['dev-2'], 1);
    expect(allocation['dev-0'], 0);
  });

  test('invalid configuration and payloads are rejected', () {
    expect(() => MultiDeviceDispatch(channelBudget: 0),
        throwsArgumentError);
    expect(() => MultiDeviceDispatch(channelBudget: 21),
        throwsArgumentError);
    expect(
        () => DevicePayload(payloadId: '', fileCount: 1, totalBytes: 1),
        throwsArgumentError);
    expect(
        () => DevicePayload(payloadId: 'x', fileCount: 0, totalBytes: 1),
        throwsArgumentError);
  });
}