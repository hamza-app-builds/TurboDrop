package com.turbodrop.turbodrop

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class AppBundleManifestPolicyTest {
    private val packageName = "org.example.reader"

    @Test
    fun acceptsMatchingBaseSplitsAndExpansionFiles() {
        assertTrue(
            AppBundleManifestPolicy.isCoherent(
                versionCode = 120L,
                packageName = packageName,
                apkVersionCodes = listOf(120L, 120L, 120L),
                obbEntryNames = listOf(
                    "obb/main.120.org.example.reader.obb",
                    "obb/patch.120.org.example.reader.obb",
                ),
            ),
        )
    }

    @Test
    fun acceptsMatchingApksWithoutExpansionFiles() {
        assertTrue(
            AppBundleManifestPolicy.isCoherent(
                versionCode = 120L,
                packageName = packageName,
                apkVersionCodes = listOf(120L),
                obbEntryNames = emptyList(),
            ),
        )
    }

    @Test
    fun rejectsSplitWithDifferentVersionCode() {
        assertFalse(
            AppBundleManifestPolicy.isCoherent(
                versionCode = 120L,
                packageName = packageName,
                apkVersionCodes = listOf(120L, 119L),
                obbEntryNames = emptyList(),
            ),
        )
    }

    @Test
    fun rejectsExpansionFileWithDifferentVersionCode() {
        assertFalse(
            AppBundleManifestPolicy.isCoherent(
                versionCode = 120L,
                packageName = packageName,
                apkVersionCodes = listOf(120L),
                obbEntryNames = listOf("obb/main.119.org.example.reader.obb"),
            ),
        )
    }

    @Test
    fun rejectsExpansionFileForDifferentPackage() {
        assertFalse(
            AppBundleManifestPolicy.isCoherent(
                versionCode = 120L,
                packageName = packageName,
                apkVersionCodes = listOf(120L),
                obbEntryNames = listOf("obb/main.120.org.example.other.obb"),
            ),
        )
    }

    @Test
    fun rejectsMalformedExpansionFileName() {
        assertFalse(
            AppBundleManifestPolicy.isCoherent(
                versionCode = 120L,
                packageName = packageName,
                apkVersionCodes = listOf(120L),
                obbEntryNames = listOf("obb/random-expansion.obb"),
            ),
        )
    }

    @Test
    fun rejectsEmptyOrInvalidVersionMetadata() {
        assertFalse(
            AppBundleManifestPolicy.isCoherent(
                versionCode = 0L,
                packageName = packageName,
                apkVersionCodes = listOf(0L),
                obbEntryNames = emptyList(),
            ),
        )
        assertFalse(
            AppBundleManifestPolicy.isCoherent(
                versionCode = 120L,
                packageName = packageName,
                apkVersionCodes = emptyList(),
                obbEntryNames = emptyList(),
            ),
        )
    }
}
