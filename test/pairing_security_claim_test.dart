import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test('QR bearer-ticket flow does not claim mutual authentication', () {
    final source = File('lib/state/app_controller.dart').readAsStringSync();

    expect(source, isNot(contains('Authenticated & sent')));
    expect(source, isNot(contains('Authenticated & received')));
    expect(source, isNot(contains('Authenticated & paired with')));
    expect(source, isNot(contains('تمت المصادقة وإرسال')));
    expect(source, isNot(contains('تمت المصادقة واستقبال')));
    expect(source, isNot(contains('تمت المصادقة والاقتران')));
    expect(source, contains('Verifying the QR ticket'));
  });
}
