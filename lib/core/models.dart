enum SpeedProfile {
  hyperTurbo,
  turboStandard,
  ecoBackground;

  int get maxStreams => switch (this) {
    SpeedProfile.hyperTurbo => 20,
    SpeedProfile.turboStandard => 16,
    SpeedProfile.ecoBackground => 2,
  };

  int get chunkSizeKb => switch (this) {
    // 2 MiB chunks: half the HTTP/AEAD/checkpoint operations of 1 MiB
    // while keeping per-lane memory bounded on phones. Larger chunks
    // mainly hurt resume granularity and memory, not radio throughput.
    SpeedProfile.hyperTurbo => 2048,
    SpeedProfile.turboStandard => 1024,
    SpeedProfile.ecoBackground => 256,
  };

  double get peakSpeedMultiplier => switch (this) {
    SpeedProfile.hyperTurbo => 1.0,
    SpeedProfile.turboStandard => 0.62,
    SpeedProfile.ecoBackground => 0.28,
  };
}

enum CompatMode {
  turboDropNative,
  universalWebBridge,
  localSendProtocol,
  pcUsbBridge,
}

enum DevicePlatformKind { android, ios, windows, macos, linux, web }

enum TransferStatus {
  queued,
  transferring,
  paused,
  verifying,
  completed,
  failed,
}

class PeerDevice {
  const PeerDevice({
    required this.id,
    required this.name,
    required this.platform,
    required this.ip,
    required this.port,
    required this.protocolLabel,
    required this.linkBand,
    required this.estimatedMbps,
    this.sessionToken = '',
    this.maxParallelStreams = 20,
    this.isTrusted = false,
    this.supports5Ghz = true,
    this.supportsWebDrop = true,
  });

  final String id;
  final String name;
  final DevicePlatformKind platform;
  final String ip;
  final int port;
  final String protocolLabel;
  final String linkBand;
  final int estimatedMbps;
  final String sessionToken;
  final int maxParallelStreams;
  final bool isTrusted;
  final bool supports5Ghz;
  final bool supportsWebDrop;

  PeerDevice copyWith({
    bool? isTrusted,
    String? linkBand,
    int? estimatedMbps,
    String? sessionToken,
  }) {
    return PeerDevice(
      id: id,
      name: name,
      platform: platform,
      ip: ip,
      port: port,
      protocolLabel: protocolLabel,
      linkBand: linkBand ?? this.linkBand,
      estimatedMbps: estimatedMbps ?? this.estimatedMbps,
      sessionToken: sessionToken ?? this.sessionToken,
      maxParallelStreams: maxParallelStreams,
      isTrusted: isTrusted ?? this.isTrusted,
      supports5Ghz: supports5Ghz,
      supportsWebDrop: supportsWebDrop,
    );
  }
}

class TransferItem {
  const TransferItem({
    required this.id,
    required this.fileName,
    required this.peerName,
    this.peerId = '',
    required this.totalBytes,
    required this.transferredBytes,
    required this.speedMBps,
    required this.activeStreams,
    required this.status,
    required this.isOutgoing,
    required this.destinationFolder,
    required this.checksumShort,
    required this.category,
    this.localFilePath,
    this.isStreamable = false,
    this.isVaulted = false,
    this.burnAfterMinutes,
    this.preservedExifDate,
    this.aiSafetyScore = 99,
    this.aiNote,
    this.microBundledCount = 1,
    this.isEncrypted = false,
  });

  final String id;
  final String fileName;
  final String peerName;
  final String peerId;
  final int totalBytes;
  final int transferredBytes;
  final double speedMBps;
  final int activeStreams;
  final TransferStatus status;
  final bool isOutgoing;
  final String destinationFolder;
  final String checksumShort;
  final String category;
  final String? localFilePath;
  final bool isStreamable;
  final bool isVaulted;
  final int? burnAfterMinutes;
  final String? preservedExifDate;
  final int aiSafetyScore;
  final String? aiNote;
  final int microBundledCount;
  final bool isEncrypted;

  double get progress =>
      totalBytes <= 0 ? 0.0 : (transferredBytes / totalBytes).clamp(0.0, 1.0);

  String get resolvedFilePath {
    if (localFilePath != null && localFilePath!.isNotEmpty) {
      return localFilePath!;
    }
    if (destinationFolder.startsWith('/') &&
        destinationFolder.endsWith(fileName)) {
      return destinationFolder;
    }
    if (destinationFolder.startsWith('/')) {
      final sep = destinationFolder.endsWith('/') ? '' : '/';
      return '$destinationFolder$sep$fileName';
    }
    return '';
  }

  String get parentFolderPath {
    final full = resolvedFilePath;
    if (full.isNotEmpty) {
      final slash = full.lastIndexOf('/');
      if (slash > 0) return full.substring(0, slash);
    }
    return destinationFolder.startsWith('/') ? destinationFolder : '';
  }

