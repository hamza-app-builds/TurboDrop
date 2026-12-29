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
    this.hasAllFilesAccess = false,
    this.hasMediaPermission = false,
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

  /// Browse-capable storage access: all-files access on Android 11+
  /// (or the legacy read grant before it). A media-only grant does not
  /// make directory listing work, so it never sets this flag.
  final bool hasStoragePermission;
  final bool hasAllFilesAccess;
  final bool hasMediaPermission;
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
    this.hasAllFilesAccess = false,
    this.hasMediaPermission = false,
  });

  final int totalBytes;
  final int usedBytes;
  final int freeBytes;
  final int photosCount;
  final int videosCount;
  final int audioCount;
  final int docsCount;
  final int appsCount;

  /// Browse-capable access (all-files on Android 11+). Media-only
  /// grants keep this false so the file browser shows its permission
  /// state instead of a silently empty folder.
  final bool hasPermission;
  final String internalRoot;
  final bool hasAllFilesAccess;
  final bool hasMediaPermission;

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

enum StorageVolumeKind { internal, sdCard, other }

enum StorageVolumeState {
  mounted,
  mountedReadOnly,
  unmounted,
  removed,
  checking,
  ejecting,
  shared,
  badRemoval,

  /// No removable volume exists on this device (synthetic slot entry so
  /// the UI can show an explicit "no SD card" card instead of hiding it).
  notPresent,
  unknown,
}

/// One storage root the file browser can open: device storage, the SD
/// card, or another removable volume.
class StorageVolume {
  const StorageVolume({
    required this.id,
    required this.path,
    required this.kind,
    required this.state,
    this.description = '',
    this.isPrimary = false,
    this.isRemovable = false,
    this.totalBytes = 0,
    this.freeBytes = 0,
    this.readable = false,
    this.labelAr = '',
    this.labelEn = '',
  });

  final String id;

  /// Volume root path; empty when unknown (absent/unmounted card).
  final String path;
  final StorageVolumeKind kind;
  final StorageVolumeState state;
  final String description;
  final bool isPrimary;
  final bool isRemovable;
  final int totalBytes;
  final int freeBytes;

  /// The root can actually be listed right now. False when all-files
  /// access is missing on Android 11+, even with a media grant.
  final bool readable;
  final String labelAr;
  final String labelEn;

  bool get isMounted =>
      state == StorageVolumeState.mounted ||
      state == StorageVolumeState.mountedReadOnly;
  bool get isPresent => state != StorageVolumeState.notPresent;

  /// The user can open this root now (mounted, known path, listable).
  bool get canBrowse => isMounted && path.isNotEmpty && readable;

  int get usedBytes =>
      totalBytes > 0 ? (totalBytes - freeBytes).clamp(0, totalBytes) : 0;
  double get usedRatio =>
      totalBytes <= 0 ? 0.0 : (usedBytes / totalBytes).clamp(0.0, 1.0);

  StorageVolume copyWith({String? labelAr, String? labelEn}) {
    return StorageVolume(
      id: id,
      path: path,
      kind: kind,
      state: state,
      description: description,
      isPrimary: isPrimary,
      isRemovable: isRemovable,
      totalBytes: totalBytes,
      freeBytes: freeBytes,
      readable: readable,
      labelAr: labelAr ?? this.labelAr,
      labelEn: labelEn ?? this.labelEn,
    );
  }

  factory StorageVolume.fromNativeMap(Map<dynamic, dynamic> map) {
    final isPrimary = map['isPrimary'] == true;
    final isRemovable = map['isRemovable'] == true;
    return StorageVolume(
      id: (map['id'] ?? '').toString(),
      path: (map['path'] ?? '').toString(),
      kind: isPrimary
          ? StorageVolumeKind.internal
          : isRemovable
          ? StorageVolumeKind.sdCard
          : StorageVolumeKind.other,
      state: parseStorageVolumeState((map['state'] ?? '').toString()),
      description: (map['description'] ?? '').toString(),
      isPrimary: isPrimary,
      isRemovable: isRemovable,
      totalBytes: (map['totalBytes'] as num?)?.toInt() ?? 0,
      freeBytes: (map['freeBytes'] as num?)?.toInt() ?? 0,
      readable: map['readable'] == true,
    );
  }
}

