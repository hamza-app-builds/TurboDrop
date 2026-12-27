plugins {
    id("com.android.application")
    id("dev.flutter.flutter-gradle-plugin")
}

android {
    namespace = "com.turbodrop.turbodrop"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        applicationId = "com.turbodrop.turbodrop"
        minSdk = maxOf(flutter.minSdkVersion, 24)
        // Android 14 (API 34) maximizes compatibility across Android 7–16 OEM installers.
        targetSdk = 34
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    buildFeatures {
        resValues = true
    }

    signingConfigs {
        create("release") {
            val ksPath = System.getenv("TURBODROP_KEYSTORE_PATH")
            if (!ksPath.isNullOrBlank() && file(ksPath).exists()) {
                storeFile = file(ksPath)
                storePassword = System.getenv("TURBODROP_KEYSTORE_PASS")
                keyAlias = System.getenv("TURBODROP_KEY_ALIAS")
                keyPassword = System.getenv("TURBODROP_KEY_PASS")
            }
            enableV1Signing = true
            enableV2Signing = true
            enableV3Signing = true
        }
    }

    flavorDimensions += "edition"
    productFlavors {
        create("lite") {
            dimension = "edition"
            applicationIdSuffix = ".lite"
            versionNameSuffix = "-lite"
            resValue("string", "app_name", "TurboDrop Lite")
        }
        create("ultra") {
            dimension = "edition"
            versionNameSuffix = "-ultra"
            resValue("string", "app_name", "TurboDrop Ultra")
        }
    }

    buildTypes {
        release {
            val ksPath = System.getenv("TURBODROP_KEYSTORE_PATH")
            val isCi = System.getenv("CI") == "true"
            signingConfig = if (!ksPath.isNullOrBlank() && file(ksPath).exists()) {
                signingConfigs.getByName("release")
            } else if (isCi) {
                throw GradleException("Missing TURBODROP_KEYSTORE_PATH in CI release build — refusing to sign release APK with debug key!")
            } else {
                signingConfigs.getByName("debug")
            }
            isMinifyEnabled = false
            isShrinkResources = false
        }
    }
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

flutter {
    source = "../.."
}

dependencies {
    implementation("androidx.core:core-ktx:1.13.1")
    implementation("androidx.biometric:biometric:1.1.0")
    implementation("androidx.fragment:fragment-ktx:1.8.4")
    // Real ISO-18004 QR Code Generator + Built-in Autofocus Camera QR Scanner
    implementation("com.google.zxing:core:3.5.3")
    implementation("com.journeyapps:zxing-android-embedded:4.3.0")
}
