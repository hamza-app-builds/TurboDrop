package com.turbodrop.turbodrop

import android.Manifest
import android.app.Activity
import android.content.Context
import android.content.Intent
import android.content.pm.ApplicationInfo
import android.content.pm.PackageManager
import android.media.MediaScannerConnection
import android.net.Uri
import android.net.wifi.WifiManager
import android.os.Build
import android.os.Environment
import android.os.StatFs
import android.provider.MediaStore
import android.provider.Settings
import android.view.WindowManager
import androidx.biometric.BiometricManager
import androidx.biometric.BiometricPrompt
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import androidx.core.content.FileProvider
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.util.concurrent.Executors

class MainActivity : FlutterFragmentActivity() {
    companion object {
        private const val CHANNEL = "com.turbodrop/native"
        private const val REQ_PICK_FOLDER = 9401
        private const val REQ_STORAGE_PERMS = 9402
        private const val REQ_PICK_FILES = 9403
    }

    private var pendingFolderResult: MethodChannel.Result? = null
    private var pendingPermResult: MethodChannel.Result? = null
    private var pendingFilesResult: MethodChannel.Result? = null
    private var multicastLock: WifiManager.MulticastLock? = null
    private val ioExecutor = Executors.newSingleThreadExecutor()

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

    override fun onDestroy() {
        try {
            if (multicastLock?.isHeld == true) multicastLock?.release()
        } catch (_: Throwable) {}
        super.onDestroy()
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        acquireMulticastLock()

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
                                "hasStoragePermission" to hasFullOrMediaPermission()
                            )
                        )
                    }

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
                        if (hasFullOrMediaPermission()) {
                            result.success(true)
                            return@setMethodCallHandler
                        }
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R &&
                            !Environment.isExternalStorageManager()
                        ) {
                            // Also request runtime media permissions so MediaStore works immediately.
                            requestRuntimeMediaPermissions()
                            try {
                                val intent = Intent(
                                    Settings.ACTION_MANAGE_APP_ALL_FILES_ACCESS_PERMISSION,
                                    Uri.parse("package:$packageName")
                                )
                                startActivity(intent)
                            } catch (_: Throwable) {
                                startActivity(Intent(Settings.ACTION_MANAGE_ALL_FILES_ACCESS_PERMISSION))
                            }
                            result.success(hasFullOrMediaPermission())
                        } else {
                            pendingPermResult = result
                            requestRuntimeMediaPermissions()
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
                            }
                            startActivity(i)
                            result.success(true)
                        }
                    }

                    "deleteOriginalAndRefreshGallery" -> {
                        val path = call.argument<String>("path") ?: ""
                        ioExecutor.execute {
                            var deleted = false
                            try {
                                val f = File(path)
                                if (f.exists()) {
                                    deleted = f.delete()
                                }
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

                override fun onAuthenticationFailed() {
                    // User can retry inside system prompt.
                }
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

    private fun hasFullOrMediaPermission(): Boolean {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R &&
            Environment.isExternalStorageManager()
        ) {
            return true
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            val img = ContextCompat.checkSelfPermission(this, Manifest.permission.READ_MEDIA_IMAGES)
            val vid = ContextCompat.checkSelfPermission(this, Manifest.permission.READ_MEDIA_VIDEO)
            return img == PackageManager.PERMISSION_GRANTED || vid == PackageManager.PERMISSION_GRANTED
        }
        return ContextCompat.checkSelfPermission(
            this,
            Manifest.permission.READ_EXTERNAL_STORAGE
        ) == PackageManager.PERMISSION_GRANTED
    }

    private fun requestRuntimeMediaPermissions() {
        val perms = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            arrayOf(
                Manifest.permission.READ_MEDIA_IMAGES,
                Manifest.permission.READ_MEDIA_VIDEO,
                Manifest.permission.READ_MEDIA_AUDIO
            )
        } else {
            arrayOf(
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
            packageManager.getInstalledApplications(PackageManager.GET_META_DATA)
                .count { (it.flags and ApplicationInfo.FLAG_SYSTEM) == 0 }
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
            "hasPermission" to hasFullOrMediaPermission(),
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
        } catch (_: Throwable) {
            // Fall back smoothly if permission has not been granted yet.
        }
        return results
    }

    private fun queryInstalledUserApps(): List<Map<String, Any>> {
        val list = mutableListOf<Map<String, Any>>()
        try {
            val pm = packageManager
            val packages = pm.getInstalledApplications(PackageManager.GET_META_DATA)
            val obbRoot = File(Environment.getExternalStorageDirectory(), "Android/obb")
            for (app in packages) {
                if ((app.flags and ApplicationInfo.FLAG_SYSTEM) != 0) continue
                val apkFile = File(app.sourceDir)
                val splitDirs = app.splitPublicSourceDirs ?: emptyArray()
                var totalSize = apkFile.length()
                for (sp in splitDirs) {
                    totalSize += File(sp).length()
                }
                val obbDir = File(obbRoot, app.packageName)
                val hasObb = obbDir.exists() && (obbDir.listFiles()?.isNotEmpty() == true)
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
                        "permissions" to perms
                    )
                )
            }
            list.sortByDescending { (it["sizeBytes"] as? Long) ?: 0L }
        } catch (_: Throwable) {}
        return list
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
            pendingPermResult?.success(hasFullOrMediaPermission())
            pendingPermResult = null
        }
    }

    @Deprecated("Handled for SAF folder and document picking")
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
