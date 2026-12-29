import 'package:flutter_test/flutter_test.dart';
import 'package:turbodrop/engine/zero_data_guard.dart';

NetworkPathSnapshot path({
  TransportInterfaceKind kind = TransportInterfaceKind.wifi,
  String iface = 'wlan0',
  String local = '192.168.1.10',
  bool bound = true,
  bool? metered = false,
  DateTime? at,
}) =>
    NetworkPathSnapshot(
      kind: kind,
      interfaceName: iface,
      localAddress: local,
      boundToInterface: bound,
      isMetered: metered,
      at: at ?? DateTime(2026, 12, 28, 10),
    );

ZeroDataGuard started() {
  final guard = ZeroDataGuard();
  final d = guard.begin(
    sessionId: 's1',
    peerAddress: '192.168.1.20',
    path: path(),
  );
  expect(d.allowed, isTrue);
  return guard;
}

void main() {
  test('starts only on a bound local path to a local peer', () {
    expect(started().running, isTrue);
  });

  test('refuses cellular, vpn and unknown paths at start', () {
    for (final kind in [
      TransportInterfaceKind.cellular,
      TransportInterfaceKind.vpn,
      TransportInterfaceKind.unknown,
    ]) {
      final guard = ZeroDataGuard();
      final d = guard.begin(
        sessionId: 's',
        peerAddress: '192.168.1.20',
        path: path(kind: kind, iface: 'rmnet0'),
      );
      expect(d.allowed, isFalse, reason: '$kind');
      expect(guard.running, isFalse);
    }
  });

  test('refuses unbound sockets, metered paths and public peers', () {
    for (final p in [path(bound: false), path(metered: true)]) {
      final d = ZeroDataGuard().begin(
        sessionId: 's',
        peerAddress: '192.168.1.20',
        path: p,
      );
      expect(d.allowed, isFalse);
    }
    final d = ZeroDataGuard().begin(
      sessionId: 's',
      peerAddress: '8.8.8.8',
      path: path(),
    );
    expect(d.code, 'non_local_address');
  });

  test('losing the local path stops immediately and latches', () {
    final guard = started();
    expect(guard.onPathChange(null).code, 'local_path_lost');
    expect(guard.stopped, isTrue);
    // Even a healthy path afterwards cannot silently resume.
    expect(guard.onPathChange(path()).allowed, isFalse);
    expect(guard.recordBytes(localBytesDelta: 1).allowed, isFalse);
  });

  test('reroute to cellular or another interface stops', () {
    final g1 = started();
    expect(
      g1
          .onPathChange(
              path(kind: TransportInterfaceKind.cellular, iface: 'rmnet0'))
          .code,
      'cellular_path',
    );
    final g2 = started();
    expect(g2.onPathChange(path(iface: 'wlan1')).code, 'interface_changed');
  });

  test('stale path confirmation stops as a precaution', () {
    final guard = started();
    final later = DateTime(2026, 12, 28, 10, 0, 16);
    expect(guard.checkFresh(later).code, 'path_stale');
    expect(guard.stopped, isTrue);
  });

  test('zero data is proven only by a measured zero counter', () {
    final guard = started();
    guard.recordBytes(localBytesDelta: 1000000);
    expect(guard.proof().zeroDataProven, isFalse,
        reason: 'unmeasured is not zero');
    guard.recordBytes(localBytesDelta: 500, cellularBytesDelta: 0);
    expect(guard.proof().zeroDataProven, isTrue);
    expect(guard.proof().localBytes, 1000500);
  });

  test('any measured cellular byte stops and voids the proof', () {
    final guard = started();
    guard.recordBytes(localBytesDelta: 10, cellularBytesDelta: 0);
    final d = guard.recordBytes(localBytesDelta: 10, cellularBytesDelta: 1);
    expect(d.code, 'cellular_bytes_detected');
    expect(guard.proof().zeroDataProven, isFalse);
    expect(guard.proof().cellularBytes, 1);
  });

  test('hotspot and wifi-direct bound paths are allowed', () {
    for (final kind in [
      TransportInterfaceKind.hotspot,
      TransportInterfaceKind.wifiDirect,
      TransportInterfaceKind.ethernet,
    ]) {
      final d = ZeroDataGuard().begin(
        sessionId: 's',
        peerAddress: '192.168.43.5',
        path: path(kind: kind, iface: 'ap0', local: '192.168.43.1'),
      );
      expect(d.allowed, isTrue, reason: '$kind');
    }
  });

  test('fresh healthy path updates keep the session running', () {
    final guard = started();
    final t = DateTime(2026, 12, 28, 10, 0, 5);
    expect(guard.onPathChange(path(at: t)).allowed, isTrue);
    expect(guard.checkFresh(t).allowed, isTrue);
    guard.end();
    expect(guard.running, isFalse);
  });
}