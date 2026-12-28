/// Shared safety decisions for receiver preflight and Android app bundles.
class ReceiverStoragePolicy {
  const ReceiverStoragePolicy._();

  static int requiredFreeBytes({
    required int totalBytes,
    required int verifiedStagedBytes,
  }) {
    final remaining = (totalBytes - verifiedStagedBytes).clamp(0, totalBytes).toInt();
    final reserve = (totalBytes ~/ 50).clamp(8 * 1024 * 1024, 64 * 1024 * 1024).toInt();
    return remaining + reserve;
  }

  static bool hasEnoughSpace({
    required int availableBytes,
    required int totalBytes,
    required int verifiedStagedBytes,
  }) =>
      availableBytes >= requiredFreeBytes(
        totalBytes: totalBytes,
        verifiedStagedBytes: verifiedStagedBytes,
      );
}

class AppBundleTransferPolicy {
  const AppBundleTransferPolicy._();

  static bool isAppBundleName(String fileName) =>
      fileName.toLowerCase().endsWith('.tdapp');

  static bool hasConsistentBundleIdentity({
    required bool nativeIntegrityCheckPassed,
    required String packageName,
    required String signerSha256,
    required int apkCount,
    required int obbCount,
  }) {
    return nativeIntegrityCheckPassed &&
        RegExp(r'^[A-Za-z][A-Za-z0-9_]*([.][A-Za-z][A-Za-z0-9_]*)+$')
            .hasMatch(packageName) &&
        RegExp(r'^[a-fA-F0-9]{64}(,[a-fA-F0-9]{64})*$')
            .hasMatch(signerSha256) &&
        apkCount > 0 &&
        obbCount >= 0;
  }

  static bool mayRouteToVault({
    required bool isAppBundle,
    required bool bundleIntegrityVerified,
  }) =>
      !isAppBundle || bundleIntegrityVerified;
}

enum ReceiverConnectionStage {
  nearbyDiscovery,
  qrPairing,
  localHotspot,
  connected,
}

/// Enforces the intended fallback order without auto-starting a hotspot.
class ReceiverConnectionPlan {
  ReceiverConnectionStage _stage = ReceiverConnectionStage.nearbyDiscovery;
  bool _nearbyPeerFound = false;

  ReceiverConnectionStage get stage => _stage;
  // The receiver QR is visible immediately; this stage only gates hotspot fallback.
  bool get showQr => _stage != ReceiverConnectionStage.connected;
  bool get allowHotspotFallback =>
      _stage == ReceiverConnectionStage.qrPairing && !_nearbyPeerFound;

  void finishNearbyDiscovery({required bool peersFound}) {
    if (_stage == ReceiverConnectionStage.nearbyDiscovery) {
      _nearbyPeerFound = peersFound;
      _stage = ReceiverConnectionStage.qrPairing;
    }
  }

  bool startHotspotFallback() {
    if (!allowHotspotFallback) return false;
    _stage = ReceiverConnectionStage.localHotspot;
    return true;
  }

  void markConnected() {
    _stage = ReceiverConnectionStage.connected;
  }
}
