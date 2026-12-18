package com.example.ble_attendance_mobile

import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.provider.Settings
import android.view.WindowManager
import androidx.core.content.FileProvider
import androidx.core.content.pm.PackageInfoCompat
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.security.MessageDigest
import java.util.Locale

class MainActivity : FlutterFragmentActivity() {
    companion object {
        private const val BRIGHTNESS_CHANNEL = "ble_attendance_mobile/screen_brightness"
        private const val UPDATER_CHANNEL = "ble_attendance_mobile/app_updater"
    }

    private var savedScreenBrightness: Float? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            BRIGHTNESS_CHANNEL,
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "boostMax" -> {
                    runOnUiThread {
                        boostWindowBrightness()
                        result.success(true)
                    }
                }
                "restore" -> {
                    runOnUiThread {
                        restoreWindowBrightness()
                        result.success(true)
                    }
                }
                else -> result.notImplemented()
            }
        }

        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            UPDATER_CHANNEL,
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "getAppInfo" -> {
                    try {
                        val packageInfo = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                            packageManager.getPackageInfo(
                                packageName,
                                PackageManager.PackageInfoFlags.of(0),
                            )
                        } else {
                            @Suppress("DEPRECATION")
                            packageManager.getPackageInfo(packageName, 0)
                        }
                        result.success(
                            mapOf(
                                "versionName" to (packageInfo.versionName ?: "0.0.0"),
                                "versionCode" to PackageInfoCompat.getLongVersionCode(packageInfo).toInt(),
                                "supportedAbis" to Build.SUPPORTED_ABIS.toList(),
                            ),
                        )
                    } catch (e: Exception) {
                        result.error("app_info_failed", e.message, null)
                    }
                }
                "verifyApk" -> {
                    val filePath = call.argument<String>("filePath")
                    val expectedSha256 = call.argument<String>("expectedSha256")
                    val expectedSize = call.argument<Number>("expectedSize")?.toLong()
                    if (filePath.isNullOrBlank()) {
                        result.error("invalid_args", "Missing APK file path.", null)
                        return@setMethodCallHandler
                    }
                    val apkFile = File(filePath)
                    if (!apkFile.exists()) {
                        result.error("missing_apk", "Downloaded APK not found.", null)
                        return@setMethodCallHandler
                    }
                    val failure = verifyApkFile(apkFile, expectedSize, expectedSha256)
                    if (failure != null) {
                        apkFile.delete()
                        result.success(mapOf("valid" to false, "reason" to failure))
                    } else {
                        result.success(mapOf("valid" to true))
                    }
                }
                "installApk" -> {
                    val filePath = call.argument<String>("filePath")
                    val expectedSha256 = call.argument<String>("expectedSha256")
                    val expectedSize = call.argument<Number>("expectedSize")?.toLong()
                    if (filePath.isNullOrBlank()) {
                        result.error("invalid_args", "Missing APK file path.", null)
                        return@setMethodCallHandler
                    }
                    val apkFile = File(filePath)
                    if (!apkFile.exists()) {
                        result.error("missing_apk", "Downloaded APK not found.", null)
                        return@setMethodCallHandler
                    }
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O &&
                        !packageManager.canRequestPackageInstalls()
                    ) {
                        val settingsIntent = Intent(
                            Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                            Uri.parse("package:$packageName"),
                        ).apply {
                            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                        }
                        startActivity(settingsIntent)
                        result.success(mapOf("status" to "needs_permission"))
                        return@setMethodCallHandler
                    }
                    val failure = verifyApkFile(apkFile, expectedSize, expectedSha256)
                    if (failure != null) {
                        apkFile.delete()
                        result.error("invalid_apk", failure, null)
                        return@setMethodCallHandler
                    }
                    try {
                        val apkUri = FileProvider.getUriForFile(
                            this,
                            "$packageName.update_provider",
                            apkFile,
                        )
                        @Suppress("DEPRECATION")
                        val installIntent = Intent(Intent.ACTION_INSTALL_PACKAGE).apply {
                            setDataAndType(apkUri, "application/vnd.android.package-archive")
                            putExtra(Intent.EXTRA_NOT_UNKNOWN_SOURCE, true)
                            putExtra(Intent.EXTRA_RETURN_RESULT, true)
                            addFlags(
                                Intent.FLAG_GRANT_READ_URI_PERMISSION or
                                    Intent.FLAG_ACTIVITY_NEW_TASK,
                            )
                        }
                        try {
                            startActivity(installIntent)
                        } catch (_: Exception) {
                            val fallbackIntent = Intent(Intent.ACTION_VIEW).apply {
                                setDataAndType(apkUri, "application/vnd.android.package-archive")
                                addFlags(
                                    Intent.FLAG_GRANT_READ_URI_PERMISSION or
                                        Intent.FLAG_ACTIVITY_NEW_TASK,
                                )
                            }
                            startActivity(fallbackIntent)
                        }
                        result.success(mapOf("status" to "launched"))
                    } catch (e: Exception) {
                        result.error("install_failed", e.message, null)
                    }
                }
                else -> result.notImplemented()
            }
        }
    }

    private fun verifyApkFile(
        file: File,
        expectedSize: Long?,
        expectedSha256: String?,
    ): String? {
        if (expectedSize != null && expectedSize > 0 && file.length() != expectedSize) {
            return "Downloaded APK size does not match the release"
        }
        if (expectedSha256.isNullOrBlank()) {
            return "Downloaded APK checksum is missing"
        }
        val digest = MessageDigest.getInstance("SHA-256")
        file.inputStream().use { input ->
            val buffer = ByteArray(64 * 1024)
            while (true) {
                val read = input.read(buffer)
                if (read == -1) break
                digest.update(buffer, 0, read)
            }
        }
        val actual = digest.digest().joinToString("") { "%02x".format(Locale.ROOT, it) }
        if (!expectedSha256.equals(actual, ignoreCase = true)) {
            return "Downloaded APK failed its SHA-256 check"
        }
        val archive = try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                packageManager.getPackageArchiveInfo(
                    file.absolutePath,
                    PackageManager.PackageInfoFlags.of(
                        PackageManager.GET_SIGNING_CERTIFICATES.toLong(),
                    ),
                )
            } else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                @Suppress("DEPRECATION")
                packageManager.getPackageArchiveInfo(
                    file.absolutePath,
                    PackageManager.GET_SIGNING_CERTIFICATES,
                )
            } else {
                @Suppress("DEPRECATION")
                packageManager.getPackageArchiveInfo(
                    file.absolutePath,
                    PackageManager.GET_SIGNATURES,
                )
            }
        } catch (_: Exception) {
            null
        }
        if (archive?.packageName != packageName) {
            return "Downloaded APK is not $packageName"
        }

        val installedSigners = getPackageSigningDigests(packageInfo = getInstalledPackageInfoWithSignatures())
        val archiveSigners = getPackageSigningDigests(packageInfo = archive)
        if (installedSigners.isEmpty() || archiveSigners.isEmpty() ||
            installedSigners.intersect(archiveSigners).isEmpty()
        ) {
            return "Downloaded APK signing certificate does not match the installed app"
        }
        return null
    }

    private fun getInstalledPackageInfoWithSignatures(): android.content.pm.PackageInfo? {
        return try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                packageManager.getPackageInfo(
                    packageName,
                    PackageManager.PackageInfoFlags.of(
                        PackageManager.GET_SIGNING_CERTIFICATES.toLong(),
                    ),
                )
            } else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                @Suppress("DEPRECATION")
                packageManager.getPackageInfo(
                    packageName,
                    PackageManager.GET_SIGNING_CERTIFICATES,
                )
            } else {
                @Suppress("DEPRECATION")
                packageManager.getPackageInfo(
                    packageName,
                    PackageManager.GET_SIGNATURES,
                )
            }
        } catch (_: Exception) {
            null
        }
    }

    private fun getPackageSigningDigests(
        packageInfo: android.content.pm.PackageInfo?,
    ): Set<String> {
        if (packageInfo == null) return emptySet()
        val signatures = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            packageInfo.signingInfo?.apkContentsSigners
        } else {
            @Suppress("DEPRECATION")
            packageInfo.signatures
        } ?: return emptySet()
        return signatures.map { sig ->
            val sha = MessageDigest.getInstance("SHA-256")
            sha.digest(sig.toByteArray()).joinToString("") { "%02x".format(Locale.ROOT, it) }
        }.toSet()
    }

    override fun onPause() {
        restoreWindowBrightness()
        super.onPause()
    }

    override fun onDestroy() {
        restoreWindowBrightness()
        super.onDestroy()
    }

    private fun boostWindowBrightness() {
        val attrs = window.attributes
        if (savedScreenBrightness == null) {
            savedScreenBrightness = attrs.screenBrightness
        }
        attrs.screenBrightness = WindowManager.LayoutParams.BRIGHTNESS_OVERRIDE_FULL
        window.attributes = attrs
    }

    private fun restoreWindowBrightness() {
        val previous = savedScreenBrightness ?: return
        savedScreenBrightness = null
        val attrs = window.attributes
        attrs.screenBrightness = previous
        window.attributes = attrs
    }
}
