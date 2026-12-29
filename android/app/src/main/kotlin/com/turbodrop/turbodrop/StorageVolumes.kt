package com.turbodrop.turbodrop

import android.content.Context
import android.os.Build
import android.os.Environment
import android.os.StatFs
import android.os.storage.StorageManager
import java.io.File

/**
 * Discovers every storage volume the device exposes (primary internal
 * storage plus removable SD cards / USB volumes), including volumes that
 * are present but not currently mounted.
 *
 * Kept separate from MainActivity so the file browser's storage roots can
 * be maintained without touching transfer/QR/connection code.
 *
 * Each entry is a MethodChannel-friendly map:
 *  - id: stable-ish identifier (volume UUID when available, else path)
 *  - path: volume root directory ("" when unknown, e.g. unmounted card
 *    on API < 30 where no directory can be derived)
 *  - description: system description, e.g. "Internal storage" / card name
 *  - isPrimary / isRemovable / isEmulated
 *  - state: Environment.MEDIA_* string ("mounted", "unmounted", ...)
 *  - totalBytes / freeBytes: StatFs figures, 0 when not mounted
 *  - readable: root can actually be listed right now (false when the
 *    all-files-access permission is missing on Android 11+, even if a
 *    media permission was granted)
 */
object StorageVolumes {

    fun list(context: Context): List<Map<String, Any?>> {
        val externalRoots = externalVolumeRoots(context)
        val primaryRoot = Environment.getExternalStorageDirectory().absolutePath
        // Roots of non-primary volumes, used as a path fallback on
        // API < 30 where StorageVolume.directory does not exist.
        val removableCandidates = externalRoots
            .filter { it != primaryRoot }
            .toMutableList()

        val volumes = try {
            val manager =
                context.getSystemService(Context.STORAGE_SERVICE) as? StorageManager
            manager?.storageVolumes ?: emptyList()
        } catch (_: Throwable) {
            emptyList()
        }

        val entries = mutableListOf<Map<String, Any?>>()
        for (volume in volumes) {
            val directoryPath = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                try {
                    volume.directory?.absolutePath
                } catch (_: Throwable) {
                    null
                }
            } else {
                null
            }
            val path = directoryPath ?: when {
                volume.isPrimary -> primaryRoot
                removableCandidates.isNotEmpty() -> removableCandidates.removeAt(0)
                else -> ""
            }
            val state = try {
                volume.state.ifEmpty { Environment.MEDIA_UNKNOWN }
            } catch (_: Throwable) {
                if (path.isNotEmpty()) {
                    Environment.getExternalStorageState(File(path))
                } else {
                    Environment.MEDIA_UNKNOWN
                }
            }
            val description = try {
                volume.getDescription(context) ?: ""
            } catch (_: Throwable) {
                ""
            }
            val uuid = try {
                volume.uuid ?: ""
            } catch (_: Throwable) {
                ""
            }
            entries.add(
                entry(
                    id = uuid.ifEmpty { path.ifEmpty { description } },
                    path = path,
                    description = description,
                    isPrimary = volume.isPrimary,
                    isRemovable = volume.isRemovable,
                    isEmulated = volume.isEmulated,
                    state = state
                )
            )
        }

        // Fallbacks for OEMs / API levels where storageVolumes comes back
        // empty or misses a mounted removable root that
        // getExternalFilesDirs can see. Dart-side normalization dedupes.
        if (entries.none { it["isPrimary"] == true }) {
            entries.add(
                0,
                entry(
                    id = primaryRoot,
                    path = primaryRoot,
                    description = "",
                    isPrimary = true,
                    isRemovable = false,
                    isEmulated = true,
                    state = Environment.getExternalStorageState(File(primaryRoot))
                )
            )
        }
        val knownPaths = entries.mapNotNull { it["path"] as? String }.toSet()
        for (root in externalRoots) {
            if (root != primaryRoot && root !in knownPaths) {
                entries.add(
                    entry(
                        id = root,
                        path = root,
                        description = "",
                        isPrimary = false,
                        isRemovable = true,
                        isEmulated = false,
                        state = Environment.getExternalStorageState(File(root))
                    )
                )
            }
        }
        return entries
    }

    private fun entry(
        id: String,
        path: String,
        description: String,
        isPrimary: Boolean,
        isRemovable: Boolean,
        isEmulated: Boolean,
        state: String
    ): Map<String, Any?> {
        val mounted = state == Environment.MEDIA_MOUNTED ||
            state == Environment.MEDIA_MOUNTED_READ_ONLY
        var totalBytes = 0L
        var freeBytes = 0L
        var readable = false
        if (mounted && path.isNotEmpty()) {
            val dir = File(path)
            if (dir.exists()) {
                try {
                    val stat = StatFs(path)
                    totalBytes = stat.totalBytes
                    freeBytes = stat.availableBytes
                } catch (_: Throwable) {
                    // Leave zeroes; UI shows the volume without sizes.
                }
                // canRead() alone is not proof: without all-files access
                // on Android 11+ the root reports readable yet listFiles()
                // returns null. Probe the listing itself.
                readable = try {
                    dir.canRead() && dir.listFiles() != null
                } catch (_: Throwable) {
                    false
                }
            }
        }
        return mapOf(
            "id" to id,
            "path" to path,
            "description" to description,
            "isPrimary" to isPrimary,
            "isRemovable" to isRemovable,
            "isEmulated" to isEmulated,
            "state" to state,
            "totalBytes" to totalBytes,
            "freeBytes" to freeBytes,
            "readable" to readable
        )
    }

    /**
     * Volume roots derived from the app-specific external dirs, e.g.
     * /storage/1234-ABCD/Android/data/<pkg>/files -> /storage/1234-ABCD.
     * Entries are null for volumes that are not mounted, so an unmounted
     * card simply yields no candidate root here (its StorageVolume entry
     * still reports the unmounted state).
     */
    private fun externalVolumeRoots(context: Context): List<String> {
        val dirs = try {
            context.getExternalFilesDirs(null)
        } catch (_: Throwable) {
            emptyArray<File?>()
        }
        val roots = mutableListOf<String>()
        for (dir in dirs) {
            val path = dir?.absolutePath ?: continue
            val marker = "/Android/data/"
            val index = path.indexOf(marker)
            val root = if (index > 0) path.substring(0, index) else continue
            if (root.isNotEmpty() && root !in roots) roots.add(root)
        }
        return roots
    }
}
