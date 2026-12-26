package com.turbodrop.turbodrop

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.net.wifi.WifiManager
import android.os.Build
import android.os.Environment
import androidx.core.content.FileProvider
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File

class MainActivity : FlutterActivity() {
    companion object {
        private const val CHANNEL = "com.turbodrop/native"
        private const val REQ_PICK_FOLDER = 9401
    }

    private var pendingFolderResult: MethodChannel.Result? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "getDeviceCapabilities" -> {
                        val wifi = applicationContext.getSystemService(Context.WIFI_SERVICE) as? WifiManager
                        val supports5Ghz = try {
                            wifi?.is5GHzBandSupported == true
                        } catch (_: Throwable) {
                            true
                        }
                        val downloadsDir = File(
                            Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DOWNLOADS),
                            "TurboDrop"
                        )
                        result.success(
                            mapOf(
                                "osName" to "Android ${Build.VERSION.RELEASE} (${Build.MODEL})",
                                "supportsBluetoothApkShare" to true,
                                "supportsSplitApkAndObb" to true,
                                "supportsWifiDirect5Ghz" to supports5Ghz,
                                "supportsWhatsAppLocalBackup" to true,
                                "supportsBiometricVault" to (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P),
                                "defaultDownloadFolder" to downloadsDir.absolutePath
                            )
                        )
                    }

                    "shareAppViaBluetooth" -> {
                        try {
                            val srcApk = File(applicationInfo.sourceDir)
                            val outApk = File(cacheDir, "TurboDrop.apk")
                            srcApk.copyTo(outApk, overwrite = true)

                            val uri = FileProvider.getUriForFile(
                                this,
                                "${packageName}.fileprovider",
                                outApk
                            )
                            val btIntent = Intent(Intent.ACTION_SEND).apply {
                                type = "application/vnd.android.package-archive"
                                putExtra(Intent.EXTRA_STREAM, uri)
                                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                                setPackage("com.android.bluetooth")
                            }
                            try {
                                startActivity(btIntent)
                            } catch (_: Throwable) {
                                // Fallback to system chooser if vendor uses a custom Bluetooth package.
                                val chooser = Intent.createChooser(
                                    Intent(Intent.ACTION_SEND).apply {
                                        type = "application/vnd.android.package-archive"
                                        putExtra(Intent.EXTRA_STREAM, uri)
                                        addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                                    },
                                    "Send TurboDrop APK via Bluetooth"
                                )
                                startActivity(chooser)
                            }
                            result.success("bluetooth_intent_launched")
                        } catch (e: Throwable) {
                            result.success("fallback_qr")
                        }
                    }

                    "pickDestinationFolder" -> {
                        pendingFolderResult = result
                        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT_TREE).apply {
                            addFlags(
                                Intent.FLAG_GRANT_READ_URI_PERMISSION or
                                    Intent.FLAG_GRANT_WRITE_URI_PERMISSION or
                                    Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION
                            )
                        }
                        @Suppress("DEPRECATION")
                        startActivityForResult(intent, REQ_PICK_FOLDER)
                    }

                    "prioritizeWifi5Ghz" -> {
                        val wifi = applicationContext.getSystemService(Context.WIFI_SERVICE) as? WifiManager
                        val supported = try {
                            wifi?.is5GHzBandSupported == true
                        } catch (_: Throwable) {
                            true
                        }
                        result.success(supported)
                    }

                    else -> result.notImplemented()
                }
            }
    }

    @Deprecated("Handled for ACTION_OPEN_DOCUMENT_TREE folder picking")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == REQ_PICK_FOLDER) {
            val res = pendingFolderResult
            pendingFolderResult = null
            if (resultCode == Activity.RESULT_OK && data?.data != null) {
                val uri = data.data!!
                try {
                    contentResolver.takePersistableUriPermission(
                        uri,
                        Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION
                    )
                } catch (_: Throwable) {
                    // Persistable permission optional on some OEM ROMs.
                }
                res?.success(uri.toString())
            } else {
                res?.success(null)
            }
        }
    }
}
