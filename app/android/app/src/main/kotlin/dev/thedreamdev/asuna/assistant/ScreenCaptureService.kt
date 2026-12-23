package dev.thedreamdev.asuna.assistant

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.hardware.display.DisplayManager
import android.graphics.Bitmap
import android.graphics.PixelFormat
import android.media.ImageReader
import android.media.projection.MediaProjection
import android.media.projection.MediaProjectionManager
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.util.Base64
import java.io.ByteArrayOutputStream

/**
 * Takes one screenshot after the user consents to MediaProjection.
 *
 * Android 14+ only hands out a projection to an app with a running
 * `mediaProjection` foreground service, so the consent result starts this
 * service, which captures exactly one frame, hands the PNG back as base64 on
 * the main thread and stops itself. Nothing keeps running afterwards.
 */
class ScreenCaptureService : Service() {

    companion object {
        private const val CHANNEL_ID = "asuna_screen_capture"
        private const val NOTIFICATION_ID = 7102
        private const val EXTRA_RESULT_CODE = "resultCode"
        private const val EXTRA_RESULT_DATA = "resultData"

        /** Captures one frame; [onCaptured] gets base64 PNG or null. */
        fun capture(
            context: Context,
            resultCode: Int,
            data: Intent,
            onCaptured: (String?) -> Unit,
        ) {
            callback = onCaptured
            val intent = Intent(context, ScreenCaptureService::class.java).apply {
                putExtra(EXTRA_RESULT_CODE, resultCode)
                putExtra(EXTRA_RESULT_DATA, data)
            }
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                context.startForegroundService(intent)
            } else {
                context.startService(intent)
            }
        }

        private var callback: ((String?) -> Unit)? = null
    }

    private var projection: MediaProjection? = null
    private var reader: ImageReader? = null

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val manager = getSystemService(NotificationManager::class.java)
            manager.createNotificationChannel(
                NotificationChannel(
                    CHANNEL_ID,
                    "Screen capture",
                    NotificationManager.IMPORTANCE_LOW,
                ),
            )
        }
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val notification: Notification = Notification.Builder(this, CHANNEL_ID)
            .setContentTitle("Asuna")
            .setContentText("Taking a screenshot")
            .setSmallIcon(android.R.drawable.ic_menu_camera)
            .build()
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            startForeground(
                NOTIFICATION_ID,
                notification,
                ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION,
            )
        } else {
            startForeground(NOTIFICATION_ID, notification)
        }

        val resultCode = intent?.getIntExtra(EXTRA_RESULT_CODE, 0) ?: 0
        val data: Intent? = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            intent?.getParcelableExtra(EXTRA_RESULT_DATA, Intent::class.java)
        } else {
            @Suppress("DEPRECATION")
            intent?.getParcelableExtra(EXTRA_RESULT_DATA)
        }
        if (data == null) {
            finish(null)
            return START_NOT_STICKY
        }

        val manager = getSystemService(Context.MEDIA_PROJECTION_SERVICE) as MediaProjectionManager
        val mediaProjection = manager.getMediaProjection(resultCode, data)
        if (mediaProjection == null) {
            finish(null)
            return START_NOT_STICKY
        }
        projection = mediaProjection
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            // Android 14 requires a callback before any virtual display.
            mediaProjection.registerCallback(object : MediaProjection.Callback() {}, null)
        }
        captureOneFrame(mediaProjection)
        return START_NOT_STICKY
    }

    private fun captureOneFrame(mediaProjection: MediaProjection) {
        val metrics = resources.displayMetrics
        val width = metrics.widthPixels
        val height = metrics.heightPixels
        val reader = ImageReader.newInstance(width, height, PixelFormat.RGBA_8888, 2)
        this.reader = reader
        val display = mediaProjection.createVirtualDisplay(
            "asuna-screenshot",
            width,
            height,
            metrics.densityDpi,
            DisplayManager.VIRTUAL_DISPLAY_FLAG_AUTO_MIRROR,
            reader.surface,
            null,
            Handler(Looper.getMainLooper()),
        )
        reader.setOnImageAvailableListener({ source ->
            val image = source.acquireLatestImage()
            if (image == null) return@setOnImageAvailableListener
            val png = try {
                val plane = image.planes[0]
                val pixelStride = plane.pixelStride
                val rowStride = plane.rowStride
                val rowPadding = rowStride - pixelStride * width
                val bitmap = Bitmap.createBitmap(
                    width + rowPadding / pixelStride,
                    height,
                    Bitmap.Config.ARGB_8888,
                )
                bitmap.copyPixelsFromBuffer(plane.buffer)
                val cropped = Bitmap.createBitmap(bitmap, 0, 0, width, height)
                val out = ByteArrayOutputStream()
                cropped.compress(Bitmap.CompressFormat.PNG, 100, out)
                Base64.encodeToString(out.toByteArray(), Base64.NO_WRAP)
            } catch (_: Exception) {
                null
            } finally {
                image.close()
            }
            display?.release()
            finish(png)
        }, Handler(Looper.getMainLooper()))
    }

    /** Hands the frame back once, releases the projection and stops. */
    private fun finish(pngBase64: String?) {
        val done = callback
        callback = null
        reader?.close()
        reader = null
        projection?.stop()
        projection = null
        Handler(Looper.getMainLooper()).post { done?.invoke(pngBase64) }
        stopSelf()
    }
}
