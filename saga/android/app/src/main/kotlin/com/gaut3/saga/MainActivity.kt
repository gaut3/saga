package com.gaut3.saga

import android.app.AlertDialog
import android.content.pm.PackageManager
import android.content.res.Configuration
import android.os.Build
import android.os.Bundle
import androidx.annotation.RequiresApi
import android.view.Surface
import android.view.SurfaceView
import android.view.View
import android.view.ViewGroup
import com.ryanheise.audioservice.AudioServiceActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : AudioServiceActivity() {

    // Cast lives in the saga_native plugin (CastBridge), so it survives this
    // activity and exists on engines that never had one.

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
            checkSelfPermission(android.Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED
        ) {
            // The phone's own dialog style, light or dark with the system. Unthemed,
            // the builder inherits the activity's Theme.Black/Theme.Light (kept only
            // so the window is ink before Flutter's first frame) and draws a
            // 2010-era dialog.
            val night = (resources.configuration.uiMode and
                Configuration.UI_MODE_NIGHT_MASK) == Configuration.UI_MODE_NIGHT_YES
            AlertDialog.Builder(
                this,
                if (night) android.R.style.Theme_DeviceDefault_Dialog_Alert
                else android.R.style.Theme_DeviceDefault_Light_Dialog_Alert,
            )
                .setTitle("Playback controls")
                .setMessage(
                    "Saga shows a notification with playback controls so you can pause, " +
                    "skip, and see what's playing from your lock screen and notification shade. " +
                    "Without it, the notification may not appear reliably."
                )
                .setPositiveButton("Allow") { _, _ ->
                    requestPermissions(
                        arrayOf(android.Manifest.permission.POST_NOTIFICATIONS), 0
                    )
                }
                .setNegativeButton("Not now", null)
                .show()
        }
    }

    // Scroll-time frame-rate vote (see lib/core/scroll_frame_rate.dart). Flutter
    // renders into one SurfaceView that never states a rate, so adaptive-
    // refresh phones give it the "normal" rate — 60 Hz on a 120 Hz Pixel.
    // Voting on that surface while a list moves lifts it to the display's top
    // rate; a vote of 0 withdraws it. Android clamps the vote to the user's
    // cap (Smooth display off, Battery Saver), so it never overrides them.
    private fun setFrameRateBoost(boost: Boolean) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) return
        val surface = findSurfaceView(window.decorView)?.holder?.surface ?: return
        if (!surface.isValid) return
        try {
            surface.setFrameRate(
                if (boost) maxRefreshRate() else 0f,
                Surface.FRAME_RATE_COMPATIBILITY_DEFAULT,
            )
        } catch (e: Exception) {
            // A surface torn down between the check and the call; the next
            // scroll votes again.
        }
    }

    // API 30+ only, like its one caller (Surface.setFrameRate is API 30):
    // the pre-30 branch through the deprecated windowManager.defaultDisplay
    // could never run, and only drew a CodeQL alert (#15).
    @RequiresApi(Build.VERSION_CODES.R)
    private fun maxRefreshRate(): Float {
        val d = display ?: return 120f
        return d.supportedModes.maxOfOrNull { it.refreshRate } ?: 120f
    }

    private fun findSurfaceView(view: View): SurfaceView? {
        if (view is SurfaceView) return view
        if (view is ViewGroup) {
            for (i in 0 until view.childCount) {
                findSurfaceView(view.getChildAt(i))?.let { return it }
            }
        }
        return null
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger, "com.gaut3.saga/frame_rate"
        ).setMethodCallHandler { call, result ->
            if (call.method == "setBoost") {
                setFrameRateBoost(call.arguments as? Boolean ?: false)
                result.success(null)
            } else {
                result.notImplemented()
            }
        }

        // The download service (DownloadService.kt): Dart shows and hides it
        // with the queue; its Stop and Android's timeout come back here.
        val downloads = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger, "com.gaut3.saga/downloads"
        )
        downloads.setMethodCallHandler { call, result ->
            when (call.method) {
                "show" -> result.success(
                    DownloadService.show(
                        applicationContext,
                        call.argument<String>("title") ?: "Downloading",
                        call.argument<String>("text") ?: "",
                        call.argument<Int>("permille"),
                    )
                )
                "hide" -> {
                    DownloadService.hide(applicationContext)
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }
        DownloadService.onStopTapped = { downloads.invokeMethod("stop", null) }
        DownloadService.onTimedOut = { downloads.invokeMethod("timeout", null) }

        // Free space where downloads go (the app's own storage, on /data),
        // for the download free-space floor. The same figure as Settings ›
        // Storage's free.
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger, "com.gaut3.saga/storage"
        ).setMethodCallHandler { call, result ->
            if (call.method == "freeBytes" || call.method == "space") {
                try {
                    val fs = android.os.StatFs(filesDir.absolutePath)
                    result.success(
                        if (call.method == "freeBytes") fs.availableBytes
                        else mapOf("free" to fs.availableBytes, "total" to fs.totalBytes)
                    )
                } catch (e: Exception) {
                    result.error("statfs", e.javaClass.simpleName, null)
                }
            } else {
                result.notImplemented()
            }
        }
    }
}
