import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:turbodrop/engine/data_guard_coordinator.dart';
import 'package:turbodrop/engine/zero_data_guard.dart';

NetworkPathSnapshot _path({
  TransportInterfaceKind kind = TransportInterfaceKind.wifi,
  bool bound = true,
}) =>
    NetworkPathSnapshot(
      kind: kind,
      interfaceName: kind == TransportInterfaceKind.cellular ? 'rmnet0' : 'wlan0',
      localAddress: '192.168.1.10',
      boundToInterface: bound,
      isMetered: false,
      at: DateTime(2026, 12, 28, 21),
    );

void main() {
  test('T1 guard allows bound local path, stops on mobile-data switch', () {
    final guard = DataGuardCoordinator();
    final start = guard.begin(
      sessionId: 's1',
      peerAddress: '192.168.1.20',
      path: _path(),
    );
    expect(start.allowed, isTrue);
    expect(guard.mayStartNextFile, isTrue);

    final switched =
        guard.onPathChange(_path(kind: TransportInterfaceKind.cellular));
    expect(switched.allowed, isFalse);
    expect(guard.stopped, isTrue);
    expect(guard.mayStartNextFile, isFalse);
  });

  test('T1 guard refuses unbound or missing path before any byte', () {
    expect(
      DataGuardCoordinator()
          .begin(sessionId: 's', peerAddress: '192.168.1.20', path: _path(bound: false))
          .allowed,
      isFalse,
    );
    expect(
      DataGuardCoordinator()
          .begin(sessionId: 's', peerAddress: '192.168.1.20', path: null)
          .allowed,
      isFalse,
    );
  });

  test('T5/T6 FileProvider and permissions stay narrowed', () {
    final paths =
        File('android/app/src/main/res/xml/file_paths.xml').readAsStringSync();
    expect(paths, isNot(contains('root-path')));
    final manifest =
        File('android/app/src/main/AndroidManifest.xml').readAsStringSync();
    expect(manifest, contains('ACCESS_FINE_LOCATION" android:maxSdkVersion="32"'));
    expect(manifest, contains('neverForLocation'));
  });

  test('T1/T2 wiring present in controller and native layer', () {
    final controller =
        File('lib/state/app_controller.dart').readAsStringSync();
    expect(controller, contains('DataGuardCoordinator dataGuard'));
    expect(controller, contains('_guardBegin(feedSessionId, peer.ip)'));
    expect(controller, contains('releaseNetworkBinding()'));
    final native = File(
      'android/app/src/main/kotlin/com/turbodrop/turbodrop/MainActivity.kt',
    ).readAsStringSync();
    expect(native, contains('private fun releaseNetworkBinding()'));
    expect(native, contains('override fun onLost'));
  });
}
