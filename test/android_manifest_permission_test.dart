import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test('Android manifest does not request unused WRITE_CONTACTS', () {
    final manifest = File('android/app/src/main/AndroidManifest.xml');
    expect(manifest.existsSync(), isTrue);

    final xml = manifest.readAsStringSync();
    expect(
      xml,
      isNot(contains('android.permission.WRITE_CONTACTS')),
    );
    // Contact export is a read-only vCard operation and still needs this.
    expect(xml, contains('android.permission.READ_CONTACTS'));
    expect(xml, isNot(contains('requestLegacyExternalStorage')));
    // flutter_secure_storage uses Keystore-wrapped encrypted preferences;
    // Android backup must not copy ciphertext without its device-bound key.
    expect(xml, contains('android:allowBackup="false"'));
  });
}
