package com.turbodrop.turbodrop

import android.Manifest
import android.app.Activity
import android.bluetooth.BluetoothAdapter
import android.bluetooth.BluetoothManager
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.ApplicationInfo
import android.content.pm.PackageManager
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Rect
import android.graphics.drawable.AdaptiveIconDrawable
import android.graphics.drawable.Drawable
import android.graphics.Color
import android.location.LocationManager
import android.media.MediaScannerConnection
import android.net.ConnectivityManager
import android.net.LinkProperties
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.net.Uri
import android.net.wifi.SoftApConfiguration
import android.net.wifi.WifiManager
import android.net.wifi.WifiNetworkSpecifier
import android.os.Build
import android.os.BatteryManager
import android.os.PowerManager
import android.util.LruCache
import android.os.Environment
import android.os.Handler
import android.os.Looper
import android.os.StatFs
import android.provider.ContactsContract
import android.provider.MediaStore
import android.provider.Settings
import android.view.WindowManager
import android.webkit.MimeTypeMap
import androidx.biometric.BiometricManager
import androidx.biometric.BiometricPrompt
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import androidx.core.content.FileProvider
import com.google.zxing.BarcodeFormat
import com.google.zxing.EncodeHintType
import com.google.zxing.integration.android.IntentIntegrator
import com.google.zxing.qrcode.QRCodeWriter
import com.google.zxing.qrcode.decoder.ErrorCorrectionLevel
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.FileInputStream
import java.net.Inet4Address
import java.net.NetworkInterface
import java.security.MessageDigest
import java.util.UUID
import java.util.concurrent.Executors
import java.util.zip.ZipEntry
import java.util.zip.ZipInputStream
import java.util.zip.ZipOutputStream
import org.json.JSONArray
import org.json.JSONObject

class MainActivity : FlutterFragmentActivity() {
    companion object {
        private const val CHANNEL = "com.turbodrop/native"
        private const val REQ_PICK_FOLDER = 9401
        private const val REQ_STORAGE_PERMS = 9402
        private const val REQ_PICK_FILES = 9403
        private const val REQ_TRANSFER_PERMS = 9404
        private const val REQ_ENABLE_BT = 9405
        private const val REQ_CAMERA_PERM = 9406
        private const val REQ_BT_CONNECT_PERM = 9407
    }

    private var pendingFolderResult: MethodChannel.Result? = null
    private var pendingPermResult: MethodChannel.Result? = null
    private var pendingFilesResult: MethodChannel.Result? = null
    private var pendingTransferPermResult: MethodChannel.Result? = null
    private var pendingBtResult: MethodChannel.Result? = null
    private var pendingQrResult: MethodChannel.Result? = null
    private var pendingCameraPermResult: MethodChannel.Result? = null
    // True only for the explicit file-browser all-files flow; the plain
    // media-permission flow must never escalate to all-files settings.
    private var storageFlowWantsAllFiles: Boolean = false
    // True while the all-files-access settings screen is open; the
    // pending storage-permission result resolves in onResume.
    private var awaitingAllFilesSettings: Boolean = false

    private var multicastLock: WifiManager.MulticastLock? = null
    private var hotspotReservation: WifiManager.LocalOnlyHotspotReservation? = null
    private var hotspotSsid: String = ""
    private var hotspotPass: String = ""
    private var activeHotspotCallback: ConnectivityManager.NetworkCallback? = null

    private val ioExecutor = Executors.newSingleThreadExecutor()
    private val mainHandler = Handler(Looper.getMainLooper())

    // Small PNGs only (<=192px). 4 MiB bounds icon memory while scrolling
    // hundreds of installed apps; entries are loaded lazily per visible row.
    private val appIconCache = object : LruCache<String, ByteArray>(4 * 1024 * 1024) {
        override fun sizeOf(key: String, value: ByteArray): Int = value.size
    }

    private fun acquireMulticastLock() {
        try {
            if (multicastLock == null) {
                val wifi = applicationContext.getSystemService(Context.WIFI_SERVICE) as? WifiManager
                multicastLock = wifi?.createMulticastLock("turbodrop_radar_lock")?.apply {
                    setReferenceCounted(false)
                }
            }
            if (multicastLock?.isHeld == false) {
                multicastLock?.acquire()
            }
        } catch (_: Throwable) {}
    }

    private fun releaseHotspot() {
        val reservation = hotspotReservation
        hotspotReservation = null
        hotspotSsid = ""
        hotspotPass = ""
        try {
            reservation?.close()
        } catch (_: Throwable) {}
    }

    /**
     * Single idempotent owner for the process-level Wi-Fi binding and its
     * ConnectivityManager callback. Clear the field before unregistering so
     * repeated cleanup (onLost + onDestroy, timeout + explicit disconnect)
     * cannot unregister the same callback twice or retain a stale reference.
     */
    private fun releaseNetworkBinding() {
        val callback = activeHotspotCallback
        activeHotspotCallback = null
        val cm = getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
        try {
            if (callback != null) cm?.unregisterNetworkCallback(callback)
        } catch (_: Throwable) {}
        try {
            cm?.bindProcessToNetwork(null)
        } catch (_: Throwable) {}
    }

    /** Idempotent terminal cleanup for all Activity-owned network resources. */
    private fun cleanupNetworkResources() {
        releaseHotspot()
        releaseNetworkBinding()
        val lock = multicastLock
        multicastLock = null
        try {
            if (lock?.isHeld == true) lock.release()
        } catch (_: Throwable) {}
    }