  bool get isVideo {
    final l = fileName.toLowerCase();
    return l.endsWith('.mp4') ||
        l.endsWith('.mkv') ||
        l.endsWith('.mov') ||
        l.endsWith('.webm') ||
        l.endsWith('.avi') ||
        l.endsWith('.3gp') ||
        l.endsWith('.m4v');
  }

  bool get isAudio {
    final l = fileName.toLowerCase();
    return l.endsWith('.mp3') ||
        l.endsWith('.wav') ||
        l.endsWith('.aac') ||
        l.endsWith('.m4a') ||
        l.endsWith('.ogg') ||
        l.endsWith('.flac') ||
        l.endsWith('.opus');
  }

  bool get isImage {
    final l = fileName.toLowerCase();
    return l.endsWith('.jpg') ||
        l.endsWith('.jpeg') ||
        l.endsWith('.png') ||
        l.endsWith('.webp') ||
        l.endsWith('.gif') ||
        l.endsWith('.heic');
  }

  bool get isApk {
    final l = fileName.toLowerCase();
    return l.endsWith('.apk') || l.endsWith('.xapk');
  }

  TransferItem copyWith({
    int? transferredBytes,
    double? speedMBps,
    int? activeStreams,
    TransferStatus? status,
    String? aiNote,
    String? localFilePath,
    String? peerId,
    String? destinationFolder,
    String? checksumShort,
    bool? isVaulted,
    bool? isEncrypted,
  }) {
    return TransferItem(
      id: id,
      fileName: fileName,
      peerName: peerName,
      peerId: peerId ?? this.peerId,
      totalBytes: totalBytes,
      transferredBytes: transferredBytes ?? this.transferredBytes,
      speedMBps: speedMBps ?? this.speedMBps,
      activeStreams: activeStreams ?? this.activeStreams,
      status: status ?? this.status,
      isOutgoing: isOutgoing,
      destinationFolder: destinationFolder ?? this.destinationFolder,
      checksumShort: checksumShort ?? this.checksumShort,
      category: category,
      localFilePath: localFilePath ?? this.localFilePath,
      isStreamable: isStreamable,
      isVaulted: isVaulted ?? this.isVaulted,
      burnAfterMinutes: burnAfterMinutes,
      preservedExifDate: preservedExifDate,
      aiSafetyScore: aiSafetyScore,
      aiNote: aiNote ?? this.aiNote,
      microBundledCount: microBundledCount,
      isEncrypted: isEncrypted ?? this.isEncrypted,
    );
  }
}

class PhoneCloneCategory {
  const PhoneCloneCategory({
    required this.id,
    required this.titleAr,
    required this.titleEn,
    required this.subtitleAr,
    required this.subtitleEn,
    required this.itemCount,
    required this.sizeGb,
    required this.clutterGb,
    required this.selected,
    required this.androidOnly,
    required this.includesExifOrObbNoteAr,
    required this.includesExifOrObbNoteEn,
  });

  final String id;
  final String titleAr;
  final String titleEn;
  final String subtitleAr;
  final String subtitleEn;
  final int itemCount;
  final double sizeGb;
  final double clutterGb;
  final bool selected;
  final bool androidOnly;
  final String includesExifOrObbNoteAr;
  final String includesExifOrObbNoteEn;

  PhoneCloneCategory copyWith({bool? selected, double? clutterGb}) {
    return PhoneCloneCategory(
      id: id,
      titleAr: titleAr,
      titleEn: titleEn,
      subtitleAr: subtitleAr,
      subtitleEn: subtitleEn,
      itemCount: itemCount,
      sizeGb: sizeGb,
      clutterGb: clutterGb ?? this.clutterGb,
      selected: selected ?? this.selected,
      androidOnly: androidOnly,
      includesExifOrObbNoteAr: includesExifOrObbNoteAr,
      includesExifOrObbNoteEn: includesExifOrObbNoteEn,
    );
  }
}

class InstalledAppRecord {
  const InstalledAppRecord({
    required this.name,
    required this.packageName,
    required this.sizeMb,
    required this.splitApkCount,
    required this.hasObbData,
    required this.permissions,
    required this.trustScore,
    required this.riskSummaryAr,
    required this.riskSummaryEn,
  });

  final String name;
  final String packageName;
  final double sizeMb;
  final int splitApkCount;
  final bool hasObbData;
  final List<String> permissions;
  final int trustScore;
  final String riskSummaryAr;
  final String riskSummaryEn;
}

class VaultItem {
  const VaultItem({
    required this.id,
    required this.fileName,
    required this.sizeMb,
    required this.addedAt,
    required this.redactedSensitiveData,
    this.burnMinutesRemaining,
  });

  final String id;
  final String fileName;
  final double sizeMb;
  final String addedAt;
  final bool redactedSensitiveData;
  final int? burnMinutesRemaining;
}

String formatBytes(int bytes) {
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
  if (bytes < 1024 * 1024 * 1024) {
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }
  return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
}
