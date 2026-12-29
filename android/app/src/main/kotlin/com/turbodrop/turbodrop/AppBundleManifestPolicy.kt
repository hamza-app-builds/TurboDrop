package com.turbodrop.turbodrop

/**
 * Validates that every APK and standard Android expansion file in a .tdapp
 * bundle belongs to the same declared package/version.
 *
 * The signer fingerprint is verified separately from the actual APK signing
 * certificate. This policy does not establish publisher trust by itself.
 */
internal object AppBundleManifestPolicy {
    private val obbName = Regex(
        "^(main|patch)\\.(\\d+)\\.([A-Za-z][A-Za-z0-9_]*(?:\\.[A-Za-z][A-Za-z0-9_]*)+)\\.obb$"
    )

    fun isCoherent(
        versionCode: Long,
        packageName: String,
        apkVersionCodes: List<Long>,
        obbEntryNames: List<String>,
    ): Boolean {
        if (versionCode <= 0L || packageName.isBlank() || apkVersionCodes.isEmpty()) {
            return false
        }
        if (apkVersionCodes.any { it != versionCode }) return false
        return obbEntryNames.all { entryName ->
            val fileName = entryName.removePrefix("obb/")
            val match = obbName.matchEntire(fileName) ?: return false
            match.groupValues[2].toLongOrNull() == versionCode &&
                match.groupValues[3] == packageName
        }
    }
}