    /**
     * T1: bind process sockets to Wi-Fi/Ethernet (never cellular).
     * When [peerIp] is known, prefer the local network whose own IPv4
     * address shares the peer's /24: with both a router Wi-Fi and a
     * hotspot-specifier Wi-Fi present, picking the first Wi-Fi network
     * can bind to the wrong one and make the peer unreachable.
     */
    private fun bindToLocalNetwork(peerIp: String = ""): Boolean {
        return try {
            val cm = getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
                ?: return false
            val locals = cm.allNetworks.filter { network ->
                val caps = cm.getNetworkCapabilities(network)
                caps != null && (caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) ||
                    caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET))
            }
            if (locals.isEmpty()) return false
            val peerPrefix = peerIp.substringBeforeLast('.', "")
            val chosen = if (peerPrefix.isNotEmpty()) {
                locals.firstOrNull { network ->
                    val props: LinkProperties? = cm.getLinkProperties(network)
                    props?.linkAddresses?.any { link ->
                        val host = link.address?.hostAddress ?: ""
                        host.substringBeforeLast('.', "") == peerPrefix
                    } == true
                } ?: locals.first()
            } else {
                locals.first()
            }
            cm.bindProcessToNetwork(chosen)
        } catch (_: Throwable) {
            false
        }
    }

    override fun onDestroy() {
        cleanupNetworkResources()
        ioExecutor.shutdownNow()
        super.onDestroy()
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        acquireMulticastLock()

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "setTransferForegroundService" -> {
                        val enabled = call.argument<Boolean>("enabled") ?: false
                        val serviceIntent = Intent(this, TransferForegroundService::class.java)
                        try {
                            if (enabled) {
                                // Notification permission is asked only when
                                // a transfer actually starts (Android 13+),
                                // never at startup/pairing. Fire-and-forget:
                                // the foreground service still starts if the
                                // user declines.
                                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
                                    ContextCompat.checkSelfPermission(
                                        this, Manifest.permission.POST_NOTIFICATIONS
                                    ) != PackageManager.PERMISSION_GRANTED
                                ) {
                                    ActivityCompat.requestPermissions(
                                        this,
                                        arrayOf(Manifest.permission.POST_NOTIFICATIONS),
                                        REQ_TRANSFER_PERMS
                                    )
                                }
                                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                                    ContextCompat.startForegroundService(this, serviceIntent)
                                } else {
                                    startService(serviceIntent)
                                }
                            } else {
                                stopService(serviceIntent)
                            }
                            result.success(true)
                        } catch (error: Throwable) {
                            result.success(false)
                        }
                    }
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
                        val vaultDir = File(filesDir, "turbodrop_vault")
                        if (!vaultDir.exists()) vaultDir.mkdirs()
                        File(vaultDir, ".nomedia").apply { if (!exists()) createNewFile() }

                        result.success(
                            mapOf(
                                "osName" to "Android ${Build.VERSION.RELEASE} (${Build.MODEL})",
                                "supportsBluetoothApkShare" to true,
                                "supportsSplitApkAndObb" to true,
                                "supportsWifiDirect5Ghz" to supports5Ghz,
                                "supportsWhatsAppLocalBackup" to true,
                                "supportsBiometricVault" to canUseBiometrics(),
                                "defaultDownloadFolder" to downloadsDir.absolutePath,
                                "vaultRootDir" to vaultDir.absolutePath,
                                "internalStorageRoot" to Environment.getExternalStorageDirectory().absolutePath,
                                // Browse-capable access for the file manager.
                                // A media-only grant does NOT make
                                // File.listFiles() work on Android 11+.
                                "hasStoragePermission" to hasAllFilesAccess(),
                                "hasAllFilesAccess" to hasAllFilesAccess(),
                                "hasMediaPermission" to hasMediaPermission()
                            )
                        )
                    }

                    "getDeviceTelemetry" -> {
                        val batteryManager = getSystemService(Context.BATTERY_SERVICE) as? BatteryManager
                        val batteryLevel = batteryManager?.getIntProperty(BatteryManager.BATTERY_PROPERTY_CAPACITY) ?: -1
                        val batteryIntent = registerReceiver(null, IntentFilter(Intent.ACTION_BATTERY_CHANGED))
                        val temperatureTenths = batteryIntent?.getIntExtra(BatteryManager.EXTRA_TEMPERATURE, -1) ?: -1
                        val thermalStatus = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                            (getSystemService(Context.POWER_SERVICE) as? PowerManager)?.currentThermalStatus ?: -1
                        } else {
                            -1
                        }
                        val thermalPressure = when (thermalStatus) {
                            PowerManager.THERMAL_STATUS_LIGHT -> 0.2
                            PowerManager.THERMAL_STATUS_MODERATE -> 0.4
                            PowerManager.THERMAL_STATUS_SEVERE -> 0.7
                            PowerManager.THERMAL_STATUS_CRITICAL -> 0.9
                            PowerManager.THERMAL_STATUS_EMERGENCY,
                            PowerManager.THERMAL_STATUS_SHUTDOWN -> 1.0
                            else -> 0.0
                        }
                        val thermalState = when (thermalStatus) {
                            PowerManager.THERMAL_STATUS_NONE -> "nominal"
                            PowerManager.THERMAL_STATUS_LIGHT -> "light"
                            PowerManager.THERMAL_STATUS_MODERATE -> "moderate"
                            PowerManager.THERMAL_STATUS_SEVERE -> "severe"
                            PowerManager.THERMAL_STATUS_CRITICAL -> "critical"
                            PowerManager.THERMAL_STATUS_EMERGENCY -> "emergency"
                            PowerManager.THERMAL_STATUS_SHUTDOWN -> "shutdown"
                            else -> "unavailable"
                        }
                        result.success(
                            mapOf(
                                "batteryPercent" to if (batteryLevel in 0..100) batteryLevel else null,
                                "batteryTemperatureC" to if (temperatureTenths >= 0) temperatureTenths / 10.0 else null,
                                "thermalPressure" to thermalPressure,
                                "thermalState" to thermalState
                            )
                        )
                    }

                    // ===================== AUTO-READINESS & HARDWARE ACTIVATION =====================
                    "getHardwareReadiness" -> {
                        result.success(readHardwareReadiness())
                    }

                    "requestTransferPermissions" -> {
                        // Least privilege: pairing needs only nearby-Wi-Fi
                        // discovery. Camera is requested only when the QR
                        // scanner is opened, Bluetooth only for the
                        // Bluetooth invite, storage only in the file
                        // browser. Android 13+ uses NEARBY_WIFI_DEVICES
                        // (neverForLocation); location exists only on
                        // Android 12 and below (manifest maxSdkVersion=32),
                        // so it is never requested on current devices.
                        val needed = mutableListOf<String>()
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                            if (ContextCompat.checkSelfPermission(this, Manifest.permission.NEARBY_WIFI_DEVICES) != PackageManager.PERMISSION_GRANTED) {
                                needed.add(Manifest.permission.NEARBY_WIFI_DEVICES)
                            }
                        } else if (ContextCompat.checkSelfPermission(this, Manifest.permission.ACCESS_FINE_LOCATION) != PackageManager.PERMISSION_GRANTED) {
                            needed.add(Manifest.permission.ACCESS_FINE_LOCATION)
                        }
                        if (needed.isEmpty()) {
                            result.success(true)
                        } else {
                            pendingTransferPermResult = result
                            ActivityCompat.requestPermissions(this, needed.toTypedArray(), REQ_TRANSFER_PERMS)
                        }
                    }

                    "requestCameraPermission" -> {
                        // On-demand only: called right before opening the
                        // QR scanner, with the reason shown in the UI.
                        if (ContextCompat.checkSelfPermission(this, Manifest.permission.CAMERA) == PackageManager.PERMISSION_GRANTED) {
                            result.success(true)
                        } else {
                            pendingCameraPermResult?.success(false)
                            pendingCameraPermResult = result
                            ActivityCompat.requestPermissions(
                                this,
                                arrayOf(Manifest.permission.CAMERA),
                                REQ_CAMERA_PERM
                            )
                        }
                    }

                    "enableWifi" -> {
                        try {
                            val wifi = applicationContext.getSystemService(Context.WIFI_SERVICE) as? WifiManager
                            if (wifi?.isWifiEnabled == true) {
                                result.success(true)
                            } else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                                startActivity(Intent(Settings.Panel.ACTION_WIFI))
                                result.success(true)
                            } else {
                                @Suppress("DEPRECATION")
                                wifi?.isWifiEnabled = true
                                result.success(true)
                            }
                        } catch (_: Throwable) {
                            try {
                                startActivity(Intent(Settings.ACTION_WIFI_SETTINGS))
                            } catch (_: Throwable) {}
                            result.success(false)
                        }
                    }

                    "enableBluetooth" -> {
                        // On-demand only (Bluetooth invite tap). Android 12+
                        // requires BLUETOOTH_CONNECT for the enable dialog;
                        // ask for it here, never during Wi-Fi pairing.
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S &&
                            ContextCompat.checkSelfPermission(this, Manifest.permission.BLUETOOTH_CONNECT) != PackageManager.PERMISSION_GRANTED
                        ) {
                            pendingBtResult?.success(false)
                            pendingBtResult = result
                            ActivityCompat.requestPermissions(
                                this,
                                arrayOf(Manifest.permission.BLUETOOTH_CONNECT),
                                REQ_BT_CONNECT_PERM
                            )
                        } else {
                            launchBluetoothEnable(result)
                        }
                    }

                    "enableLocation" -> {
                        try {
                            if (isLocationServiceEnabled()) {
                                result.success(true)
                            } else {
                                startActivity(Intent(Settings.ACTION_LOCATION_SOURCE_SETTINGS))
                                result.success(false)
                            }
                        } catch (_: Throwable) {
                            result.success(false)
                        }
                    }

                    "startLocalHotspot" -> {
                        startProgrammaticLocalHotspot(result)
                    }

                    "stopLocalHotspot" -> {
                        releaseHotspot()
                        releaseNetworkBinding()
                        result.success(true)
                    }

                    "bindToLocalNetwork" -> {
                        val peerIp = call.argument<String>("peerIp") ?: ""
                        result.success(bindToLocalNetwork(peerIp))
                    }

                    "releaseNetworkBinding" -> {
                        releaseNetworkBinding()
                        result.success(true)
                    }

                    "disconnectFromHotspot" -> {
                        releaseNetworkBinding()
                        result.success(true)
                    }

                    "connectToHotspot" -> {
                        val ssid = call.argument<String>("ssid") ?: ""
                        val pass = call.argument<String>("password") ?: ""
                        connectToWifiHotspot(ssid, pass, result)
                    }

                    // ===================== REAL ISO-18004 QR GENERATOR & CAMERA SCANNER =====================
                    "generateQrPng" -> {
                        val data = call.argument<String>("data") ?: ""
                        val size = (call.argument<Int>("size") ?: 480).coerceIn(160, 1024)
                        ioExecutor.execute {
                            val bytes = renderQrPngBytes(data, size)
                            runOnUiThread { result.success(bytes) }
                        }
                    }

                    "scanQrCode" -> {
                        val prompt = call.argument<String>("prompt")
                            ?: "وجّه الكاميرا نحو باركود TurboDrop للربط الفوري"
                        if (pendingQrResult != null) {
                            result.success(null)
                        } else {
                            pendingQrResult = result
                            try {
                                val integrator = IntentIntegrator(this).apply {
                                    setCaptureActivity(QrCaptureActivity::class.java)
                                    setDesiredBarcodeFormats(IntentIntegrator.QR_CODE)
                                    setPrompt(prompt)
                                    setBeepEnabled(true)
                                    // Do not lock orientation: tablets and
                                    // foldables may present the QR in
                                    // landscape, and a locked portrait
                                    // preview can rotate/crop the code.
                                    setOrientationLocked(false)
                                    setCameraId(0)
                                    setBarcodeImageEnabled(false)
                                    setTimeout(120_000)
                                }
                                integrator.initiateScan()
                            } catch (_: Throwable) {
                                pendingQrResult = null
                                result.success(null)
                            }
                        }
                    }

                    // ===================== REAL STORAGE, FOLDERS, MEDIA & VAULT =====================
                    "createDirectory" -> {
                        val parentPath = call.argument<String>("parentPath")
                            ?: Environment.getExternalStorageDirectory().absolutePath
                        val folderName = (call.argument<String>("folderName") ?: "").trim()
                        ioExecutor.execute {
                            val cleanName = folderName.replace(Regex("[\\\\/:*?\"<>|]"), "_")
                            if (cleanName.isEmpty()) {
                                runOnUiThread { result.success(null) }
                                return@execute
                            }
                            try {
                                val target = File(parentPath, cleanName)
                                val ok = target.exists() || target.mkdirs()
                                runOnUiThread {
                                    result.success(if (ok) target.absolutePath else null)
                                }
                            } catch (_: Throwable) {
                                runOnUiThread { result.success(null) }
                            }
                        }
                    }

                    "requestStoragePermissions" -> {
                        // Media-only runtime permission. This path must
                        // never open the all-files-access settings screen.
                        requestStoragePermissionsFlow(result, wantAllFiles = false)
                    }

                    "requestAllFilesAccess" -> {
                        // Explicit file-browser opt-in only: the user tapped
                        // "Allow" to browse device-storage + SD-card folders.
                        requestStoragePermissionsFlow(result, wantAllFiles = true)
                    }

                    "getStorageVolumes" -> {
                        ioExecutor.execute {
                            val volumes = StorageVolumes.list(applicationContext)
                            runOnUiThread { result.success(volumes) }
                        }
                    }

                    "getStorageOverview" -> {
                        ioExecutor.execute {
                            val overview = computeStorageOverview()
                            runOnUiThread { result.success(overview) }
                        }
                    }

                    "listMediaItems" -> {
                        val category = call.argument<String>("category") ?: "photos"
                        val limit = call.argument<Int>("limit") ?: 150
                        ioExecutor.execute {
                            val items = queryMediaItems(category, limit)
                            runOnUiThread { result.success(items) }
                        }
                    }

                    "listInstalledApps" -> {
                        ioExecutor.execute {
                            val apps = queryInstalledUserApps()
                            runOnUiThread { result.success(apps) }
                        }
                    }

                    "getAppIcon" -> {
                        val packageName = call.argument<String>("packageName") ?: ""
                        val apkPath = call.argument<String>("apkPath") ?: ""
                        val sizePx = call.argument<Int>("sizePx") ?: 96
                        ioExecutor.execute {
                            val icon = loadAppIconPng(packageName, apkPath, sizePx)
                            runOnUiThread { result.success(icon) }
                        }
                    }

                    "exportInstalledAppBundle" -> {
                        val packageName = call.argument<String>("packageName") ?: ""
                        ioExecutor.execute {
                            val exported = exportInstalledAppBundle(packageName)
                            runOnUiThread { result.success(exported) }
                        }
                    }

                    "verifyReceivedAppBundle" -> {
                        val path = call.argument<String>("path") ?: ""
                        ioExecutor.execute {
                            val verification = verifyReceivedAppBundle(path)
                            runOnUiThread { result.success(verification) }
                        }
                    }

                    "getAvailableStorageBytes" -> {
                        val path = call.argument<String>("path") ?: filesDir.absolutePath
                        ioExecutor.execute {
                            val available = try {
                                val target = File(path).let { if (it.exists()) it else it.parentFile ?: filesDir }
                                android.os.StatFs(target.absolutePath).availableBytes
                            } catch (_: Throwable) { -1L }
                            runOnUiThread { result.success(available) }
                        }
                    }

                    "listDirectory" -> {
                        val path = call.argument<String>("path")
                            ?: Environment.getExternalStorageDirectory().absolutePath
                        ioExecutor.execute {
                            val entries = readDirectoryEntries(path)
                            runOnUiThread { result.success(entries) }
                        }
                    }

                    "openSystemFilePicker" -> {
                        pendingFilesResult = result
                        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
                            addCategory(Intent.CATEGORY_OPENABLE)
                            type = "*/*"
                            putExtra(Intent.EXTRA_ALLOW_MULTIPLE, true)
                        }
                        @Suppress("DEPRECATION")
                        startActivityForResult(intent, REQ_PICK_FILES)
                    }

                    "authenticateBiometric" -> {
                        val title = call.argument<String>("title") ?: "TurboDrop Vault"
                        val subtitle = call.argument<String>("subtitle") ?: "افتح الخزنة بالبصمة"
                        showBiometricPrompt(title, subtitle, result)
                    }

                    "setScreenSecurity" -> {
                        val enabled = call.argument<Boolean>("enabled") ?: false
                        runOnUiThread {
                            if (enabled) {
                                window.setFlags(
                                    WindowManager.LayoutParams.FLAG_SECURE,
                                    WindowManager.LayoutParams.FLAG_SECURE
                                )
                            } else {
                                window.clearFlags(WindowManager.LayoutParams.FLAG_SECURE)
                            }
                        }
                        result.success(true)
                    }

                    "openPrivateMediaPlayer" -> {
                        val url = call.argument<String>("streamUrl")
                        val title = call.argument<String>("title") ?: "Private Media"
                        val isAudio = call.argument<Boolean>("isAudio") ?: false
                        if (url.isNullOrEmpty()) {
                            result.success(false)
                        } else {
                            val i = Intent(this, PrivateMediaActivity::class.java).apply {
                                putExtra("streamUrl", url)
                                putExtra("title", title)
                                putExtra("isAudio", isAudio)
                                putExtra("secure", true)
                            }
                            startActivity(i)
                            result.success(true)
                        }
                    }

                    "playBuiltInMedia" -> {
                        val filePath = call.argument<String>("filePath") ?: ""
                        val title = call.argument<String>("title") ?: File(filePath).name
                        val isAudio = call.argument<Boolean>("isAudio") ?: false
                        val file = File(filePath)
                        if (filePath.isEmpty() || !file.exists()) {
                            result.success(false)
                        } else {
                            val i = Intent(this, PrivateMediaActivity::class.java).apply {
                                putExtra("filePath", file.absolutePath)
                                putExtra("title", title)
                                putExtra("isAudio", isAudio)
                                putExtra("secure", false)
                            }
                            startActivity(i)
                            result.success(true)
                        }
                    }

                    "openFileExternal" -> {
                        val filePath = call.argument<String>("filePath") ?: ""
                        val file = File(filePath)
                        if (filePath.isEmpty() || !file.exists()) {
                            result.success(false)
                        } else {
                            try {
                                val uri = providerUriFor(file)
                                val ext = file.extension.lowercase()
                                val mime = MimeTypeMap.getSingleton()
                                    .getMimeTypeFromExtension(ext) ?: "*/*"
                                val viewIntent = Intent(Intent.ACTION_VIEW).apply {
                                    setDataAndType(uri, mime)
                                    addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                                }
                                startActivity(Intent.createChooser(viewIntent, "فتح الملف باستخدام"))
                                result.success(true)
                            } catch (_: Throwable) {
                                result.success(false)
                            }
                        }
                    }

                    "installApk" -> {
                        val filePath = call.argument<String>("filePath") ?: ""
                        val file = File(filePath)
                        if (filePath.isEmpty() || !file.exists()) {
                            result.success("file_not_found")
                        } else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O &&
                            !packageManager.canRequestPackageInstalls()
                        ) {
                            try {
                                val permIntent = Intent(
                                    Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                                    Uri.parse("package:$packageName")
                                )
                                startActivity(permIntent)
                                result.success("permission_requested")
                            } catch (_: Throwable) {
                                result.success("failed")
                            }
                        } else {
                            try {
                                val uri = providerUriFor(file)
                                val installIntent = Intent(Intent.ACTION_VIEW).apply {
                                    setDataAndType(uri, "application/vnd.android.package-archive")
                                    addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                                }
                                startActivity(installIntent)
                                result.success("launched")
                            } catch (_: Throwable) {
                                result.success("failed")
                            }
                        }
                    }

                    "shareFileExternal" -> {
                        val filePath = call.argument<String>("filePath") ?: ""
                        val file = File(filePath)
                        if (filePath.isEmpty() || !file.exists()) {
                            result.success(false)
                        } else {
                            try {
                                val uri = providerUriFor(file)
                                val ext = file.extension.lowercase()
                                val mime = MimeTypeMap.getSingleton()
                                    .getMimeTypeFromExtension(ext) ?: "*/*"
                                val shareIntent = Intent(Intent.ACTION_SEND).apply {
                                    type = mime
                                    putExtra(Intent.EXTRA_STREAM, uri)
                                    addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                                }
                                startActivity(Intent.createChooser(shareIntent, "مشاركة الملف"))
                                result.success(true)
                            } catch (_: Throwable) {
                                result.success(false)
                            }
                        }
                    }

                    "computeFileSha256" -> {
                        val filePath = call.argument<String>("filePath") ?: ""
                        ioExecutor.execute {
                            try {
                                val f = File(filePath)
                                if (!f.exists() || f.isDirectory) {
                                    runOnUiThread { result.success(null) }
                                    return@execute
                                }
                                val md = MessageDigest.getInstance("SHA-256")
                                val buf = ByteArray(128 * 1024)
                                FileInputStream(f).use { fis ->
                                    var n = fis.read(buf)
                                    while (n > 0) {
                                        md.update(buf, 0, n)
                                        n = fis.read(buf)
                                    }
                                }
                                val hex = md.digest().joinToString("") { "%02x".format(it) }
                                runOnUiThread { result.success(hex) }
                            } catch (_: Throwable) {
                                runOnUiThread { result.success(null) }
                            }
                        }
                    }

                    "exportContactsToVcf" -> {
                        if (ContextCompat.checkSelfPermission(
                                this,
                                Manifest.permission.READ_CONTACTS
                            ) != PackageManager.PERMISSION_GRANTED
                        ) {
                            ActivityCompat.requestPermissions(
                                this,
                                arrayOf(Manifest.permission.READ_CONTACTS),
                                REQ_TRANSFER_PERMS
                            )
                            result.success(mapOf("ok" to false, "error" to "permission_requested"))
                            return@setMethodCallHandler
                        }
                        ioExecutor.execute {
                            try {
                                val sb = StringBuilder()
                                var count = 0
                                val seen = HashSet<String>()
                                val projection = arrayOf(
                                    ContactsContract.CommonDataKinds.Phone.DISPLAY_NAME,
                                    ContactsContract.CommonDataKinds.Phone.NUMBER
                                )
                                contentResolver.query(
                                    ContactsContract.CommonDataKinds.Phone.CONTENT_URI,
                                    projection,
                                    null,
                                    null,
                                    "${ContactsContract.CommonDataKinds.Phone.DISPLAY_NAME} ASC"
                                )?.use { cursor ->
                                    val nameIdx = cursor.getColumnIndex(ContactsContract.CommonDataKinds.Phone.DISPLAY_NAME)
                                    val numIdx = cursor.getColumnIndex(ContactsContract.CommonDataKinds.Phone.NUMBER)
                                    while (cursor.moveToNext()) {
                                        val name = (if (nameIdx >= 0) cursor.getString(nameIdx) else "")?.trim() ?: ""
                                        val num = (if (numIdx >= 0) cursor.getString(numIdx) else "")?.trim() ?: ""
                                        if (num.isEmpty()) continue
                                        val dedupKey = "${name.lowercase()}|${num.replace(Regex("[\\s\\-()]"), "")}"
                                        if (!seen.add(dedupKey)) continue
                                        sb.append("BEGIN:VCARD\r\n")
                                        sb.append("VERSION:3.0\r\n")
                                        sb.append("FN:${if (name.isEmpty()) num else name}\r\n")
                                        sb.append("TEL;TYPE=CELL:$num\r\n")
                                        sb.append("END:VCARD\r\n")
                                        count++
                                    }
                                }
                                val outFile = File(cacheDir, "TurboDrop_Contacts.vcf")
                                outFile.writeText(sb.toString(), Charsets.UTF_8)
                                runOnUiThread {
                                    result.success(
                                        mapOf(
                                            "ok" to true,
                                            "path" to outFile.absolutePath,
                                            "count" to count,
                                            "sizeBytes" to outFile.length()
                                        )
                                    )
                                }
                            } catch (t: Throwable) {
                                runOnUiThread {
                                    result.success(mapOf("ok" to false, "error" to (t.message ?: "Export failed")))
                                }
                            }
                        }
                    }

                    "deleteOriginalAndRefreshGallery" -> {
                        val path = call.argument<String>("path") ?: ""
                        ioExecutor.execute {
                            var deleted = false
                            try {
                                val f = File(path)
                                if (f.exists()) deleted = f.delete()
                                contentResolver.delete(
                                    MediaStore.Files.getContentUri("external"),
                                    "${MediaStore.MediaColumns.DATA}=?",
                                    arrayOf(path)
                                )
                                MediaScannerConnection.scanFile(this, arrayOf(path), null, null)
                            } catch (_: Throwable) {}
                            runOnUiThread { result.success(deleted) }
                        }
                    }

                    "scanMediaFile" -> {
                        val path = call.argument<String>("path") ?: ""
                        if (path.isNotEmpty()) {
                            MediaScannerConnection.scanFile(this, arrayOf(path), null, null)
                        }
                        result.success(true)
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
                        } catch (_: Throwable) {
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

    private fun launchBluetoothEnable(result: MethodChannel.Result) {
        try {
            val bm = getSystemService(Context.BLUETOOTH_SERVICE) as? BluetoothManager
            val adapter = bm?.adapter
            if (adapter == null) {
                result.success(false)
            } else if (adapter.isEnabled) {
                result.success(true)
            } else {
                pendingBtResult = result
                @Suppress("DEPRECATION")
                startActivityForResult(Intent(BluetoothAdapter.ACTION_REQUEST_ENABLE), REQ_ENABLE_BT)
            }
        } catch (_: Throwable) {
            try {
                startActivity(Intent(Settings.ACTION_BLUETOOTH_SETTINGS))
            } catch (_: Throwable) {}
            result.success(false)
        }
    }

    private fun isLocationServiceEnabled(): Boolean {
        return try {
            val lm = getSystemService(Context.LOCATION_SERVICE) as? LocationManager ?: return false
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                lm.isLocationEnabled
            } else {
                lm.isProviderEnabled(LocationManager.GPS_PROVIDER) ||
                    lm.isProviderEnabled(LocationManager.NETWORK_PROVIDER)
            }
        } catch (_: Throwable) {
            false
        }
    }

    private fun hasTransferPermissions(): Boolean {
        // Pairing readiness is nearby-Wi-Fi discovery only. Camera and
        // Bluetooth are separate on-demand features and must not block
        // (or be bundled into) Wi-Fi pairing.
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            ContextCompat.checkSelfPermission(this, Manifest.permission.NEARBY_WIFI_DEVICES) == PackageManager.PERMISSION_GRANTED
        } else {
            ContextCompat.checkSelfPermission(this, Manifest.permission.ACCESS_FINE_LOCATION) == PackageManager.PERMISSION_GRANTED
        }
    }

    private fun isWifiConnectedToRouter(): Boolean {
        return try {
            val cm = getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
            val net = cm?.activeNetwork ?: return false
            val caps = cm.getNetworkCapabilities(net) ?: return false
            caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI)
        } catch (_: Throwable) {
            false
        }
    }

    private fun readHardwareReadiness(): Map<String, Any> {
        val wifi = applicationContext.getSystemService(Context.WIFI_SERVICE) as? WifiManager
        val wifiOn = try { wifi?.isWifiEnabled == true } catch (_: Throwable) { false }
        val wifiConnected = isWifiConnectedToRouter()
        val btOn = try {
            (getSystemService(Context.BLUETOOTH_SERVICE) as? BluetoothManager)?.adapter?.isEnabled == true
        } catch (_: Throwable) { false }
        val locOn = isLocationServiceEnabled()
        val permsOk = hasTransferPermissions()
        val activeIp = resolveBestLocalIp()

        return mapOf(
            "storageGranted" to hasMediaOrAllFilesAccess(),
            "wifiEnabled" to wifiOn,
            "wifiConnected" to wifiConnected,
            "bluetoothEnabled" to btOn,
            "locationEnabled" to locOn,
            "permissionsGranted" to permsOk,
            "hotspotActive" to (hotspotReservation != null && hotspotSsid.isNotEmpty()),
            "hotspotSsid" to hotspotSsid,
            "hotspotPassword" to hotspotPass,
            "localIp" to activeIp
        )
    }

    private fun isCellularOrVirtualInterface(ifName: String): Boolean {
        val n = ifName.lowercase()
        return n.contains("rmnet") ||
            n.contains("ccmni") ||
            n.contains("pdp") ||
            n.contains("wwan") ||
            n.contains("clat") ||
            n.contains("tun") ||
            n.contains("ppp") ||
            n.contains("dummy") ||
            n.contains("epdg") ||
            n.contains("lo")
    }

    /** RFC1918 peer addresses only: never loopback/link-local/public/CGNAT. */
    private fun isAdvertisablePeerIp(ip: String): Boolean {
        val parts = ip.split(".")
        if (parts.size != 4) return false
        val octets = parts.map { it.toIntOrNull() ?: return false }
        if (octets.any { it < 0 || it > 255 }) return false
        if (octets[3] == 0 || octets[3] == 255) return false
        return octets[0] == 10 ||
            (octets[0] == 172 && octets[1] in 16..31) ||
            (octets[0] == 192 && octets[1] == 168)
    }

    private fun resolveBestLocalIp(): String {
        var hotspotCandidate: String? = null
        var wifiCandidate: String? = null
        var fallback = ""
        val isHotspotOn = hotspotReservation != null
        try {
            val ifaces = NetworkInterface.getNetworkInterfaces() ?: return fallback
            while (ifaces.hasMoreElements()) {
                val iface = ifaces.nextElement()
                if (!iface.isUp || iface.isLoopback) continue
                val ifName = (iface.name ?: "").lowercase()
                // NEVER advertise a 4G/5G cellular carrier IP (rmnet_data0 / 10.x.x.x)!
                if (isCellularOrVirtualInterface(ifName)) continue

                val looksLikeAp = ifName.contains("ap") ||
                    ifName.contains("swlan") ||
                    ifName.contains("softap") ||
                    ifName.contains("p2p") ||
                    ifName == "wlan1"
                val addrs = iface.inetAddresses
                while (addrs.hasMoreElements()) {
                    val addr = addrs.nextElement()
                    if (addr is Inet4Address && !addr.isLoopbackAddress) {
                        val ip = addr.hostAddress ?: continue
                        if (!isAdvertisablePeerIp(ip)) continue
                        if (isHotspotOn && (looksLikeAp ||
                                ip.startsWith("192.168.43.") ||
                                ip.startsWith("192.168.49.") ||
                                ip.startsWith("192.168.137."))) {
                            // The SoftAP host side is the gateway (.1);
                            // never let a later client-side address
                            // overwrite it as the advertised QR IP.
                            if (hotspotCandidate == null ||
                                ip.endsWith(".1")) {
                                hotspotCandidate = ip
                            }
                        } else if (ip.startsWith("192.168.")) {
                            if (wifiCandidate == null) wifiCandidate = ip
                        } else if (fallback.isEmpty()) {
                            fallback = ip
                        }
                    }
                }
            }
        } catch (_: Throwable) {}
        return hotspotCandidate ?: wifiCandidate ?: fallback
    }

    private fun startProgrammaticLocalHotspot(result: MethodChannel.Result) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) {
            result.success(mapOf("active" to false, "error" to "Requires Android 8+"))
            return
        }
        if (hotspotReservation != null && hotspotSsid.isNotEmpty()) {
            result.success(
                mapOf(
                    "active" to true,
                    "ssid" to hotspotSsid,
                    "password" to hotspotPass,
                    "ip" to resolveBestLocalIp()
                )
            )
            return
        }
        val wifi = applicationContext.getSystemService(Context.WIFI_SERVICE) as? WifiManager
        if (wifi == null) {
            result.success(mapOf("active" to false, "error" to "Wi-Fi unavailable"))
            return
        }
        // Prefer a 5 GHz SoftAP: on dual-band phones (OPPO Reno8 T 5G
        // and the Samsung trial device are Wi-Fi 5 dual-band) 2.4 GHz
        // hotspot throughput is typically only a few MB/s, while 5 GHz
        // close-range can be several times faster. Android may still
        // refuse 5 GHz (region/channel rules); then retry once with the
        // system default band instead of failing the pairing.
        var retriedWithDefaultBand = false
        fun startHotspot(prefer5Ghz: Boolean) {
            try {
                val callback = object : WifiManager.LocalOnlyHotspotCallback() {
                    override fun onStarted(
                        reservation: WifiManager.LocalOnlyHotspotReservation?
                    ) {
                        super.onStarted(reservation)
                        hotspotReservation = reservation
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                            val cfg = reservation?.softApConfiguration
                            hotspotSsid = cfg?.ssid ?: ""
                            hotspotPass = cfg?.passphrase ?: ""
                        } else {
                            @Suppress("DEPRECATION")
                            val cfg = reservation?.wifiConfiguration
                            @Suppress("DEPRECATION")
                            hotspotSsid = cfg?.SSID ?: ""
                            @Suppress("DEPRECATION")
                            hotspotPass = cfg?.preSharedKey ?: ""
                        }
                        var tries = 0
                        fun waitForApIp() {
                            val ip = resolveBestLocalIp()
                            tries++
                            if (ip.startsWith("192.168.") || tries >= 10) {
                                result.success(
                                    mapOf(
                                        "active" to true,
                                        "ssid" to hotspotSsid,
                                        "password" to hotspotPass,
                                        "ip" to ip,
                                        "band" to if (prefer5Ghz) "5GHz" else "default"
                                    )
                                )
                            } else {
                                mainHandler.postDelayed({ waitForApIp() }, 200)
                            }
                        }
                        mainHandler.postDelayed({ waitForApIp() }, 350)
                    }

                    override fun onFailed(reason: Int) {
                        super.onFailed(reason)
                        if (prefer5Ghz && !retriedWithDefaultBand) {
                            retriedWithDefaultBand = true
                            startHotspot(prefer5Ghz = false)
                            return
                        }
                        result.success(
                            mapOf(
                                "active" to false,
                                "error" to "Hotspot error code $reason (enable Location & Permissions)"
                            )
                        )
                    }
                }
                @Suppress("MissingPermission")
                if (prefer5Ghz &&
                    Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU
                ) {
                    // The custom-config overload is not a public SDK API
                    // under this name (hidden/SystemApi; public only as
                    // startLocalOnlyHotspotWithConfiguration from API 36),
                    // so calling it directly fails compilation. On
                    // Android 13+ it accepts NEARBY_WIFI_DEVICES, which
                    // the manifest already declares; invoke reflectively
                    // and fall back to the default band on any refusal.
                    // Builder.setBand is likewise hidden, and a custom
                    // config without a passphrase defaults to an OPEN
                    // network, so set an explicit WPA2 passphrase first
                    // (public API) and apply the band reflectively.
                    // BAND_5GHZ == 2; the constant itself is public
                    // only from API 36.
                    val builder = SoftApConfiguration.Builder()
                        .setPassphrase(
                            UUID.randomUUID().toString()
                                .replace("-", "").take(24),
                            SoftApConfiguration.SECURITY_TYPE_WPA2_PSK
                        )
                    try {
                        builder.javaClass.getMethod(
                            "setBand",
                            Int::class.javaPrimitiveType
                        ).invoke(builder, 2)
                    } catch (t: Throwable) {
                        val cause =
                            (t as? java.lang.reflect.InvocationTargetException)
                                ?.targetException ?: t
                        throw cause
                    }
                    val config = builder.build()
                    val executor = object : java.util.concurrent.Executor {
                        override fun execute(command: Runnable) {
                            mainHandler.post(command)
                        }
                    }
                    try {
                        WifiManager::class.java.getMethod(
                            "startLocalOnlyHotspot",
                            SoftApConfiguration::class.java,
                            java.util.concurrent.Executor::class.java,
                            WifiManager.LocalOnlyHotspotCallback::class.java
                        ).invoke(wifi, config, executor, callback)
                    } catch (t: Throwable) {
                        val cause =
                            (t as? java.lang.reflect.InvocationTargetException)
                                ?.targetException ?: t
                        throw cause
                    }
                } else {
                    wifi.startLocalOnlyHotspot(callback, mainHandler)
                }
            } catch (t: Throwable) {
                if (prefer5Ghz && !retriedWithDefaultBand) {
                    retriedWithDefaultBand = true
                    startHotspot(prefer5Ghz = false)
                } else {
                    result.success(
                        mapOf(
                            "active" to false,
                            "error" to (t.message ?: "Hotspot failed")
                        )
                    )
                }
            }
        }
        startHotspot(
            prefer5Ghz = Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU
        )
    }

    /**
     * Automatically connects this phone to the sender/receiver's offline
     * LocalOnlyHotspot via Android 10+ WifiNetworkSpecifier AND binds process
     * sockets to that Wi-Fi network so transfers NEVER route over 4G mobile data!
     */
    private fun connectToWifiHotspot(
        ssid: String,
        pass: String,
        result: MethodChannel.Result
    ) {
        if (ssid.isBlank() || Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) {
            result.success(false)
            return
        }
        val cm = getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
        if (cm == null) {
            result.success(false)
            return
        }
        try {
            releaseHotspot()
            releaseNetworkBinding()
            val specBuilder = WifiNetworkSpecifier.Builder().setSsid(ssid)
            if (pass.isNotEmpty()) {
                specBuilder.setWpa2Passphrase(pass)
            }
            val request = NetworkRequest.Builder()
                .addTransportType(NetworkCapabilities.TRANSPORT_WIFI)
                .removeCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
                .setNetworkSpecifier(specBuilder.build())
                .build()

            var responded = false
            val cb = object : ConnectivityManager.NetworkCallback() {
                override fun onAvailable(network: Network) {
                    super.onAvailable(network)
                    // onAvailable can fire before DHCP assigns an IPv4
                    // address; Dart retries redemption while routing
                    // settles, but only report success once the process
                    // is really bound to this network (never cellular).
                    if (cm.bindProcessToNetwork(network) && !responded) {
                        responded = true
                        runOnUiThread { result.success(true) }
                    }
                }

                override fun onLinkPropertiesChanged(
                    network: Network,
                    linkProperties: LinkProperties
                ) {
                    super.onLinkPropertiesChanged(network, linkProperties)
                    if (!responded && cm.bindProcessToNetwork(network)) {
                        responded = true
                        runOnUiThread { result.success(true) }
                    }
                }

                override fun onLost(network: Network) {
                    super.onLost(network)
                    // Hotspot cut mid-transfer: release the binding at
                    // once instead of leaving the process pinned.
                    releaseNetworkBinding()
                }

                override fun onUnavailable() {
                    super.onUnavailable()
                    releaseNetworkBinding()
                    if (!responded) {
                        responded = true
                        runOnUiThread { result.success(false) }
                    }
                }
            }
            activeHotspotCallback = cb
            cm.requestNetwork(request, cb, 45000)
        } catch (_: Throwable) {
            releaseNetworkBinding()
            result.success(false)
        }
    }

    private fun renderQrPngBytes(data: String, size: Int): ByteArray? {
        return try {
            // Camera-readable contract: standard 4-module quiet zone,
            // medium error correction, and integer module scaling. The old
            // 1-module margin + arbitrary-size resampling made dense QR
            // codes blur together on another phone's screen.
            val hints = mapOf(
                EncodeHintType.MARGIN to 4,
                EncodeHintType.CHARACTER_SET to "UTF-8",
                EncodeHintType.ERROR_CORRECTION to ErrorCorrectionLevel.M
            )
            val matrix = QRCodeWriter().encode(data, BarcodeFormat.QR_CODE, 0, 0, hints)
            val modules = maxOf(matrix.width, matrix.height)
            val scale = maxOf(1, size / modules)
            val rendered = modules * scale
            val bmp = Bitmap.createBitmap(rendered, rendered, Bitmap.Config.ARGB_8888)
            val canvas = android.graphics.Canvas(bmp)
            canvas.drawColor(Color.WHITE)
            val paint = android.graphics.Paint().apply { color = Color.BLACK }
            for (y in 0 until matrix.height) {
                for (x in 0 until matrix.width) {
                    if (matrix[x, y]) {
                        canvas.drawRect(
                            (x * scale).toFloat(),
                            (y * scale).toFloat(),
                            ((x + 1) * scale).toFloat(),
                            ((y + 1) * scale).toFloat(),
                            paint
                        )
                    }
                }
            }
            val out = ByteArrayOutputStream()
            bmp.compress(Bitmap.CompressFormat.PNG, 100, out)
            bmp.recycle()
            out.toByteArray()
        } catch (_: Throwable) {
            null
        }
    }

    private fun canUseBiometrics(): Boolean {
        return try {
            val bm = BiometricManager.from(this)
            bm.canAuthenticate(
                BiometricManager.Authenticators.BIOMETRIC_WEAK or
                    BiometricManager.Authenticators.DEVICE_CREDENTIAL
            ) == BiometricManager.BIOMETRIC_SUCCESS
        } catch (_: Throwable) {
            false
        }
    }

    private fun showBiometricPrompt(
        title: String,
        subtitle: String,
        result: MethodChannel.Result
    ) {
        if (!canUseBiometrics()) {
            result.success(false)
            return
        }
        val executor = ContextCompat.getMainExecutor(this)
        val prompt = BiometricPrompt(
            this,
            executor,
            object : BiometricPrompt.AuthenticationCallback() {
                override fun onAuthenticationSucceeded(authResult: BiometricPrompt.AuthenticationResult) {
                    result.success(true)
                }

                override fun onAuthenticationError(errorCode: Int, errString: CharSequence) {
                    result.success(false)
                }

                override fun onAuthenticationFailed() {}
            }
        )
        val info = BiometricPrompt.PromptInfo.Builder()
            .setTitle(title)
            .setSubtitle(subtitle)
            .setAllowedAuthenticators(
                BiometricManager.Authenticators.BIOMETRIC_WEAK or
                    BiometricManager.Authenticators.DEVICE_CREDENTIAL
            )
            .build()
        prompt.authenticate(info)
    }

    /**
     * True when the file browser can actually list storage roots:
     * MANAGE_EXTERNAL_STORAGE ("all files access") on Android 11+, or the
     * legacy READ_EXTERNAL_STORAGE grant before that. A media-only grant
     * is NOT enough — File.listFiles() returns null without this.
     */
    private fun hasAllFilesAccess(): Boolean {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            return Environment.isExternalStorageManager()
        }
        return ContextCompat.checkSelfPermission(
            this,
            Manifest.permission.READ_EXTERNAL_STORAGE
        ) == PackageManager.PERMISSION_GRANTED
    }

    /** True when MediaStore categories (photos/videos/audio) are readable. */
    private fun hasMediaPermission(): Boolean {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            val mediaPerms = arrayOf(
                Manifest.permission.READ_MEDIA_IMAGES,
                Manifest.permission.READ_MEDIA_VIDEO,
                Manifest.permission.READ_MEDIA_AUDIO
            )
            return mediaPerms.any {
                ContextCompat.checkSelfPermission(this, it) ==
                    PackageManager.PERMISSION_GRANTED
            }
        }
        // Android 10-12: READ_EXTERNAL_STORAGE is the media-read grant.
        return ContextCompat.checkSelfPermission(
            this,
            Manifest.permission.READ_EXTERNAL_STORAGE
        ) == PackageManager.PERMISSION_GRANTED
    }

    private fun hasMediaOrAllFilesAccess(): Boolean =
        hasAllFilesAccess() || hasMediaPermission()

    /**
     * Requests media permissions first (runtime dialog), then, if
     * all-files access is still missing on Android 11+, opens its
     * settings screen and keeps [result] pending until onResume
     * re-checks the grant. The result therefore reflects the state
     * AFTER the user returns, never a premature false/true.
     */
    private fun requestStoragePermissionsFlow(
        result: MethodChannel.Result,
        wantAllFiles: Boolean
    ) {
        if (hasAllFilesAccess() || (hasMediaPermission() && !wantAllFiles)) {
            result.success(true)
            return
        }
        // Never leave a previous caller hanging.
        pendingPermResult?.success(hasAllFilesAccess())
        pendingPermResult = result
        storageFlowWantsAllFiles = wantAllFiles
        if (!hasMediaPermission()) {
            requestRuntimeMediaPermissions()
        } else {
            continueStoragePermissionFlow()
        }
    }

    private fun continueStoragePermissionFlow() {
        val result = pendingPermResult ?: return
        if (!storageFlowWantsAllFiles) {
            // Media-only flow: resolve with the media grant and stop.
            // Opening all-files settings here is what made pairing feel
            // like the app demanded the whole phone.
            pendingPermResult = null
            result.success(hasMediaPermission() || hasAllFilesAccess())
            return
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R &&
            !Environment.isExternalStorageManager()
        ) {
            awaitingAllFilesSettings = true
            try {
                val intent = Intent(
                    Settings.ACTION_MANAGE_APP_ALL_FILES_ACCESS_PERMISSION,
                    Uri.parse("package:$packageName")
                )
                startActivity(intent)
            } catch (_: Throwable) {
                try {
                    startActivity(Intent(Settings.ACTION_MANAGE_ALL_FILES_ACCESS_PERMISSION))
                } catch (_: Throwable) {
                    awaitingAllFilesSettings = false
                    pendingPermResult = null
                    result.success(hasAllFilesAccess())
                }
            }
            // Resolved in onResume once the user comes back.
        } else {
            pendingPermResult = null
            result.success(hasAllFilesAccess())
        }
    }

    override fun onResume() {
        super.onResume()
        if (awaitingAllFilesSettings) {
            awaitingAllFilesSettings = false
            val result = pendingPermResult
            pendingPermResult = null
            result?.success(hasAllFilesAccess())
        }
    }

    private fun requestRuntimeMediaPermissions() {
        val perms = when {
            Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU -> arrayOf(
                Manifest.permission.READ_MEDIA_IMAGES,
                Manifest.permission.READ_MEDIA_VIDEO,
                Manifest.permission.READ_MEDIA_AUDIO
            )
            // API 30-32: WRITE_EXTERNAL_STORAGE is capped at maxSdk 29 in
            // the manifest, so requesting it here was a dead no-op.
            Build.VERSION.SDK_INT >= Build.VERSION_CODES.R -> arrayOf(
                Manifest.permission.READ_EXTERNAL_STORAGE
            )
            else -> arrayOf(
                Manifest.permission.READ_EXTERNAL_STORAGE,
                Manifest.permission.WRITE_EXTERNAL_STORAGE
            )
        }
        ActivityCompat.requestPermissions(this, perms, REQ_STORAGE_PERMS)
    }

    private fun computeStorageOverview(): Map<String, Any> {
        val root = Environment.getExternalStorageDirectory()
        val stat = StatFs(root.path)
        val totalBytes = stat.totalBytes
        val availBytes = stat.availableBytes
        val usedBytes = (totalBytes - availBytes).coerceAtLeast(0L)

        fun countUri(uri: Uri, selection: String? = null): Int {
            return try {
                contentResolver.query(uri, arrayOf(MediaStore.MediaColumns._ID), selection, null, null)
                    ?.use { it.count } ?: 0
            } catch (_: Throwable) {
                0
            }
        }

        val photosCount = countUri(MediaStore.Images.Media.EXTERNAL_CONTENT_URI)
        val videosCount = countUri(MediaStore.Video.Media.EXTERNAL_CONTENT_URI)
        val audioCount = countUri(MediaStore.Audio.Media.EXTERNAL_CONTENT_URI)
        val docsCount = countUri(
            MediaStore.Files.getContentUri("external"),
            "${MediaStore.Files.FileColumns.MIME_TYPE} IN ('application/pdf','application/msword','application/vnd.openxmlformats-officedocument.wordprocessingml.document','application/vnd.ms-excel','text/plain','application/zip')"
        )
        val appsCount = try {
            queryVisibleLaunchableApps().count {
                (it.flags and ApplicationInfo.FLAG_SYSTEM) == 0
            }
        } catch (_: Throwable) {
            0
        }

        return mapOf(
            "totalBytes" to totalBytes,
            "usedBytes" to usedBytes,
            "freeBytes" to availBytes,
            "photosCount" to photosCount,
            "videosCount" to videosCount,
            "audioCount" to audioCount,
            "docsCount" to docsCount,
            "appsCount" to appsCount,
            // Browse-capable access (all-files on Android 11+); a
            // media-only grant must not hide the permission banner
            // while directory listing silently returns empty.
            "hasPermission" to hasAllFilesAccess(),
            "hasAllFilesAccess" to hasAllFilesAccess(),
            "hasMediaPermission" to hasMediaPermission(),
            "internalRoot" to root.absolutePath
        )
    }

    private fun queryMediaItems(category: String, limit: Int): List<Map<String, Any>> {
        val results = mutableListOf<Map<String, Any>>()
        val (uri, selection) = when (category) {
            "photos" -> MediaStore.Images.Media.EXTERNAL_CONTENT_URI to null
            "videos" -> MediaStore.Video.Media.EXTERNAL_CONTENT_URI to null
            "audio" -> MediaStore.Audio.Media.EXTERNAL_CONTENT_URI to null
            "docs" -> MediaStore.Files.getContentUri("external") to
                "${MediaStore.Files.FileColumns.MIME_TYPE} IN ('application/pdf','application/msword','application/vnd.openxmlformats-officedocument.wordprocessingml.document','application/vnd.ms-excel','application/vnd.openxmlformats-officedocument.spreadsheetml.sheet','text/plain','application/zip','application/vnd.android.package-archive')"
            else -> MediaStore.Files.getContentUri("external") to
                "${MediaStore.MediaColumns.SIZE} > 0"
        }

        val projection = arrayOf(
            MediaStore.MediaColumns.DISPLAY_NAME,
            MediaStore.MediaColumns.DATA,
            MediaStore.MediaColumns.SIZE,
            MediaStore.MediaColumns.DATE_MODIFIED,
            MediaStore.MediaColumns.MIME_TYPE
        )

        try {
            contentResolver.query(
                uri,
                projection,
                selection,
                null,
                "${MediaStore.MediaColumns.DATE_MODIFIED} DESC"
            )?.use { cursor ->
                val nameCol = cursor.getColumnIndex(MediaStore.MediaColumns.DISPLAY_NAME)
                val dataCol = cursor.getColumnIndex(MediaStore.MediaColumns.DATA)
                val sizeCol = cursor.getColumnIndex(MediaStore.MediaColumns.SIZE)
                val dateCol = cursor.getColumnIndex(MediaStore.MediaColumns.DATE_MODIFIED)
                val mimeCol = cursor.getColumnIndex(MediaStore.MediaColumns.MIME_TYPE)

                var count = 0
                while (cursor.moveToNext() && count < limit) {
                    val path = if (dataCol >= 0) cursor.getString(dataCol) ?: "" else ""
                    if (path.isEmpty() || path.contains("turbodrop_vault")) continue
                    val file = File(path)
                    if (!file.exists() || file.isDirectory) continue
                    val name = if (nameCol >= 0) cursor.getString(nameCol) ?: file.name else file.name
                    val size = if (sizeCol >= 0) cursor.getLong(sizeCol) else file.length()
                    val dateSec = if (dateCol >= 0) cursor.getLong(dateCol) else (file.lastModified() / 1000L)
                    val mime = if (mimeCol >= 0) cursor.getString(mimeCol) ?: "" else ""
                    results.add(
                        mapOf(
                            "name" to name,
                            "path" to path,
                            "sizeBytes" to size,
                            "dateModifiedSec" to dateSec,
                            "mimeType" to mime,
                            "folder" to (file.parentFile?.name ?: "Storage"),
                            "isDirectory" to false
                        )
                    )
                    count++
                }
            }
        } catch (_: Throwable) {}
        return results
    }


    private fun sha256Hex(bytes: ByteArray): String =
        MessageDigest.getInstance("SHA-256").digest(bytes).joinToString("") { "%02x".format(it) }

    private fun apkArchiveVersionCode(apk: File): Long? {
        return try {
            val info = packageManager.getPackageArchiveInfo(apk.absolutePath, 0) ?: return null
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                info.longVersionCode
            } else {
                @Suppress("DEPRECATION")
                info.versionCode.toLong()
            }
        } catch (_: Throwable) {
            null
        }
    }

    private fun apkSignerIdentity(apk: File): Pair<String, String>? {
        if (!apk.isFile || apk.length() <= 0L) return null
        return try {
            val flags = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                PackageManager.GET_SIGNING_CERTIFICATES
            } else {
                @Suppress("DEPRECATION")
                PackageManager.GET_SIGNATURES
            }
            val info = packageManager.getPackageArchiveInfo(apk.absolutePath, flags) ?: return null
            val signatures = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                info.signingInfo?.apkContentsSigners?.toList() ?: emptyList()
            } else {
                @Suppress("DEPRECATION")
                info.signatures?.toList() ?: emptyList()
            }
            if (signatures.isEmpty()) return null
            val digest = signatures.map { sha256Hex(it.toByteArray()) }.sorted().joinToString(",")
            info.packageName to digest
        } catch (_: Throwable) {
            null
        }
    }

    private fun exportInstalledAppBundle(packageName: String): Map<String, Any> {
        if (packageName.isBlank() || packageName.length > 255) {
            return mapOf("ok" to false, "error" to "Invalid package name")
        }
        var output: File? = null
        return try {
            val app = packageManager.getApplicationInfo(packageName, 0)
            val baseApk = File(app.sourceDir)
            val baseIdentity = apkSignerIdentity(baseApk)
                ?: return mapOf("ok" to false, "error" to "Base APK signature could not be verified")
            val apkFiles = mutableListOf<Pair<String, File>>()
            apkFiles.add("base.apk" to baseApk)
            val splitPaths = app.splitPublicSourceDirs ?: app.splitSourceDirs ?: emptyArray()
            splitPaths.forEachIndexed { index, raw ->
                val split = File(raw)
                if (!split.isFile) throw IllegalStateException("Missing split APK: ${split.name}")
                val identity = apkSignerIdentity(split)
                    ?: throw IllegalStateException("Split APK signature could not be verified")
                if (identity != baseIdentity) throw IllegalStateException("Split APK signer mismatch")
                apkFiles.add("splits/${index.toString().padStart(3, '0')}-${split.name.replace(Regex("[^A-Za-z0-9._-]"), "_")}" to split)
            }
            val obbDir = File(Environment.getExternalStorageDirectory(), "Android/obb/$packageName")
            val obbFiles = obbDir.listFiles()?.filter { it.isFile }?.sortedBy { it.name } ?: emptyList()
            val versionInfo = packageManager.getPackageInfo(packageName, 0)
            val versionCode = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                versionInfo.longVersionCode
            } else {
                @Suppress("DEPRECATION")
                versionInfo.versionCode.toLong()
            }
            val exports = File(cacheDir, "app_exports").apply { mkdirs() }
            val staleBefore = System.currentTimeMillis() - 24L * 60L * 60L * 1000L
            exports.listFiles()?.filter {
                it.isFile && it.name.endsWith(".tdapp") && it.lastModified() < staleBefore
            }?.forEach { stale -> try { stale.delete() } catch (_: Throwable) {} }
            output = File(exports, "${packageName}_${System.currentTimeMillis()}.tdapp")
            ZipOutputStream(output.outputStream().buffered()).use { zip ->
                fun addFile(entryName: String, source: File) {
                    zip.putNextEntry(ZipEntry(entryName))
                    source.inputStream().buffered().use { input -> input.copyTo(zip) }
                    zip.closeEntry()
                }
                apkFiles.forEach { (name, file) -> addFile(name, file) }
                obbFiles.forEach { file ->
                    addFile("obb/${file.name.replace(Regex("[^A-Za-z0-9._-]"), "_")}", file)
                }
                val manifest = JSONObject()
                    .put("format", "turbodrop-app-bundle-v1")
                    .put("packageName", packageName)
                    .put("versionCode", versionCode)
                    .put("versionName", versionInfo.versionName ?: "")
                    .put("signerSha256", baseIdentity.second)
                    .put("apkEntries", JSONArray(apkFiles.map { it.first }))
                    .put("obbEntries", JSONArray(obbFiles.map { "obb/${it.name.replace(Regex("[^A-Za-z0-9._-]"), "_")}" }))
                    .toString()
                zip.putNextEntry(ZipEntry("manifest.json"))
                zip.write(manifest.toByteArray(Charsets.UTF_8))
                zip.closeEntry()
            }
            mapOf(
                "ok" to true,
                "path" to output.absolutePath,
                "sizeBytes" to output.length(),
                "packageName" to packageName,
                "apkCount" to apkFiles.size,
                "obbCount" to obbFiles.size,
                "signerSha256" to baseIdentity.second
            )
        } catch (error: Throwable) {
            try { output?.delete() } catch (_: Throwable) {}
            mapOf("ok" to false, "error" to (error.message ?: "App export failed"))
        }
    }

    private fun verifyReceivedAppBundle(bundlePath: String): Map<String, Any> {
        val bundle = File(bundlePath)
        if (!bundle.isFile || bundle.length() <= 0L || bundle.length() > 10L * 1024L * 1024L * 1024L) {
            return mapOf("valid" to false, "error" to "Bundle is missing or outside the allowed size")
        }
        val temp = File(cacheDir, "app_verify_${System.nanoTime()}").apply { mkdirs() }
        return try {
            var manifest: JSONObject? = null
            var totalExpanded = 0L
            var entries = 0
            val apkFiles = mutableListOf<File>()
            val apkEntryNames = mutableListOf<String>()
            val obbEntryNames = mutableListOf<String>()
            val seenEntries = mutableSetOf<String>()
            var obbCount = 0
            ZipInputStream(bundle.inputStream().buffered()).use { zip ->
                while (true) {
                    val entry = zip.nextEntry ?: break
                    entries++
                    if (entries > 512) throw IllegalStateException("Bundle contains too many entries")
                    val name = entry.name
                    if (!seenEntries.add(name)) {
                        throw IllegalStateException("Duplicate bundle entry")
                    }
                    if (entry.isDirectory || name.startsWith("/") || name.contains("\\") ||
                        name.split("/").any { it == ".." || it.isEmpty() } ||
                        !(name == "manifest.json" || name == "base.apk" ||
                            name.matches(Regex("splits/[A-Za-z0-9._-]+\\.apk")) ||
                            name.matches(Regex("obb/[A-Za-z0-9._-]+\\.obb")))) {
                        throw IllegalStateException("Unsafe or unsupported bundle entry")
                    }
                    if (name == "manifest.json") {
                        val bytes = ByteArrayOutputStream()
                        val buffer = ByteArray(4096)
                        while (true) {
                            val count = zip.read(buffer)
                            if (count < 0) break
                            if (bytes.size() + count > 1024 * 1024) {
                                throw IllegalStateException("Bundle manifest too large")
                            }
                            bytes.write(buffer, 0, count)
                        }
                        manifest = JSONObject(bytes.toString("UTF-8"))
                    } else {
                        val destination = File(temp, name)
                        if (!destination.canonicalPath.startsWith(temp.canonicalPath + File.separator)) {
                            throw IllegalStateException("Bundle path traversal")
                        }
                        destination.parentFile?.mkdirs()
                        destination.outputStream().buffered().use { outputStream ->
                            val buffer = ByteArray(64 * 1024)
                            while (true) {
                                val count = zip.read(buffer)
                                if (count < 0) break
                                totalExpanded += count
                                if (totalExpanded > 10L * 1024L * 1024L * 1024L) {
                                    throw IllegalStateException("Expanded bundle exceeds limit")
                                }
                                outputStream.write(buffer, 0, count)
                            }
                        }
                        if (name.endsWith(".apk")) {
                            apkFiles.add(destination)
                            apkEntryNames.add(name)
                        }
                        if (name.startsWith("obb/")) {
                            obbCount++
                            obbEntryNames.add(name)
                        }
                    }
                    zip.closeEntry()
                }
            }
            val meta = manifest ?: throw IllegalStateException("Bundle manifest is missing")
            if (meta.optString("format") != "turbodrop-app-bundle-v1") {
                throw IllegalStateException("Unsupported app bundle format")
            }
            val packageName = meta.optString("packageName")
            val expectedSigner = meta.optString("signerSha256")
            val manifestApks = meta.optJSONArray("apkEntries")
            val manifestObbs = meta.optJSONArray("obbEntries")
            val declaredApks = (0 until (manifestApks?.length() ?: 0))
                .map { manifestApks!!.optString(it) }.sorted()
            val declaredObbs = (0 until (manifestObbs?.length() ?: 0))
                .map { manifestObbs!!.optString(it) }.sorted()
            if (packageName.isBlank() || expectedSigner.isBlank() ||
                declaredApks != apkEntryNames.sorted() ||
                declaredObbs != obbEntryNames.sorted() ||
                apkFiles.isEmpty() || apkFiles.none { it.name == "base.apk" }) {
                throw IllegalStateException("Incomplete app bundle manifest")
            }
            val identities = apkFiles.map { apkSignerIdentity(it) ?: throw IllegalStateException("APK signature invalid or unreadable") }
            val manifestVersionCode = meta.optLong("versionCode", -1L)
            val apkVersionCodes = apkFiles.map {
                apkArchiveVersionCode(it)
                    ?: throw IllegalStateException("APK version code could not be verified")
            }
            if (!AppBundleManifestPolicy.isCoherent(
                    versionCode = manifestVersionCode,
                    packageName = packageName,
                    apkVersionCodes = apkVersionCodes,
                    obbEntryNames = obbEntryNames
                )) {
                throw IllegalStateException("APK or OBB version/package identity mismatch")
            }
            if (identities.any { it.first != packageName || it.second != expectedSigner } ||
                identities.map { it.second }.distinct().size != 1) {
                throw IllegalStateException("APK package identity or signing certificate mismatch")
            }
            mapOf(
                "valid" to true,
                "packageName" to packageName,
                "signerSha256" to expectedSigner,
                "apkCount" to apkFiles.size,
                "obbCount" to obbCount
            )
        } catch (error: Throwable) {
            mapOf("valid" to false, "error" to (error.message ?: "App bundle verification failed"))
        } finally {
            try { temp.deleteRecursively() } catch (_: Throwable) {}
        }
    }

    /**
     * Package visibility is limited to apps with a launcher activity. This
     * supports the user-facing "send installed app" picker without requesting
     * QUERY_ALL_PACKAGES or enumerating unrelated/private packages.
     */
    /// FileProvider never receives an arbitrary external-storage path.
    /// User-selected files are copied into an app-owned cache staging folder;
    /// the provider XML therefore needs no broad external-path mapping.
    private fun providerUriFor(source: File): Uri {
        val canonical = source.canonicalFile
        val allowedRoots = listOfNotNull(
            cacheDir,
            filesDir,
            externalCacheDir,
            getExternalFilesDir(null)
        ).map { it.canonicalFile.path.trimEnd(File.separatorChar) + File.separator }
        val sourcePath = canonical.path
        val isAppOwned = allowedRoots.any { sourcePath.startsWith(it) }
        val exposed = if (isAppOwned) {
            canonical
        } else {
            val staging = File(cacheDir, "shared_outgoing")
            if (!staging.exists() && !staging.mkdirs()) {
                throw IllegalStateException("Unable to create secure share staging directory")
            }
            // Clean only stale staged files; do not remove active shares.
            val expiry = System.currentTimeMillis() - 24L * 60L * 60L * 1000L
            staging.listFiles()?.forEach { candidate ->
                if (candidate.isFile && candidate.lastModified() < expiry) {
                    candidate.delete()
                }
            }
            val staged = File(staging, "${UUID.randomUUID()}_${canonical.name}")
            canonical.inputStream().use { input ->
                staged.outputStream().use { output -> input.copyTo(output) }
            }
            staged
        }
        return FileProvider.getUriForFile(
            this,
            "${packageName}.fileprovider",
            exposed
        )
    }

    private fun queryVisibleLaunchableApps(): List<ApplicationInfo> {
        val launcherIntent = Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_LAUNCHER)
        return packageManager.queryIntentActivities(launcherIntent, 0)
            .mapNotNull { it.activityInfo?.applicationInfo }
            .distinctBy { it.packageName }
    }

    private fun queryInstalledUserApps(): List<Map<String, Any>> {
        val list = mutableListOf<Map<String, Any>>()
        try {
            val pm = packageManager
            val packages = queryVisibleLaunchableApps()
            val obbRoot = File(Environment.getExternalStorageDirectory(), "Android/obb")
            for (app in packages) {
                if ((app.flags and ApplicationInfo.FLAG_SYSTEM) != 0) continue
                val apkFile = File(app.sourceDir)
                val splitDirs = app.splitPublicSourceDirs ?: app.splitSourceDirs ?: emptyArray()
                var totalSize = apkFile.length()
                for (sp in splitDirs) totalSize += File(sp).length()
                val obbDir = File(obbRoot, app.packageName)
                val obbFiles = obbDir.listFiles()?.filter { it.isFile } ?: emptyList()
                val hasObb = obbFiles.isNotEmpty()
                for (obb in obbFiles) totalSize += obb.length()
                val perms = try {
                    val pi = pm.getPackageInfo(app.packageName, PackageManager.GET_PERMISSIONS)
                    pi.requestedPermissions?.toList() ?: emptyList()
                } catch (_: Throwable) {
                    emptyList()
                }
                list.add(
                    mapOf(
                        "name" to pm.getApplicationLabel(app).toString(),
                        "packageName" to app.packageName,
                        "path" to app.sourceDir,
                        "sizeBytes" to totalSize,
                        "splitApkCount" to (1 + splitDirs.size),
                        "hasObbData" to hasObb,
                        "versionName" to (try { pm.getPackageInfo(app.packageName, 0).versionName ?: "" } catch (_: Throwable) { "" }),
                        "versionCode" to (try {
                            val info = pm.getPackageInfo(app.packageName, 0)
                            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) info.longVersionCode else @Suppress("DEPRECATION") info.versionCode.toLong()
                        } catch (_: Throwable) { 0L }),
                        "permissions" to perms
                    )
                )
            }
            list.sortByDescending { (it["sizeBytes"] as? Long) ?: 0L }
        } catch (_: Throwable) {}
        return list
    }


    /**
     * Returns the real launcher/APK icon as a small PNG, or null for the
     * Flutter fallback glyph. Adaptive icons are composited from their
     * background/foreground layers with the standard safe-zone crop.
     * No broader package visibility is requested: installed icons use the
     * same launcher-visible packages as the picker, and archive icons only
     * parse an APK path the file browser already exposed to the user.
     */
    private fun loadAppIconPng(packageName: String, apkPath: String, sizePx: Int): ByteArray? {
        val size = sizePx.coerceIn(48, 192)
        val pkg = packageName.trim()
        val path = apkPath.trim()
        val cacheKey = when {
            pkg.isNotEmpty() -> "pkg:$pkg:$size"
            path.isNotEmpty() -> {
                val f = File(path)
                "apk:${f.absolutePath}:${f.length()}:${f.lastModified()}:$size"
            }
            else -> return null
        }
        appIconCache.get(cacheKey)?.let { return it }
        return try {
            val drawable: Drawable? = when {
                pkg.isNotEmpty() -> {
                    if (!Regex("^[A-Za-z][A-Za-z0-9_]*(\\.[A-Za-z][A-Za-z0-9_]*)+$").matches(pkg)) {
                        return null
                    }
                    val app = packageManager.getApplicationInfo(pkg, 0)
                    packageManager.getApplicationIcon(app)
                }
                path.isNotEmpty() -> {
                    val file = File(path).canonicalFile
                    if (!file.isFile || !file.name.lowercase().endsWith(".apk") ||
                        file.absolutePath.contains("turbodrop_vault")
                    ) {
                        return null
                    }
                    val info = packageManager.getPackageArchiveInfo(file.absolutePath, 0)
                        ?.applicationInfo ?: return null
                    info.sourceDir = file.absolutePath
                    info.publicSourceDir = file.absolutePath
                    info.loadIcon(packageManager)
                }
                else -> null
            }
            val bytes = drawable?.let { renderIconPng(it, size) } ?: return null
            if (bytes.size > 256 * 1024) return null
            appIconCache.put(cacheKey, bytes)
            bytes
        } catch (_: Throwable) {
            null
        }
    }

    private fun renderIconPng(drawable: Drawable, size: Int): ByteArray {
        val bitmap = Bitmap.createBitmap(size, size, Bitmap.Config.ARGB_8888)
        val canvas = Canvas(bitmap)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O &&
            drawable is AdaptiveIconDrawable
        ) {
            // Adaptive layers are authored on a 108dp canvas with a 72dp
            // visible viewport; drawing at 150% crops to that safe zone.
            val inset = -size / 4
            val bounds = Rect(inset, inset, size - inset, size - inset)
            drawable.background?.let {
                it.bounds = bounds
                it.draw(canvas)
            }
            drawable.foreground?.let {
                it.bounds = bounds
                it.draw(canvas)
            }
        } else {
            drawable.bounds = Rect(0, 0, size, size)
            drawable.draw(canvas)
        }
        val out = ByteArrayOutputStream()
        bitmap.compress(Bitmap.CompressFormat.PNG, 100, out)
        bitmap.recycle()
        return out.toByteArray()
    }

    private fun readDirectoryEntries(path: String): List<Map<String, Any>> {
        val entries = mutableListOf<Map<String, Any>>()
        try {
            val dir = File(path)
            val children = dir.listFiles() ?: return entries
            val sorted = children.sortedWith(
                compareBy<File> { !it.isDirectory }.thenBy { it.name.lowercase() }
            )
            for (f in sorted) {
                if (f.name.startsWith(".") && f.name != ".nomedia") continue
                if (f.absolutePath.contains("turbodrop_vault")) continue
                entries.add(
                    mapOf(
                        "name" to f.name,
                        "path" to f.absolutePath,
                        "sizeBytes" to if (f.isDirectory) 0L else f.length(),
                        "dateModifiedSec" to (f.lastModified() / 1000L),
                        "mimeType" to "",
                        "folder" to dir.name,
                        "isDirectory" to f.isDirectory,
                        "childCount" to (if (f.isDirectory) (f.list()?.size ?: 0) else 0)
                    )
                )
            }
        } catch (_: Throwable) {}
        return entries
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == REQ_STORAGE_PERMS) {
            // Media dialog done; open all-files settings next if needed,
            // otherwise resolve the pending result with the real state.
            continueStoragePermissionFlow()
        } else if (requestCode == REQ_TRANSFER_PERMS) {
            pendingTransferPermResult?.success(hasTransferPermissions())
            pendingTransferPermResult = null
        } else if (requestCode == REQ_CAMERA_PERM) {
            pendingCameraPermResult?.success(
                ContextCompat.checkSelfPermission(this, Manifest.permission.CAMERA) ==
                    PackageManager.PERMISSION_GRANTED
            )
            pendingCameraPermResult = null
        } else if (requestCode == REQ_BT_CONNECT_PERM) {
            val pending = pendingBtResult
            pendingBtResult = null
            if (pending != null) {
                if (ContextCompat.checkSelfPermission(this, Manifest.permission.BLUETOOTH_CONNECT) == PackageManager.PERMISSION_GRANTED) {
                    launchBluetoothEnable(pending)
                } else {
                    pending.success(false)
                }
            }
        }
    }

    @Deprecated("Handled for QR scanner, Bluetooth enable, and SAF picking")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        // Intercept ZXing QR scanner result first!
        val scanResult = IntentIntegrator.parseActivityResult(requestCode, resultCode, data)
        if (scanResult != null && pendingQrResult != null) {
            val res = pendingQrResult
            pendingQrResult = null
            res?.success(scanResult.contents)
            return
        }

        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == REQ_ENABLE_BT) {
            pendingBtResult?.success(resultCode == Activity.RESULT_OK)
            pendingBtResult = null
        } else if (requestCode == REQ_PICK_FOLDER) {
            val res = pendingFolderResult
            pendingFolderResult = null
            if (resultCode == Activity.RESULT_OK && data?.data != null) {
                val uri = data.data!!
                try {
                    contentResolver.takePersistableUriPermission(
                        uri,
                        Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION
                    )
                } catch (_: Throwable) {}
                res?.success(uri.toString())
            } else {
                res?.success(null)
            }
        } else if (requestCode == REQ_PICK_FILES) {
            val res = pendingFilesResult
            pendingFilesResult = null
            if (resultCode == Activity.RESULT_OK && data != null) {
                val uris = mutableListOf<String>()
                data.clipData?.let { clip ->
                    for (i in 0 until clip.itemCount) {
                        uris.add(clip.getItemAt(i).uri.toString())
                    }
                } ?: data.data?.let { u -> uris.add(u.toString()) }
                res?.success(uris)
            } else {
                res?.success(emptyList<String>())
            }
        }
    }
}
