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

  // TD-005: every declared permission is bound to a named feature.
  // Adding or removing a permission without updating this audit map
  // (and the defect register) fails CI, so the manifest can never
  // silently grow a new high-risk declaration.
  test('every manifest permission maps to a justified feature', () {
    const audit = <String, String>{
      'INTERNET': 'LAN transfer sockets and discovery',
      'FOREGROUND_SERVICE': 'user-visible background transfer service',
      'FOREGROUND_SERVICE_DATA_SYNC': 'dataSync foreground service type',
      'POST_NOTIFICATIONS': 'foreground transfer notification',
      'ACCESS_WIFI_STATE': 'Wi-Fi/hotspot state for LAN routing',
      'CHANGE_WIFI_STATE': 'Wi-Fi Direct / local-only hotspot setup',
      'ACCESS_NETWORK_STATE': 'network binding and zero-data guard',
      'CHANGE_NETWORK_STATE': 'bind process to the LAN network',
      'CHANGE_WIFI_MULTICAST_STATE': 'multicast discovery radar lock',
      'NEARBY_WIFI_DEVICES': 'nearby Wi-Fi peer discovery, neverForLocation',
      'ACCESS_FINE_LOCATION': 'pre-Android-13 Wi-Fi scan, capped at SDK 32',
      'ACCESS_COARSE_LOCATION': 'pre-Android-13 Wi-Fi scan, capped at SDK 32',
      'CAMERA': 'built-in QR pairing scanner',
      'BLUETOOTH': 'legacy Bluetooth APK invite, capped at SDK 30',
      'BLUETOOTH_ADMIN': 'legacy Bluetooth discovery, capped at SDK 30',
      'BLUETOOTH_CONNECT': 'Bluetooth APK invite send',
      'BLUETOOTH_SCAN': 'Bluetooth peer scan, neverForLocation',
      'READ_MEDIA_IMAGES': 'gallery image picker / phone clone',
      'READ_MEDIA_VIDEO': 'gallery video picker / phone clone',
      'READ_MEDIA_AUDIO': 'audio picker / phone clone',
      'READ_EXTERNAL_STORAGE': 'legacy file browser, capped at SDK 32',
      'WRITE_EXTERNAL_STORAGE': 'legacy receive folder, capped at SDK 29',
      'MANAGE_EXTERNAL_STORAGE':
          'opt-in full-device file browser via all-files-access settings',
      'READ_CONTACTS': 'read-only vCard contact export',
      'REQUEST_INSTALL_PACKAGES': 'explicit user-confirmed APK install',
      'USE_BIOMETRIC': 'vault biometric unlock prompt',
    };
    final xml = File('android/app/src/main/AndroidManifest.xml')
        .readAsStringSync();
    final declared = RegExp(
      r'<uses-permission\s+android:name="android\.permission\.([A-Z_]+)"',
    ).allMatches(xml).map((m) => m.group(1)!).toList();

    expect(declared.toSet(), hasLength(declared.length),
        reason: 'duplicate permission declarations');
    expect(
      declared.toSet(),
      audit.keys.toSet(),
      reason:
          'manifest permissions changed; audit each one against a feature '
          'in this map and docs/DEFECT_REGISTER.md TD-005 before merging',
    );
    for (final entry in audit.entries) {
      expect(entry.value.trim(), isNotEmpty, reason: entry.key);
    }

    // High-risk permissions that must never return.
    for (final banned in [
      'WRITE_CONTACTS',
      'QUERY_ALL_PACKAGES',
      'READ_SMS',
      'SEND_SMS',
      'CALL_PHONE',
      'RECORD_AUDIO',
      'READ_CALL_LOG',
      'WRITE_SETTINGS',
      'SYSTEM_ALERT_WINDOW',
      'ACCESS_BACKGROUND_LOCATION',
    ]) {
      expect(declared, isNot(contains(banned)), reason: banned);
    }

    // Legacy/location permissions stay SDK-capped and location-free
    // where the platform allows it.
    String declarationOf(String permission) {
      final match = RegExp(
        '<uses-permission[^>]*android\\.permission\\.$permission"[^>]*/>',
      ).firstMatch(xml);
      expect(match, isNotNull, reason: permission);
      return match!.group(0)!;
    }

    expect(declarationOf('ACCESS_FINE_LOCATION'),
        contains('android:maxSdkVersion="32"'));
    expect(declarationOf('ACCESS_COARSE_LOCATION'),
        contains('android:maxSdkVersion="32"'));
    expect(declarationOf('BLUETOOTH'), contains('android:maxSdkVersion="30"'));
    expect(declarationOf('BLUETOOTH_ADMIN'),
        contains('android:maxSdkVersion="30"'));
    expect(declarationOf('READ_EXTERNAL_STORAGE'),
        contains('android:maxSdkVersion="32"'));
    expect(declarationOf('WRITE_EXTERNAL_STORAGE'),
        contains('android:maxSdkVersion="29"'));
    expect(declarationOf('NEARBY_WIFI_DEVICES'),
        contains('neverForLocation'));
    expect(declarationOf('BLUETOOTH_SCAN'), contains('neverForLocation'));

    // Runtime-requested permissions have a native request/check path;
    // a declaration with no code path is a removal candidate.
    final activity = File(
      'android/app/src/main/kotlin/com/turbodrop/turbodrop/MainActivity.kt',
    ).readAsStringSync();
    for (final permission in [
      'CAMERA',
      'ACCESS_FINE_LOCATION',
      'NEARBY_WIFI_DEVICES',
      'BLUETOOTH_CONNECT',
      'BLUETOOTH_SCAN',
      'READ_CONTACTS',
      'READ_MEDIA_IMAGES',
      'READ_MEDIA_VIDEO',
      'READ_MEDIA_AUDIO',
    ]) {
      expect(activity, contains('Manifest.permission.$permission'),
          reason: permission);
    }
  });
}
