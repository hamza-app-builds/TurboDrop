enum SpeedProfile {
  hyperTurbo,
  turboStandard,
  ecoBackground;

  int get maxStreams => switch (this) {
    SpeedProfile.hyperTurbo => 16,
    SpeedProfile.turboStandard => 8,
    SpeedProfile.ecoBackground => 2,
  };

  int get chunkSizeKb => switch (this) {
    SpeedProfile.hyperTurbo => 4096,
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

enum TransferStatus { queued, transferring, paused, verifying, completed, failed }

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
  final bool isTrusted;
  final bool supports5Ghz;
  final bool supportsWebDrop;

  PeerDevice copyWith({bool? isTrusted, String? linkBand, int? estimatedMbps}) {
    return PeerDevice(
      id: id,
      name: name,
      platform: platform,
      ip: ip,
      port: port,
      protocolLabel: protocolLabel,
      linkBand: linkBand ?? this.linkBand,
      estimatedMbps: estimatedMbps ?? this.estimatedMbps,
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
    required this.totalBytes,
    required this.transferredBytes,
    required this.speedMBps,
    required this.activeStreams,
    required this.status,
    required this.isOutgoing,
    required this.destinationFolder,
    required this.checksumShort,
    required this.category,
    this.isStreamable = false,
    this.isVaulted = false,
    this.burnAfterMinutes,
    this.preservedExifDate,
    this.aiSafetyScore = 99,
    this.aiNote,
    this.microBundledCount = 1,
  });

  final String id;
  final String fileName;
  final String peerName;
  final int totalBytes;
  final int transferredBytes;
  final double speedMBps;
  final int activeStreams;
  final TransferStatus status;
  final bool isOutgoing;
  final String destinationFolder;
  final String checksumShort;
  final String category;
  final bool isStreamable;
  final bool isVaulted;
  final int? burnAfterMinutes;
  final String? preservedExifDate;
  final int aiSafetyScore;
  final String? aiNote;
  final int microBundledCount;

  double get progress =>
      totalBytes <= 0 ? 0.0 : (transferredBytes / totalBytes).clamp(0.0, 1.0);

  TransferItem copyWith({
    int? transferredBytes,
    double? speedMBps,
    int? activeStreams,
    TransferStatus? status,
    String? aiNote,
  }) {
    return TransferItem(
      id: id,
      fileName: fileName,
      peerName: peerName,
      totalBytes: totalBytes,
      transferredBytes: transferredBytes ?? this.transferredBytes,
      speedMBps: speedMBps ?? this.speedMBps,
      activeStreams: activeStreams ?? this.activeStreams,
      status: status ?? this.status,
      isOutgoing: isOutgoing,
      destinationFolder: destinationFolder,
      checksumShort: checksumShort,
      category: category,
      isStreamable: isStreamable,
      isVaulted: isVaulted,
      burnAfterMinutes: burnAfterMinutes,
      preservedExifDate: preservedExifDate,
      aiSafetyScore: aiSafetyScore,
      aiNote: aiNote ?? this.aiNote,
      microBundledCount: microBundledCount,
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
