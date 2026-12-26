import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

class NativeCapabilities {
  const NativeCapabilities({
    required this.osName,
    required this.supportsBluetoothApkShare,
    required this.supportsSplitApkAndObb,
    required this.supportsWifiDirect5Ghz,
    required this.supportsWhatsAppLocalBackup,
    required this.supportsBiometricVault,
    required this.defaultDownloadFolder,
  });

  final String osName;
  final bool supportsBluetoothApkShare;
  final bool supportsSplitApkAndObb;
  final bool supportsWifiDirect5Ghz;
  final bool supportsWhatsAppLocalBackup;
  final bool supportsBiometricVault;
  final String defaultDownloadFolder;
}

/// Platform MethodChannel bridge connecting Flutter UI to:
/// - Android Kotlin (MainActivity.kt): Bluetooth APK invite, SAF folder picker,
///   Split APK/OBB discovery, Wi-Fi Direct 5GHz, WhatsApp local backup check.
/// - iOS Swift (AppDelegate.swift): FaceID/Biometrics, Bonjour/Multipeer info,
///   iOS Documents folder & graceful capability flags.
/// - Desktop/Web: Safe built-in defaults.
class NativePlatformBridge {
  static const MethodChannel _channel = MethodChannel('com.turbodrop/native');

  static Future<NativeCapabilities> loadCapabilities() async {
    if (!kIsWeb) {
      try {
        final map = await _channel.invokeMapMethod<String, dynamic>(
          'getDeviceCapabilities',
        );
        if (map != null) {
          return NativeCapabilities(
            osName: (map['osName'] ?? 'Device').toString(),
            supportsBluetoothApkShare: map['supportsBluetoothApkShare'] == true,
            supportsSplitApkAndObb: map['supportsSplitApkAndObb'] == true,
            supportsWifiDirect5Ghz: map['supportsWifiDirect5Ghz'] == true,
            supportsWhatsAppLocalBackup:
                map['supportsWhatsAppLocalBackup'] == true,
            supportsBiometricVault: map['supportsBiometricVault'] == true,
            defaultDownloadFolder:
                (map['defaultDownloadFolder'] ?? '/Storage/TurboDrop')
                    .toString(),
          );
        }
      } catch (_) {
        // Fallback smoothly when running in test/desktop/web environments.
      }
    }

    final platform = defaultTargetPlatform;
    final isAndroid = !kIsWeb && platform == TargetPlatform.android;
    final isIos = !kIsWeb && platform == TargetPlatform.iOS;

    return NativeCapabilities(
      osName: kIsWeb
          ? 'Web Companion'
          : switch (platform) {
              TargetPlatform.android => 'Android',
              TargetPlatform.iOS => 'iPhone / iOS',
              TargetPlatform.windows => 'Windows PC',
              TargetPlatform.macOS => 'macOS',
              TargetPlatform.linux => 'Linux PC',
              _ => 'Desktop',
            },
      supportsBluetoothApkShare: isAndroid,
      supportsSplitApkAndObb: isAndroid,
      supportsWifiDirect5Ghz: !kIsWeb,
      supportsWhatsAppLocalBackup: isAndroid,
      supportsBiometricVault: isAndroid || isIos,
      defaultDownloadFolder: isAndroid
          ? '/storage/emulated/0/Download/TurboDrop'
          : isIos
          ? 'On My iPhone / TurboDrop'
          : '~/Downloads/TurboDrop',
    );
  }

  /// Triggers Android Bluetooth APK share of TurboDrop itself.
  static Future<String> shareAppViaBluetooth() async {
    if (!kIsWeb) {
      try {
        final res = await _channel.invokeMethod<String>('shareAppViaBluetooth');
        if (res != null && res.isNotEmpty) return res;
      } catch (_) {
        // Handled by graceful message below.
      }
    }
    return 'fallback_qr';
  }

  /// Opens native OS folder picker (Internal Storage / SD Card on Android).
  static Future<String?> pickDestinationFolder() async {
    if (!kIsWeb) {
      try {
        return await _channel.invokeMethod<String>('pickDestinationFolder');
      } catch (_) {
        return null;
      }
    }
    return null;
  }

  /// Enables Android 5GHz Wi-Fi Direct band preference where supported.
  static Future<bool> prioritizeWifi5Ghz() async {
    if (!kIsWeb) {
      try {
        final ok = await _channel.invokeMethod<bool>('prioritizeWifi5Ghz');
        return ok == true;
      } catch (_) {
        return false;
      }
    }
    return true;
  }
}
