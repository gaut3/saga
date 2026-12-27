package com.gaut3.saga

import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.net.wifi.WifiManager
import android.os.Build
import android.os.IBinder
import android.os.PowerManager
import androidx.core.app.NotificationCompat
import androidx.core.content.ContextCompat

/**
 * Keeps Saga's downloads running with the screen locked or the app in the
 * background. Android 17 takes an app's network away about 20 s after the
 * screen locks unless it holds a foreground service (measured 2026-12-22,
 * planning/research/Downloads and offline.md), and only playback held one.
 *
 * Up only while files download: Dart starts it when the queue gets work and
 * stops it when the queue is done. The downloading itself stays in Dart
 * (DownloadNotifier); this holds the process's network, a partial wake lock
 * and a Wi-Fi lock, and shows the progress notification.
 *
 * Not exported. START_NOT_STICKY: after a kill there is no Dart to download
 * for; the queue picks up when Saga next opens.
 */
class DownloadService : Service() {

    companion object {
        /**
         * Default importance, kept silent by the notification itself: a low
         * one counts as "silent" to Android, which hides it from the lock
         * screen and the status bar on Pixel's defaults (seen 2026-12-27).
         * An app can't raise a channel's importance, so it's a new id;
         * the first one, "downloads", is deleted.
         */
        private const val CHANNEL_ID = "download_progress"
        private const val OLD_CHANNEL_ID = "downloads"
        private const val NOTIFICATION_ID = 4712
        private const val ACTION_SHOW = "com.gaut3.saga.downloads.SHOW"
        private const val ACTION_STOP = "com.gaut3.saga.downloads.STOP"
        private const val EXTRA_TITLE = "title"
        private const val EXTRA_TEXT = "text"
        private const val EXTRA_PERMILLE = "permille"

        /** The notification's Stop. Set by MainActivity; runs on the main thread. */
        var onStopTapped: (() -> Unit)? = null

        /** Android ended the service (6 h a day for data sync, Android 15+). */
        var onTimedOut: (() -> Unit)? = null

        @Volatile
        private var running = false

        /**
         * A hide that came before the service reached startForeground. Stopping
         * it then would crash the app ("did not then call startForeground"),
         * so it stops itself right after instead.
         */
        @Volatile
        private var stopWhenStarted = false

        /**
         * Starts the service or updates its notification. False when Android
         * refuses the start (from the background, Android 12+); downloads then
         * run without it, and wait if the network goes.
         */
        fun show(context: Context, title: String, text: String, permille: Int?): Boolean {
            stopWhenStarted = false
            if (running) {
                notificationManager(context)
                    .notify(NOTIFICATION_ID, build(context, title, text, permille))
                return true
            }
            val intent = Intent(context, DownloadService::class.java)
                .setAction(ACTION_SHOW)
                .putExtra(EXTRA_TITLE, title)
                .putExtra(EXTRA_TEXT, text)
                .putExtra(EXTRA_PERMILLE, permille ?: -1)
            return try {
                ContextCompat.startForegroundService(context, intent)
                true
            } catch (e: Exception) {
                // ForegroundServiceStartNotAllowedException and kin.
                false
            }
        }

        fun hide(context: Context) {
            if (running) {
                context.stopService(Intent(context, DownloadService::class.java))
            } else {
                stopWhenStarted = true
            }
        }

        private fun notificationManager(context: Context) =
            context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager

        private fun build(context: Context, title: String, text: String, permille: Int?) =
            NotificationCompat.Builder(context, ensureChannel(context))
                .setSmallIcon(R.drawable.ic_launcher_monochrome)
                .setContentTitle(title)
                .setContentText(text)
                .setOngoing(true)
                .setOnlyAlertOnce(true)
                .setSilent(true)
                .setCategory(NotificationCompat.CATEGORY_PROGRESS)
                .setForegroundServiceBehavior(NotificationCompat.FOREGROUND_SERVICE_IMMEDIATE)
                .setProgress(1000, permille ?: 0, permille == null)
                .setContentIntent(openApp(context))
                .addAction(0, "Stop", stopIntent(context))
                .build()

        @Volatile
        private var channelReady = false

        private fun ensureChannel(context: Context): String {
            if (!channelReady && Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                val channel = NotificationChannel(
                    CHANNEL_ID, "Downloads", NotificationManager.IMPORTANCE_DEFAULT
                ).apply {
                    description = "Progress while books download"
                    setShowBadge(false)
                    setSound(null, null)
                    enableVibration(false)
                }
                val manager = notificationManager(context)
                manager.createNotificationChannel(channel)
                try {
                    manager.deleteNotificationChannel(OLD_CHANNEL_ID)
                } catch (e: Exception) {
                    // Refused while a service notification is on it; next time.
                }
                channelReady = true
            }
            return CHANNEL_ID
        }

        private fun openApp(context: Context): PendingIntent? {
            val launch = context.packageManager
                .getLaunchIntentForPackage(context.packageName) ?: return null
            return PendingIntent.getActivity(
                context, 0, launch,
                PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
            )
        }

        private fun stopIntent(context: Context): PendingIntent = PendingIntent.getService(
            context, 1,
            Intent(context, DownloadService::class.java).setAction(ACTION_STOP),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
        )
    }

    private var wakeLock: PowerManager.WakeLock? = null
    private var wifiLock: WifiManager.WifiLock? = null

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == ACTION_STOP) {
            // Dart pauses the run; its queue emptying stops this service.
            onStopTapped?.invoke()
            if (!running) stopSelf()
            return START_NOT_STICKY
        }
        val title = intent?.getStringExtra(EXTRA_TITLE) ?: "Downloading"
        val text = intent?.getStringExtra(EXTRA_TEXT) ?: ""
        val permille = intent?.getIntExtra(EXTRA_PERMILLE, -1)?.takeIf { it >= 0 }
        val notification = build(this, title, text, permille)
        // Within 5 s of startForegroundService, or Android kills the app.
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            startForeground(NOTIFICATION_ID, notification,
                ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC)
        } else {
            startForeground(NOTIFICATION_ID, notification)
        }
        running = true
        if (stopWhenStarted) {
            stopWhenStarted = false
            stopSelf()
            return START_NOT_STICKY
        }
        acquireLocks()
        return START_NOT_STICKY
    }

    /**
     * A foreground service doesn't keep the CPU awake: Audiobookshelf's
     * downloads stalled with the screen off until it took these
     * (audiobookshelf-app #2068). Bounded, in case stop is never called.
     */
    private fun acquireLocks() {
        if (wakeLock == null) {
            wakeLock = (getSystemService(Context.POWER_SERVICE) as PowerManager)
                .newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "saga:downloads")
                .apply { setReferenceCounted(false); acquire(6 * 60 * 60 * 1000L) }
        }
        if (wifiLock == null) {
            @Suppress("DEPRECATION") // the high-perf mode is the one that holds with the screen off
            wifiLock = (applicationContext.getSystemService(Context.WIFI_SERVICE) as WifiManager)
                .createWifiLock(WifiManager.WIFI_MODE_FULL_HIGH_PERF, "saga:downloads")
                .apply { setReferenceCounted(false); acquire() }
        }
    }

    /** Android 15+: data sync's 6 h a day is used up. Stop at once, or crash. */
    override fun onTimeout(startId: Int, fgsType: Int) {
        onTimedOut?.invoke()
        stopSelf()
    }

    override fun onDestroy() {
        running = false
        wakeLock?.let { if (it.isHeld) it.release() }
        wifiLock?.let { if (it.isHeld) it.release() }
        wakeLock = null
        wifiLock = null
        super.onDestroy()
    }
}
