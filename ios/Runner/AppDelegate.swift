import CoreImage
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
        let vaultDir = "\(docsDir)/turbodrop_vault"
        try? FileManager.default.createDirectory(atPath: vaultDir, withIntermediateDirectories: true)
        result([
          "osName": "iOS \(UIDevice.current.systemVersion) (\(UIDevice.current.model))",
          "supportsBluetoothApkShare": false,
          "supportsSplitApkAndObb": false,
          // iOS does not expose Android-style Wi-Fi Direct controls to third-party apps.
          "supportsWifiDirect5Ghz": false,
          "supportsWhatsAppLocalBackup": false,
          "supportsBiometricVault": hasBio,
          "defaultDownloadFolder": "\(docsDir)/TurboDrop",
          "vaultRootDir": vaultDir,
          "internalStorageRoot": docsDir,
          // This means access to the app sandbox, not unrestricted device storage.
          "hasStoragePermission": true
        ])

      case "getHardwareReadiness":
        // Conservative until native Network.framework discovery and permission
        // reporting are implemented. Never report a radio, hotspot, or permission
        // as ready merely because iOS does not expose a query for it.
        result([
          "storageGranted": true,
          "wifiEnabled": false,
          "wifiConnected": false,
          "bluetoothEnabled": false,
          "locationEnabled": false,
          "permissionsGranted": false,
          "hotspotActive": false,
          "hotspotSsid": "",
          "hotspotPassword": "",
          "localIp": ""
        ])

      case "generateQrPng":
        guard
          let args = call.arguments as? [String: Any],
          let dataStr = args["data"] as? String,
          let data = dataStr.data(using: .utf8),
          let filter = CIFilter(name: "CIQRCodeGenerator")
        else {
          result(nil)
          return
        }
        filter.setValue(data, forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let outputImage = filter.outputImage else {
          result(nil)
          return
        }
        let targetSize = CGFloat((args["size"] as? Int) ?? 480)
        let scale = max(1.0, targetSize / outputImage.extent.size.width)
        let scaled = outputImage.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let ciCtx = CIContext()
        if let cgImg = ciCtx.createCGImage(scaled, from: scaled.extent),
           let png = UIImage(cgImage: cgImg).pngData() {
          result(FlutterStandardTypedData(bytes: png))
        } else {
          result(nil)
        }

      case "authenticateBiometric":
        let args = call.arguments as? [String: Any]
        let reason = (args?["subtitle"] as? String) ?? "Unlock TurboDrop Encrypted Vault"
        let ctx = LAContext()
        ctx.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) { ok, _ in
          DispatchQueue.main.async { result(ok) }
        }

      case "shareAppViaBluetooth":
        result("fallback_qr")

      case "prioritizeWifi5Ghz":
        // iOS does not allow third-party apps to force a Wi-Fi band.
        result(false)

      case "requestStoragePermissions", "requestTransferPermissions":
        // Permission-specific pickers and prompts must be implemented before
        // reporting success. App sandbox access alone is not broad storage access.
        result(false)

      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }
}
