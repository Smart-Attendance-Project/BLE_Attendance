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
                "installApk" -> {
                    val filePath = call.argument<String>("filePath")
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
                    try {
                        val apkUri = FileProvider.getUriForFile(
                            this,
                            "$packageName.update_provider",
                            apkFile,
                        )
                        val installIntent = Intent(Intent.ACTION_VIEW).apply {
                            setDataAndType(apkUri, "application/vnd.android.package-archive")
                            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                        }
                        startActivity(installIntent)
                        result.success(mapOf("status" to "launched"))
                    } catch (e: Exception) {
                        result.error("install_failed", e.message, null)
                    }
                }
                else -> result.notImplemented()
            }
        }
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
