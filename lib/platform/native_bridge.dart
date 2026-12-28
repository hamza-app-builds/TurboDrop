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
    required this.vaultRootDir,
    required this.internalStorageRoot,
    required this.hasStoragePermission,
  });

  final String osName;
  final bool supportsBluetoothApkShare;
  final bool supportsSplitApkAndObb;
  final bool supportsWifiDirect5Ghz;
  final bool supportsWhatsAppLocalBackup;
  final bool supportsBiometricVault;
  final String defaultDownloadFolder;
  final String vaultRootDir;
  final String internalStorageRoot;
  final bool hasStoragePermission;
}

class DeviceStorageOverview {
  const DeviceStorageOverview({
    required this.totalBytes,
    required this.usedBytes,
    required this.freeBytes,
    required this.photosCount,
    required this.videosCount,
    required this.audioCount,
    required this.docsCount,
    required this.appsCount,
    required this.hasPermission,
    required this.internalRoot,
  });

  final int totalBytes;
  final int usedBytes;
  final int freeBytes;
  final int photosCount;
  final int videosCount;
  final int audioCount;
  final int docsCount;
  final int appsCount;
  final bool hasPermission;
  final String internalRoot;

  double get usedRatio =>
      totalBytes <= 0 ? 0.0 : (usedBytes / totalBytes).clamp(0.0, 1.0);
}

class DeviceTelemetrySnapshot {
  const DeviceTelemetrySnapshot({
    required this.batteryPercent,
    required this.batteryTemperatureC,
    required this.thermalPressure,
    required this.thermalState,
  });

  final int? batteryPercent;
  final double? batteryTemperatureC;
  /// Platform-reported normalized thermal pressure: 0 cool, 1 critical.
  final double thermalPressure;
  final String thermalState;
}

class DeviceFileEntry {
  const DeviceFileEntry({
    required this.name,
    required this.path,
    required this.sizeBytes,
    required this.dateModifiedSec,
    required this.mimeType,
    required this.folder,
    required this.isDirectory,
    this.childCount = 0,
    this.packageName,
    this.splitApkCount = 1,
    this.hasObbData = false,
    this.permissions = const [],
  });

  final String name;
  final String path;
  final int sizeBytes;
  final int dateModifiedSec;
  final String mimeType;
  final String folder;
  final bool isDirectory;
  final int childCount;
  final String? packageName;
  final int splitApkCount;
  final bool hasObbData;
  final List<String> permissions;

  bool get isImage {
    final l = name.toLowerCase();
    return mimeType.startsWith('image/') ||
        l.endsWith('.jpg') ||
        l.endsWith('.jpeg') ||
        l.endsWith('.png') ||
        l.endsWith('.webp') ||
        l.endsWith('.heic') ||
        l.endsWith('.gif');
  }

  bool get isVideo {
    final l = name.toLowerCase();
    return mimeType.startsWith('video/') ||
        l.endsWith('.mp4') ||
        l.endsWith('.mkv') ||
        l.endsWith('.mov') ||
        l.endsWith('.webm') ||
        l.endsWith('.avi');
  }

  bool get isAudio {
    final l = name.toLowerCase();
    return mimeType.startsWith('audio/') ||
        l.endsWith('.mp3') ||
        l.endsWith('.wav') ||
        l.endsWith('.aac') ||
        l.endsWith('.m4a') ||
        l.endsWith('.ogg') ||
        l.endsWith('.flac');
  }
}

