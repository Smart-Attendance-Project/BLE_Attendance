plugins {
    id("com.android.application")
    id("kotlin-android")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

import java.util.Properties
import java.io.FileInputStream

val keyPropertiesFile = rootProject.file("key.properties")
val keyProperties = Properties()
if (keyPropertiesFile.exists()) {
    FileInputStream(keyPropertiesFile).use { keyProperties.load(it) }
}

// Only use the release key when every required value is present.  Previously a
// key.properties file with blank values (for example when CI secrets were not
// configured) was still treated as valid and the build failed deep inside
// packageRelease with a cryptic KeytoolException.
val requiredSigningKeys = listOf("storeFile", "storePassword", "keyAlias", "keyPassword")
val releaseStoreFilePath = keyProperties.getProperty("storeFile")
val hasReleaseSigning =
    keyPropertiesFile.exists() &&
        requiredSigningKeys.all { !keyProperties.getProperty(it).isNullOrBlank() } &&
        releaseStoreFilePath != null &&
        file(releaseStoreFilePath).exists()

if (!hasReleaseSigning) {
    logger.warn(
        "Release signing is not configured (missing key.properties or one of " +
            "${requiredSigningKeys.joinToString()}); the release APK will be signed " +
            "with the debug key."
    )
}

android {
    namespace = "com.example.ble_attendance_mobile"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    kotlinOptions {
        jvmTarget = JavaVersion.VERSION_17.toString()
    }

    signingConfigs {
        if (hasReleaseSigning) {
            create("release") {
                storeFile = file(checkNotNull(releaseStoreFilePath))
                storePassword = keyProperties.getProperty("storePassword")
                keyAlias = keyProperties.getProperty("keyAlias")
                keyPassword = keyProperties.getProperty("keyPassword")
                keyProperties.getProperty("storeType")
                    ?.takeIf { it.isNotBlank() }
                    ?.let { storeType = it }
            }
        }
    }

    defaultConfig {
        // TODO: Specify your own unique Application ID (https://developer.android.com/studio/build/application-id.html).
        applicationId = "com.example.ble_attendance_mobile"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    // tflite_flutter loads models via memory-mapped I/O, which requires the
    // model files (.tflite and .bin) to be stored uncompressed in the APK.
    // Without this, Android's asset packager compresses them and the
    // interpreter throws "unable to load asset" at runtime.
    androidResources {
        noCompress += listOf("tflite", "bin")
    }

    buildTypes {
        release {
            signingConfig = if (hasReleaseSigning) {
                signingConfigs.getByName("release")
            } else {
                signingConfigs.getByName("debug")
            }
            proguardFiles(
                getDefaultProguardFile("proguard-android-optimize.txt"),
                "proguard-rules.pro"
            )
        }
    }
}

flutter {
    source = "../.."
}