StorageVolumeState parseStorageVolumeState(String raw) {
  return switch (raw.trim().toLowerCase()) {
    'mounted' => StorageVolumeState.mounted,
    'mounted_ro' => StorageVolumeState.mountedReadOnly,
    'unmounted' => StorageVolumeState.unmounted,
    'removed' => StorageVolumeState.removed,
    'checking' => StorageVolumeState.checking,
    'ejecting' => StorageVolumeState.ejecting,
    'shared' => StorageVolumeState.shared,
    'bad_removal' => StorageVolumeState.badRemoval,
    'not_present' => StorageVolumeState.notPresent,
    _ => StorageVolumeState.unknown,
  };
}

/// Pure normalization of raw native volumes for the file browser:
///
/// - de-duplicates by root path (or id when the path is unknown),
///   keeping the most informative copy (mounted/readable/sized);
/// - orders device storage first, then SD card(s), then other volumes;
/// - labels the primary «ذاكرة الجهاز» and removable volumes
///   «الميموري كارد» (numbered when several are present);
/// - when [ensureSdCardSlot] is set and no removable volume exists,
///   appends an explicit [StorageVolumeState.notPresent] SD-card entry
///   so the UI shows a disabled "no SD card" card instead of nothing.
List<StorageVolume> normalizeStorageVolumes(
  List<StorageVolume> raw, {
  bool ensureSdCardSlot = true,
}) {
  final byKey = <String, StorageVolume>{};
  for (final volume in raw) {
    final key = volume.path.isNotEmpty
        ? 'path:${volume.path}'
        : 'id:${volume.id}';
    final existing = byKey[key];
    if (existing == null || _volumeScore(volume) > _volumeScore(existing)) {
      byKey[key] = volume;
    }
  }

  // Device storage always exists on Android: if the native list came
  // back empty or without a primary volume, surface the conventional
  // root (unreadable until proven otherwise) instead of dropping the
  // «ذاكرة الجهاز» card entirely.
  if (ensureSdCardSlot &&
      !byKey.values.any((v) => v.kind == StorageVolumeKind.internal) &&
      !byKey.values.any((v) => v.path == '/storage/emulated/0')) {
    byKey['path:/storage/emulated/0'] = const StorageVolume(
      id: 'internal-fallback',
      path: '/storage/emulated/0',
      kind: StorageVolumeKind.internal,
      state: StorageVolumeState.mounted,
      isPrimary: true,
    );
  }

  final volumes = byKey.values.toList()
    ..sort((a, b) {
      final byKind = _kindRank(a.kind).compareTo(_kindRank(b.kind));
      if (byKind != 0) return byKind;
      return a.path.compareTo(b.path);
    });

  var sdIndex = 0;
  final labeled = <StorageVolume>[];
  for (final volume in volumes) {
    switch (volume.kind) {
      case StorageVolumeKind.internal:
        labeled.add(
          volume.copyWith(labelAr: 'ذاكرة الجهاز', labelEn: 'Device Storage'),
        );
      case StorageVolumeKind.sdCard:
        sdIndex++;
        labeled.add(
          volume.copyWith(
            labelAr: sdIndex == 1 ? 'الميموري كارد' : 'الميموري كارد $sdIndex',
            labelEn: sdIndex == 1 ? 'SD Card' : 'SD Card $sdIndex',
          ),
        );
      case StorageVolumeKind.other:
        labeled.add(
          volume.copyWith(
            labelAr: volume.description.isNotEmpty
                ? volume.description
                : 'وحدة تخزين',
            labelEn: volume.description.isNotEmpty
                ? volume.description
                : 'Storage',
          ),
        );
    }
  }

  final hasRemovable = labeled.any(
    (v) => v.kind == StorageVolumeKind.sdCard && v.isPresent,
  );
  if (ensureSdCardSlot && !hasRemovable) {
    labeled.add(
      const StorageVolume(
        id: 'sd-card-absent',
        path: '',
        kind: StorageVolumeKind.sdCard,
        state: StorageVolumeState.notPresent,
        isRemovable: true,
        labelAr: 'الميموري كارد',
        labelEn: 'SD Card',
      ),
    );
  }
  return labeled;
}

