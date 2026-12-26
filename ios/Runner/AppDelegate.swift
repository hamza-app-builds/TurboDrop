import Flutter
import LocalAuthentication
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)

    let channel = FlutterMethodChannel(
      name: "com.turbodrop/native",
      binaryMessenger: engineBridge.applicationRegistrar.messenger()
    )

    channel.setMethodCallHandler { call, result in
      switch call.method {
      case "getDeviceCapabilities":
        let ctx = LAContext()
        var err: NSError?
        let hasBio = ctx.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &err)
        let docsDir = NSSearchPathForDirectoriesInDomains(.documentDirectory, .userDomainMask, true).first ?? "On My iPhone/TurboDrop"
        result([
          "osName": "iOS \(UIDevice.current.systemVersion) (\(UIDevice.current.model))",
          "supportsBluetoothApkShare": false,
          "supportsSplitApkAndObb": false,
          "supportsWifiDirect5Ghz": true,
          "supportsWhatsAppLocalBackup": false,
          "supportsBiometricVault": hasBio,
          "defaultDownloadFolder": "\(docsDir)/TurboDrop"
        ])
      case "shareAppViaBluetooth":
        // Apple iOS blocks APK/IPA Bluetooth sharing; Flutter gracefully opens Web Drop QR.
        result("fallback_qr")
      case "prioritizeWifi5Ghz":
        result(true)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }
}