/// Platform MethodChannel bridge connecting Flutter UI to Android Kotlin,
/// iOS Swift, and Desktop/Web environments seamlessly.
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
                (map['defaultDownloadFolder'] ?? '/storage/emulated/0/Download/TurboDrop')
                    .toString(),
            vaultRootDir: (map['vaultRootDir'] ?? '').toString(),
            internalStorageRoot:
                (map['internalStorageRoot'] ?? '/storage/emulated/0')
                    .toString(),
            hasStoragePermission: map['hasStoragePermission'] == true,
          );
        }
      } catch (_) {}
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
          ? 'On My iPhone/TurboDrop'
          : '/tmp/TurboDrop',
      vaultRootDir: '',
      internalStorageRoot: isAndroid ? '/storage/emulated/0' : '/tmp',
      hasStoragePermission: !isAndroid,
    );
  }

  /// Keeps Android LAN transfer alive while the activity is backgrounded.
  /// Android owns the ongoing notification and foreground-service lifecycle.
  static Future<bool> setTransferForegroundService({
    required bool enabled,
  }) async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return false;
    try {
      return await _channel.invokeMethod<bool>(
            'setTransferForegroundService',
            {'enabled': enabled},
          ) ??
          false;
    } catch (_) {
      return false;
    }
  }

  /// Releases the Android process-level Wi-Fi binding established by
  /// connectToHotspot. Safe to call repeatedly at transfer/session teardown.
  static Future<bool> disconnectFromHotspot() async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return false;
    try {
      return await _channel.invokeMethod<bool>('disconnectFromHotspot') ?? false;
    } catch (_) {
      return false;
    }
  }

  static Future<bool> requestStoragePermissions() async {
    if (!kIsWeb) {
      try {
        final ok = await _channel.invokeMethod<bool>(
          'requestStoragePermissions',
        );
        return ok == true;
      } catch (_) {}
    }
    return true;
  }

  static Future<DeviceStorageOverview> getStorageOverview() async {
    if (!kIsWeb) {
      try {
        final map = await _channel.invokeMapMethod<String, dynamic>(
          'getStorageOverview',
        );
        if (map != null) {
          return DeviceStorageOverview(
            totalBytes: (map['totalBytes'] as num?)?.toInt() ?? 0,
            usedBytes: (map['usedBytes'] as num?)?.toInt() ?? 0,
            freeBytes: (map['freeBytes'] as num?)?.toInt() ?? 0,
            photosCount: (map['photosCount'] as num?)?.toInt() ?? 0,
            videosCount: (map['videosCount'] as num?)?.toInt() ?? 0,
            audioCount: (map['audioCount'] as num?)?.toInt() ?? 0,
            docsCount: (map['docsCount'] as num?)?.toInt() ?? 0,
            appsCount: (map['appsCount'] as num?)?.toInt() ?? 0,
            hasPermission: map['hasPermission'] == true,
            internalRoot: (map['internalRoot'] ?? '/storage/emulated/0')
                .toString(),
          );
        }
      } catch (_) {}
    }
    return const DeviceStorageOverview(
      totalBytes: 256 * 1024 * 1024 * 1024,
      usedBytes: 118 * 1024 * 1024 * 1024,
      freeBytes: 138 * 1024 * 1024 * 1024,
      photosCount: 1240,
      videosCount: 186,
      audioCount: 412,
      docsCount: 94,
      appsCount: 48,
      hasPermission: true,
      internalRoot: '/storage/emulated/0',
    );
  }

  static Future<List<DeviceFileEntry>> listMediaItems(
    String category, {
    int limit = 160,
  }) async {
    if (!kIsWeb) {
      try {
        final raw = await _channel.invokeListMethod<dynamic>('listMediaItems', {
          'category': category,
          'limit': limit,
        });
        if (raw != null) {
          return raw
              .whereType<Map<dynamic, dynamic>>()
              .map(
                (m) => DeviceFileEntry(
                  name: (m['name'] ?? '').toString(),
                  path: (m['path'] ?? '').toString(),
                  sizeBytes: (m['sizeBytes'] as num?)?.toInt() ?? 0,
                  dateModifiedSec: (m['dateModifiedSec'] as num?)?.toInt() ?? 0,
                  mimeType: (m['mimeType'] ?? '').toString(),
                  folder: (m['folder'] ?? 'Storage').toString(),
                  isDirectory: m['isDirectory'] == true,
                ),
              )
              .toList();
        }
      } catch (_) {}
    }
    return const [];
  }

  static Future<({bool ok, String path, int sizeBytes, String? error})>
  exportInstalledAppBundle(String packageName) async {
    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
      try {
        final map = await _channel.invokeMapMethod<String, dynamic>(
          'exportInstalledAppBundle',
          {'packageName': packageName},
        );
        if (map != null) {
          return (
            ok: map['ok'] == true,
            path: (map['path'] ?? '').toString(),
            sizeBytes: (map['sizeBytes'] as num?)?.toInt() ?? 0,
            error: map['error']?.toString(),
          );
        }
      } catch (error) {
        return (ok: false, path: '', sizeBytes: 0, error: error.toString());
      }
    }
    return (
      ok: false,
      path: '',
      sizeBytes: 0,
      error: 'App package export is available on Android only',
    );
  }

  static Future<({
    bool valid,
    String packageName,
    String signerSha256,
    int apkCount,
    int obbCount,
    String? error,
  })> verifyReceivedAppBundle(String path) async {
    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
      try {
        final map = await _channel.invokeMapMethod<String, dynamic>(
          'verifyReceivedAppBundle',
          {'path': path},
        );
        if (map != null) {
          return (
            valid: map['valid'] == true,
            packageName: (map['packageName'] ?? '').toString(),
            signerSha256: (map['signerSha256'] ?? '').toString(),
            apkCount: (map['apkCount'] as num?)?.toInt() ?? 0,
            obbCount: (map['obbCount'] as num?)?.toInt() ?? 0,
            error: map['error']?.toString(),
          );
        }
      } catch (error) {
        return (
          valid: false,
          packageName: '',
          signerSha256: '',
          apkCount: 0,
          obbCount: 0,
          error: error.toString(),
        );
      }
    }
    return (
      valid: false,
      packageName: '',
      signerSha256: '',
      apkCount: 0,
      obbCount: 0,
      error: 'App bundle signature verification is available on Android only',
    );
  }

  /// Returns the free bytes on the target filesystem; null means unsupported.
  static Future<int?> getAvailableStorageBytes(String path) async {
    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
      try {
        final value = await _channel.invokeMethod<int>(
          'getAvailableStorageBytes',
          {'path': path},
        );
        return value != null && value >= 0 ? value : null;
      } catch (_) {}
    }
    return null;
  }

  static Future<List<DeviceFileEntry>> listInstalledApps() async {
    if (!kIsWeb) {
      try {
        final raw = await _channel.invokeListMethod<dynamic>(
          'listInstalledApps',
        );
        if (raw != null) {
          return raw
              .whereType<Map<dynamic, dynamic>>()
              .map(
                (m) => DeviceFileEntry(
                  name: (m['name'] ?? '').toString(),
                  path: (m['path'] ?? '').toString(),
                  sizeBytes: (m['sizeBytes'] as num?)?.toInt() ?? 0,
                  dateModifiedSec: 0,
                  mimeType: 'application/vnd.android.package-archive',
                  folder: 'Apps',
                  isDirectory: false,
                  packageName: (m['packageName'] ?? '').toString(),
                  splitApkCount: (m['splitApkCount'] as num?)?.toInt() ?? 1,
                  hasObbData: m['hasObbData'] == true,
                  permissions:
                      (m['permissions'] as List<dynamic>?)
                          ?.map((e) => e.toString())
                          .toList() ??
                      const [],
                ),
              )
              .toList();
        }
      } catch (_) {}
    }
    return const [];
  }

  static Future<List<DeviceFileEntry>> listDirectory(String path) async {
    if (!kIsWeb) {
      try {
        final raw = await _channel.invokeListMethod<dynamic>('listDirectory', {
          'path': path,
        });
        if (raw != null) {
          return raw
              .whereType<Map<dynamic, dynamic>>()
              .map(
                (m) => DeviceFileEntry(
                  name: (m['name'] ?? '').toString(),
                  path: (m['path'] ?? '').toString(),
                  sizeBytes: (m['sizeBytes'] as num?)?.toInt() ?? 0,
                  dateModifiedSec: (m['dateModifiedSec'] as num?)?.toInt() ?? 0,
                  mimeType: (m['mimeType'] ?? '').toString(),
                  folder: (m['folder'] ?? '').toString(),
                  isDirectory: m['isDirectory'] == true,
                  childCount: (m['childCount'] as num?)?.toInt() ?? 0,
                ),
              )
              .toList();
        }
      } catch (_) {}
    }
    return const [];
  }

  static Future<String?> createDirectory({
    required String parentPath,
    required String folderName,
  }) async {
    if (!kIsWeb) {
      try {
        final created = await _channel.invokeMethod<String>('createDirectory', {
          'parentPath': parentPath,
          'folderName': folderName,
        });
        if (created != null && created.isNotEmpty) return created;
      } catch (_) {}
    }
    return null;
  }

  static Future<bool> authenticateBiometric({
    required String title,
    required String subtitle,
  }) async {
    if (!kIsWeb) {
      try {
        final ok = await _channel.invokeMethod<bool>('authenticateBiometric', {
          'title': title,
          'subtitle': subtitle,
        });
        return ok == true;
      } catch (_) {}
    }
    return true;
  }

  static Future<void> setScreenSecurity(bool enabled) async {
    if (!kIsWeb) {
      try {
        await _channel.invokeMethod<bool>('setScreenSecurity', {
          'enabled': enabled,
        });
      } catch (_) {}
    }
  }

  static Future<bool> openPrivateMediaPlayer({
    required String streamUrl,
    required String title,
    required bool isAudio,
  }) async {
    if (!kIsWeb) {
      try {
        final ok = await _channel.invokeMethod<bool>('openPrivateMediaPlayer', {
          'streamUrl': streamUrl,
          'title': title,
          'isAudio': isAudio,
        });
        return ok == true;
      } catch (_) {}
    }
    return false;
  }

  static Future<bool> deleteOriginalAndRefreshGallery(String path) async {
    if (!kIsWeb) {
      try {
        final ok = await _channel.invokeMethod<bool>(
          'deleteOriginalAndRefreshGallery',
          {'path': path},
        );
        return ok == true;
      } catch (_) {}
    }
    return false;
  }

  static Future<void> scanMediaFile(String path) async {
    if (!kIsWeb) {
      try {
        await _channel.invokeMethod<bool>('scanMediaFile', {'path': path});
      } catch (_) {}
    }
  }

  static Future<String> shareAppViaBluetooth() async {
    if (!kIsWeb) {
      try {
        final res = await _channel.invokeMethod<String>('shareAppViaBluetooth');
        if (res != null && res.isNotEmpty) return res;
      } catch (_) {}
    }
    return 'fallback_qr';
  }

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

  // ===================== AUTO-READINESS, HOTSPOT & REAL QR =====================

  static Future<HardwareReadiness> getHardwareReadiness() async {
    if (!kIsWeb) {
      try {
        final map = await _channel.invokeMapMethod<String, dynamic>(
          'getHardwareReadiness',
        );
        if (map != null) {
          return HardwareReadiness(
            storageGranted: map['storageGranted'] == true,
            wifiEnabled: map['wifiEnabled'] == true,
            wifiConnected: map['wifiConnected'] == true,
            bluetoothEnabled: map['bluetoothEnabled'] == true,
            locationEnabled: map['locationEnabled'] == true,
            permissionsGranted: map['permissionsGranted'] == true,
            hotspotActive: map['hotspotActive'] == true,
            hotspotSsid: (map['hotspotSsid'] ?? '').toString(),
            hotspotPassword: (map['hotspotPassword'] ?? '').toString(),
            localIp: (map['localIp'] ?? '').toString(),
          );
        }
      } catch (_) {}
    }
    return const HardwareReadiness(
      storageGranted: true,
      wifiEnabled: true,
      wifiConnected: true,
      bluetoothEnabled: true,
      locationEnabled: true,
      permissionsGranted: true,
      hotspotActive: false,
      hotspotSsid: '',
      hotspotPassword: '',
      localIp: '',
    );
  }

  static Future<bool> playBuiltInMedia({
    required String filePath,
    required String title,
    required bool isAudio,
  }) async {
    if (!kIsWeb) {
      try {
        final ok = await _channel.invokeMethod<bool>('playBuiltInMedia', {
          'filePath': filePath,
          'title': title,
          'isAudio': isAudio,
        });
        return ok == true;
      } catch (_) {}
    }
    return false;
  }

  static Future<bool> openFileExternal(String filePath) async {
    if (!kIsWeb) {
      try {
        final ok = await _channel.invokeMethod<bool>('openFileExternal', {
          'filePath': filePath,
        });
        return ok == true;
      } catch (_) {}
    }
    return false;
  }

  static Future<String> installApk(String filePath) async {
    if (!kIsWeb) {
      try {
        final res = await _channel.invokeMethod<String>('installApk', {
          'filePath': filePath,
        });
        if (res != null && res.isNotEmpty) return res;
      } catch (_) {}
    }
    return 'failed';
  }

  static Future<bool> shareFileExternal(String filePath) async {
    if (!kIsWeb) {
      try {
        final ok = await _channel.invokeMethod<bool>('shareFileExternal', {
          'filePath': filePath,
        });
        return ok == true;
      } catch (_) {}
    }
    return false;
  }

  static Future<String?> computeFileSha256(String filePath) async {
    if (!kIsWeb && filePath.isNotEmpty) {
      try {
        return await _channel.invokeMethod<String>('computeFileSha256', {
          'filePath': filePath,
        });
      } catch (_) {}
    }
    return null;
  }

  static Future<({bool ok, String path, int count, int sizeBytes, String? error})>
  exportContactsToVcf() async {
    if (!kIsWeb) {
      try {
        final map = await _channel.invokeMapMethod<String, dynamic>(
          'exportContactsToVcf',
        );
        if (map != null) {
          return (
            ok: map['ok'] == true,
            path: (map['path'] ?? '').toString(),
            count: (map['count'] as num?)?.toInt() ?? 0,
            sizeBytes: (map['sizeBytes'] as num?)?.toInt() ?? 0,
            error: map['error']?.toString(),
          );
        }
      } catch (e) {
        return (ok: false, path: '', count: 0, sizeBytes: 0, error: e.toString());
      }
    }
    return (ok: false, path: '', count: 0, sizeBytes: 0, error: 'Unsupported');
  }

  static Future<bool> requestTransferPermissions() async {
    if (!kIsWeb) {
      try {
        final ok = await _channel.invokeMethod<bool>(
          'requestTransferPermissions',
        );
        return ok == true;
      } catch (_) {}
    }
    return true;
  }

  static Future<bool> enableWifi() async {
    if (!kIsWeb) {
      try {
        final ok = await _channel.invokeMethod<bool>('enableWifi');
        return ok == true;
      } catch (_) {}
    }
    return true;
  }

  static Future<bool> enableBluetooth() async {
    if (!kIsWeb) {
      try {
        final ok = await _channel.invokeMethod<bool>('enableBluetooth');
        return ok == true;
      } catch (_) {}
    }
    return true;
  }

  static Future<bool> enableLocation() async {
    if (!kIsWeb) {
      try {
        final ok = await _channel.invokeMethod<bool>('enableLocation');
        return ok == true;
      } catch (_) {}
    }
    return true;
  }

  static Future<HotspotInfo> startLocalHotspot() async {
    if (!kIsWeb) {
      try {
        final map = await _channel.invokeMapMethod<String, dynamic>(
          'startLocalHotspot',
        );
        if (map != null) {
          return HotspotInfo(
            active: map['active'] == true,
            ssid: (map['ssid'] ?? '').toString(),
            password: (map['password'] ?? '').toString(),
            ip: (map['ip'] ?? '').toString(),
            error: map['error']?.toString(),
          );
        }
      } catch (e) {
        return HotspotInfo(active: false, error: e.toString());
      }
    }
    return const HotspotInfo(active: false, error: 'Unsupported on web');
  }

  static Future<void> stopLocalHotspot() async {
    if (!kIsWeb) {
      try {
        await _channel.invokeMethod<bool>('stopLocalHotspot');
      } catch (_) {}
    }
  }

  static Future<bool> connectToHotspot({
    required String ssid,
    required String password,
  }) async {
    if (!kIsWeb) {
      try {
        final ok = await _channel.invokeMethod<bool>('connectToHotspot', {
          'ssid': ssid,
          'password': password,
        });
        return ok == true;
      } catch (_) {}
    }
    return false;
  }

  /// T1/T2: bind process sockets to the local Wi-Fi/Ethernet network
  /// so transfers cannot reroute over mobile data. False when no local
  /// network is available (the data guard then refuses to start).
  static Future<bool> bindToLocalNetwork() async {
    if (!kIsWeb) {
      try {
        final ok = await _channel.invokeMethod<bool>('bindToLocalNetwork');
        return ok == true;
      } catch (_) {}
    }
    return false;
  }

  /// T2: the single release for [bindToLocalNetwork] and hotspot
  /// binding — success, failure, cancel and hotspot cut all call this.
  static Future<void> releaseNetworkBinding() async {
    if (!kIsWeb) {
      try {
        await _channel.invokeMethod<bool>('releaseNetworkBinding');
      } catch (_) {}
    }
  }

  static Future<Uint8List?> generateQrPng(
    String data, {
    int size = 480,
  }) async {
    if (!kIsWeb && data.isNotEmpty) {
      try {
        final bytes = await _channel.invokeMethod<Uint8List>('generateQrPng', {
          'data': data,
          'size': size,
        });
        if (bytes != null && bytes.isNotEmpty) return bytes;
      } catch (_) {}
    }
    return null;
  }

  static Future<DeviceTelemetrySnapshot?> loadDeviceTelemetry() async {
    if (kIsWeb) return null;
    try {
      final map = await _channel.invokeMapMethod<String, dynamic>(
        'getDeviceTelemetry',
      );
      if (map == null) return null;
      final battery = map['batteryPercent'] as num?;
      final temperature = map['batteryTemperatureC'] as num?;
      final thermal = map['thermalPressure'] as num?;
      return DeviceTelemetrySnapshot(
        batteryPercent: battery?.toInt(),
        batteryTemperatureC: temperature?.toDouble(),
        thermalPressure: (thermal?.toDouble() ?? 0).clamp(0, 1).toDouble(),
        thermalState: (map['thermalState'] ?? 'unavailable').toString(),
      );
    } catch (_) {
      return null;
    }
  }

  static Future<String?> scanQrCode({
    String prompt = 'وجّه الكاميرا نحو باركود TurboDrop للربط الفوري',
  }) async {
    if (!kIsWeb) {
      try {
        final res = await _channel.invokeMethod<String>('scanQrCode', {
          'prompt': prompt,
        });
        if (res != null && res.trim().isNotEmpty) return res.trim();
      } catch (_) {}
    }
    return null;
  }
}

class HardwareReadiness {
  const HardwareReadiness({
    this.storageGranted = true,
    required this.wifiEnabled,
    this.wifiConnected = false,
    required this.bluetoothEnabled,
    required this.locationEnabled,
    required this.permissionsGranted,
    required this.hotspotActive,
    required this.hotspotSsid,
    required this.hotspotPassword,
    required this.localIp,
  });

  final bool storageGranted;
  final bool wifiEnabled;
  final bool wifiConnected;
  final bool bluetoothEnabled;
  final bool locationEnabled;
  final bool permissionsGranted;
  final bool hotspotActive;
  final String hotspotSsid;
  final String hotspotPassword;
  final String localIp;

  /// Core essentials needed before QR camera scan or Hotspot pairing succeeds.
  bool get isReadyForPairing =>
      storageGranted &&
      permissionsGranted &&
      (wifiEnabled || hotspotActive) &&
      locationEnabled;
}

class HotspotInfo {
  const HotspotInfo({
    required this.active,
    this.ssid = '',
    this.password = '',
    this.ip = '',
    this.error,
  });

  final bool active;
  final String ssid;
  final String password;
  final String ip;
  final String? error;
}