int _kindRank(StorageVolumeKind kind) => switch (kind) {
  StorageVolumeKind.internal => 0,
  StorageVolumeKind.sdCard => 1,
  StorageVolumeKind.other => 2,
};

int _volumeScore(StorageVolume v) =>
    (v.isMounted ? 4 : 0) + (v.readable ? 2 : 0) + (v.totalBytes > 0 ? 1 : 0);

/// What the directory explorer should show for the current root. Keeps
/// "permission denied", "no SD card", "card not mounted" and a genuinely
/// empty folder as distinct states instead of one silent empty list.
enum DirectoryViewState {
  hasEntries,
  emptyFolder,
  permissionDenied,
  sdCardAbsent,
  volumeUnmounted,
}

DirectoryViewState classifyDirectoryView({
  required StorageVolume? volume,
  required bool hasAllFilesAccess,
  required int entryCount,
}) {
  if (volume != null && volume.state == StorageVolumeState.notPresent) {
    return DirectoryViewState.sdCardAbsent;
  }
  if (volume != null && volume.isPresent && !volume.isMounted) {
    return DirectoryViewState.volumeUnmounted;
  }
  // Entries that actually listed are shown even if the permission flag
  // is stale or missing (the banner still prompts for all-files
  // access); hiding real files behind a permission hint would look
  // exactly like the reported empty tab.
  if (entryCount > 0) return DirectoryViewState.hasEntries;
  if (!hasAllFilesAccess) return DirectoryViewState.permissionDenied;
  return DirectoryViewState.emptyFolder;
}

/// File selection keyed by absolute path. It intentionally survives
/// switching storage roots, so files can be picked from device storage
/// and the SD card in one selection.
class CrossRootSelection {
  final Map<String, DeviceFileEntry> _byPath = {};

  bool contains(String path) => _byPath.containsKey(path);
  int get length => _byPath.length;
  bool get isEmpty => _byPath.isEmpty;
  bool get isNotEmpty => _byPath.isNotEmpty;
  List<DeviceFileEntry> get values => _byPath.values.toList();
  int get totalBytes =>
      _byPath.values.fold<int>(0, (sum, e) => sum + e.sizeBytes);

  /// Toggles [item]; directories are never selectable. Returns the new
  /// selected state for the item.
  bool toggle(DeviceFileEntry item) {
    if (item.isDirectory) return false;
    if (_byPath.remove(item.path) != null) return false;
    _byPath[item.path] = item;
    return true;
  }

