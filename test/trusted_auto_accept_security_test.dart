import 'package:flutter_test/flutter_test.dart';
import 'package:turbodrop/state/app_controller.dart';

void main() {
  test('trusted auto-accept defaults to disabled', () {
    final controller = AppController(autoStartServer: false);
    addTearDown(controller.dispose);

    expect(controller.trustedAutoAccept, isFalse);
  });

  test('trusted auto-accept cannot be enabled before trusted identity exists', () {
    final controller = AppController(autoStartServer: false);
    addTearDown(controller.dispose);

    controller.setTrustedAutoAccept(true);

    expect(controller.trustedAutoAccept, isFalse);
  });
}
