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
    // Installed-app transfer only enumerates launcher-visible apps; never
    // request global package visibility.
    expect(xml, isNot(contains('android.permission.QUERY_ALL_PACKAGES')));
    expect(xml, contains('android.intent.action.MAIN'));
    expect(xml, contains('android.intent.category.LAUNCHER'));
    // flutter_secure_storage uses Keystore-wrapped encrypted preferences;
    // Android backup must not copy ciphertext without its device-bound key.
    expect(xml, contains('android:allowBackup="false"'));
    // TD-002: platform-stack cleartext is denied app-wide; the Dart LAN
    // engine's raw sockets are governed by TD-001, not by this flag.
    expect(xml, contains('android:usesCleartextTraffic="false"'));
    expect(xml, isNot(contains('android:usesCleartextTraffic="true"')));
    expect(
      xml,
      contains('android:networkSecurityConfig="@xml/network_security_config"'),
    );
    final nsc = File(
      'android/app/src/main/res/xml/network_security_config.xml',
    ).readAsStringSync();
    expect(nsc, contains('cleartextTrafficPermitted="false"'));
    expect(nsc, isNot(contains('cleartextTrafficPermitted="true"')));

    // FileProvider must never expose the device filesystem root or broad
    // shared external storage. User-selected files are staged into app cache.
    final providerPaths = File(
      'android/app/src/main/res/xml/file_paths.xml',
    ).readAsStringSync();
    expect(providerPaths, contains('<cache-path'));
    expect(providerPaths, contains('<files-path'));
    expect(providerPaths, contains('<external-files-path'));
    expect(providerPaths, isNot(contains('<external-path')));
    expect(providerPaths, isNot(contains('<root-path')));
    final activity = File(
      'android/app/src/main/kotlin/com/turbodrop/turbodrop/MainActivity.kt',
    ).readAsStringSync();
    expect(activity, contains('private fun providerUriFor(source: File)'));
    expect(activity, contains('providerUriFor(file)'));
  });
}