  void clear() => _byPath.clear();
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
                (map['defaultDownloadFolder'] ??
                        '/storage/emulated/0/Download/TurboDrop')
                    .toString(),
            vaultRootDir: (map['vaultRootDir'] ?? '').toString(),
            internalStorageRoot:
                (map['internalStorageRoot'] ?? '/storage/emulated/0')
                    .toString(),
            hasStoragePermission: map['hasStoragePermission'] == true,
            hasAllFilesAccess: map['hasAllFilesAccess'] == true,
            hasMediaPermission: map['hasMediaPermission'] == true,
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
      hasAllFilesAccess: !isAndroid,
      hasMediaPermission: !isAndroid,
    );
  }

  /// Keeps Android LAN transfer alive while the activity is backgrounded.
  /// Android owns the ongoing notification and foreground-service lifecycle.
  static Future<bool> setTransferForegroundService({
    required bool enabled,
  }) async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return false;
    try {
      return await _channel.invokeMethod<bool>('setTransferForegroundService', {
            'enabled': enabled,
          }) ??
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
      return await _channel.invokeMethod<bool>('disconnectFromHotspot') ??
          false;
    } catch (_) {
      return false;
    }
  }

  /// Media-only runtime permission (photos/videos/audio). Never opens
  /// the all-files-access settings screen.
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

  /// Explicit file-browser opt-in: media permission, then Android's
  /// all-files-access settings screen so device-storage and SD-card
  /// folders can be browsed. Call only from the file browser's own
  /// "Allow" action, never during pairing/startup.
  static Future<bool> requestAllFilesAccess() async {
    if (!kIsWeb) {
      try {
        final ok = await _channel.invokeMethod<bool>('requestAllFilesAccess');
        return ok == true;
      } catch (_) {}
    }
    return true;
  }

  /// Camera permission, requested only right before opening the QR
  /// scanner (the reason is shown in the UI first).
  static Future<bool> requestCameraPermission() async {
    if (!kIsWeb) {
      try {
        final ok = await _channel.invokeMethod<bool>(
          'requestCameraPermission',
        );
        return ok == true;
      } catch (_) {}
    }
    return true;
  }

  /// Storage roots for the file browser: device storage first, then the
  /// SD card (or an explicit not-present entry when the device has no
  /// card inserted). Resolves after the native permission flow finishes
  /// when called via [requestStoragePermissions] first.
  static Future<List<StorageVolume>> listStorageVolumes() async {
    final isAndroid =
        !kIsWeb && defaultTargetPlatform == TargetPlatform.android;
    if (isAndroid) {
      try {
        final raw = await _channel.invokeListMethod<dynamic>(
          'getStorageVolumes',
        );
        if (raw != null) {
          return normalizeStorageVolumes(
            raw
                .whereType<Map<dynamic, dynamic>>()
                .map(StorageVolume.fromNativeMap)
                .toList(),
          );
        }
      } catch (_) {}
      // Native call failed: still surface device storage + absent card
      // rather than an explorer with no roots at all.
      return normalizeStorageVolumes(const [
        StorageVolume(
          id: 'internal-fallback',
          path: '/storage/emulated/0',
          kind: StorageVolumeKind.internal,
          state: StorageVolumeState.mounted,
          isPrimary: true,
        ),
      ]);
    }
    return normalizeStorageVolumes(const [
      StorageVolume(
        id: 'local',
        path: '/tmp',
        kind: StorageVolumeKind.internal,
        state: StorageVolumeState.mounted,
        isPrimary: true,
        readable: true,
      ),
    ], ensureSdCardSlot: false);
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
            hasAllFilesAccess: map['hasAllFilesAccess'] == true,
            hasMediaPermission: map['hasMediaPermission'] == true,
          );
        }
      } catch (_) {}
    }
    final isAndroid =
        !kIsWeb && defaultTargetPlatform == TargetPlatform.android;
    if (isAndroid) {
      // The native overview failed on a real phone: report no access
      // and no counts rather than inventing a granted permission,
      // which would hide the file browser's permission banner while
      // folders list empty.
      return const DeviceStorageOverview(
        totalBytes: 0,
        usedBytes: 0,
        freeBytes: 0,
        photosCount: 0,
        videosCount: 0,
        audioCount: 0,
        docsCount: 0,
        appsCount: 0,
        hasPermission: false,
        internalRoot: '/storage/emulated/0',
        hasAllFilesAccess: false,
        hasMediaPermission: false,
      );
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
      hasAllFilesAccess: true,
      hasMediaPermission: true,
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

  /// Lazily loads one real app/APK icon as small PNG bytes.
  ///
  /// Icons are intentionally not embedded in [listInstalledApps]: a phone can
  /// have hundreds of apps, and transferring every icon up front would make
  /// the picker slow and memory-heavy. Visible rows request only their icon;
  /// Android and Dart both cache the result.
  static Future<Uint8List?> getAppIconBytes({
    String? packageName,
    String? apkPath,
    int sizePx = 96,
  }) async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return null;
    final pkg = packageName?.trim() ?? '';
    final path = apkPath?.trim() ?? '';
    if (pkg.isEmpty && path.isEmpty) return null;
    try {
      final bytes = await _channel.invokeMethod<Uint8List>('getAppIcon', {
        if (pkg.isNotEmpty) 'packageName': pkg,
        if (path.isNotEmpty) 'apkPath': path,
        'sizePx': sizePx.clamp(48, 192),
      });
      return bytes == null || bytes.isEmpty ? null : bytes;
    } catch (_) {
      return null;
    }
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
  static Future<bool> bindToLocalNetwork({String peerIp = ''}) async {
    if (!kIsWeb) {
      try {
        final ok = await _channel.invokeMethod<bool>('bindToLocalNetwork', {
          'peerIp': peerIp,
        });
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

  /// Core essentials for Wi-Fi pairing: nearby-device discovery plus a
  /// Wi-Fi/hotspot path. Storage, camera and Bluetooth are separate
  /// on-demand features and never gate pairing.
  bool get isReadyForPairing =>
      permissionsGranted && (wifiEnabled || hotspotActive) && locationEnabled;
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

