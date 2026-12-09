package com.example.ble_attendance_mobile

import android.view.WindowManager
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterFragmentActivity() {
    companion object {
        private const val BRIGHTNESS_CHANNEL = "ble_attendance_mobile/screen_brightness"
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
