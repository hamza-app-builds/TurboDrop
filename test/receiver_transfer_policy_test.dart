import 'package:flutter_test/flutter_test.dart';
import 'package:turbodrop/engine/receiver_transfer_policy.dart';

void main() {
  group('ReceiverStoragePolicy', () {
    test('requires full payload plus bounded reserve before first byte', () {
      final required = ReceiverStoragePolicy.requiredFreeBytes(
        totalBytes: 100 * 1024 * 1024,
        verifiedStagedBytes: 0,
      );
      expect(required, 108 * 1024 * 1024);
      expect(
        ReceiverStoragePolicy.hasEnoughSpace(
          availableBytes: required - 1,
          totalBytes: 100 * 1024 * 1024,
          verifiedStagedBytes: 0,
        ),
        isFalse,
      );
      expect(
        ReceiverStoragePolicy.hasEnoughSpace(
          availableBytes: required,
          totalBytes: 100 * 1024 * 1024,
          verifiedStagedBytes: 0,
        ),
        isTrue,
      );
    });

    test('resume preflight subtracts only previously verified bytes', () {
      final required = ReceiverStoragePolicy.requiredFreeBytes(
        totalBytes: 100 * 1024 * 1024,
        verifiedStagedBytes: 40 * 1024 * 1024,
      );
      expect(required, 68 * 1024 * 1024);
    });

    test('does not let unverified staged bytes satisfy the reserve', () {
      final required = ReceiverStoragePolicy.requiredFreeBytes(
        totalBytes: 20 * 1024 * 1024,
        verifiedStagedBytes: 20 * 1024 * 1024,
      );
      expect(required, 8 * 1024 * 1024);
    });
  });

  group('ReceiverConnectionPlan', () {
    test('offers discovery first, QR second and hotspot only as explicit fallback', () {
      final plan = ReceiverConnectionPlan();
      expect(plan.stage, ReceiverConnectionStage.nearbyDiscovery);
      expect(plan.showQr, isTrue);
      expect(plan.allowHotspotFallback, isFalse);
      expect(plan.startHotspotFallback(), isFalse);

      plan.finishNearbyDiscovery(peersFound: true);
      expect(plan.stage, ReceiverConnectionStage.qrPairing);
      expect(plan.showQr, isTrue);
      expect(plan.allowHotspotFallback, isFalse);
      expect(plan.startHotspotFallback(), isFalse);

      final fallbackPlan = ReceiverConnectionPlan();
      fallbackPlan.finishNearbyDiscovery(peersFound: false);
      expect(fallbackPlan.allowHotspotFallback, isTrue);
      expect(fallbackPlan.startHotspotFallback(), isTrue);
      expect(fallbackPlan.stage, ReceiverConnectionStage.localHotspot);
      expect(fallbackPlan.startHotspotFallback(), isFalse);
    });

    test('marks successful pairing as connected', () {
      final plan = ReceiverConnectionPlan();
      plan.finishNearbyDiscovery(peersFound: true);
      plan.markConnected();
      expect(plan.stage, ReceiverConnectionStage.connected);
    });
  });

  group('AppBundleTransferPolicy', () {
    const signer = '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef';

    test('recognizes only TurboDrop app bundle extension', () {
      expect(AppBundleTransferPolicy.isAppBundleName('org.demo.app.tdapp'), isTrue);
      expect(AppBundleTransferPolicy.isAppBundleName('org.demo.app.apk'), isFalse);
    });

    test('bundle integrity requires native verification, package identity and signer digest consistency', () {
      expect(
        AppBundleTransferPolicy.hasConsistentBundleIdentity(
          nativeIntegrityCheckPassed: true,
          packageName: 'org.example.reader',
          signerSha256: signer,
          apkCount: 3,
          obbCount: 1,
        ),
        isTrue,
      );
      expect(
        AppBundleTransferPolicy.hasConsistentBundleIdentity(
          nativeIntegrityCheckPassed: false,
          packageName: 'org.example.reader',
          signerSha256: signer,
          apkCount: 3,
          obbCount: 1,
        ),
        isFalse,
      );
      expect(
        AppBundleTransferPolicy.hasConsistentBundleIdentity(
          nativeIntegrityCheckPassed: true,
          packageName: '../malicious',
          signerSha256: signer,
          apkCount: 1,
          obbCount: 0,
        ),
        isFalse,
      );
      expect(
        AppBundleTransferPolicy.hasConsistentBundleIdentity(
          nativeIntegrityCheckPassed: true,
          packageName: 'org.example.reader',
          signerSha256: 'not-a-digest',
          apkCount: 1,
          obbCount: 0,
        ),
        isFalse,
      );
    });

    test('app bundles require an integrity check before vault routing', () {
      expect(
        AppBundleTransferPolicy.mayRouteToVault(
          isAppBundle: true,
          bundleIntegrityVerified: false,
        ),
        isFalse,
      );
      expect(
        AppBundleTransferPolicy.mayRouteToVault(
          isAppBundle: true,
          bundleIntegrityVerified: true,
        ),
        isTrue,
      );
      expect(
        AppBundleTransferPolicy.mayRouteToVault(
          isAppBundle: false,
          bundleIntegrityVerified: false,
        ),
        isTrue,
      );
    });
  });
}
