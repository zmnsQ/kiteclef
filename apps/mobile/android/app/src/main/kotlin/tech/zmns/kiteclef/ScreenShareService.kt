package tech.zmns.kiteclef

import android.app.*
import android.content.Context
import android.content.Intent
import android.content.BroadcastReceiver
import android.content.IntentFilter
import android.content.pm.ServiceInfo
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.PixelFormat
import android.hardware.display.DisplayManager
import android.hardware.display.VirtualDisplay
import android.media.ImageReader
import android.media.projection.MediaProjection
import android.media.projection.MediaProjectionManager
import android.os.*
import java.io.ByteArrayOutputStream
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.math.roundToInt
import kotlin.math.sqrt

/** One foreground capture for one user-approved session. A process restart
 * always requires the system selector and a new media projection token. */
internal class ScreenShareService : Service() {
    companion object {
        const val START = "rd.share.start"
        const val STOP = "rd.share.stop"
        var onStarted: ((String?) -> Unit)? = null
        var onFrame: ((ByteArray) -> Unit)? = null
        var onEnded: ((String) -> Unit)? = null

        fun boundedJpeg(frame: ByteArray): ByteArray {
            require(frame.size in 4..4_194_304)
            val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
            BitmapFactory.decodeByteArray(frame, 0, frame.size, bounds)
            val w = bounds.outWidth
            val h = bounds.outHeight
            require(bounds.outMimeType == "image/jpeg" && w in 1..1280 && h in 1..1280)
            if (frame.size <= 49152 && w * h <= 921600) return frame
            var bitmap = checkNotNull(BitmapFactory.decodeByteArray(frame, 0, frame.size))
            try {
                var scale = minOf(1.0, sqrt(921600.0 / (w * h)))
                while (true) {
                    val width = (bitmap.width * scale).toInt().coerceAtLeast(1)
                    val height = (bitmap.height * scale).toInt().coerceAtLeast(1)
                    val resized = Bitmap.createScaledBitmap(bitmap, width, height, true)
                    if (resized !== bitmap) { bitmap.recycle(); bitmap = resized }
                    val output = ByteArrayOutputStream()
                    check(bitmap.compress(Bitmap.CompressFormat.JPEG, 65, output))
                    if (output.size() <= 49152) return output.toByteArray()
                    scale = 0.72
                }
            } finally { bitmap.recycle() }
        }
    }
    private val main = Handler(Looper.getMainLooper())
    private lateinit var worker: HandlerThread
    private lateinit var frames: Handler
    private var projection: MediaProjection? = null
    private var reader: ImageReader? = null
    private var display: VirtualDisplay? = null
    private var last = 0L
    private val delivering = AtomicBoolean()
    @Volatile private var stopped = false
    private val screenOff = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            if (intent.action == Intent.ACTION_SCREEN_OFF && !stopped) {
                onEnded?.invoke("屏幕已锁定，共享已停止")
                stopSelf()
            }
        }
    }

    override fun onBind(intent: Intent?) = null
    override fun onCreate() {
        super.onCreate()
        registerReceiver(screenOff, IntentFilter(Intent.ACTION_SCREEN_OFF))
        worker = HandlerThread("rd.screen.capture").also { it.start() }
        frames = Handler(worker.looper)
    }
    private val projectionCallback = object : MediaProjection.Callback() {
        override fun onStop() {
            if (!stopped) onEnded?.invoke("系统已停止屏幕共享")
            stopSelf()
        }
        override fun onCapturedContentResize(width: Int, height: Int) {
            if (!stopped && width > 0 && height > 0 && display != null) {
                runCatching { resize(width, height) }.onFailure { onEnded?.invoke("共享画面尺寸不可用"); stopSelf() }
            }
        }
    }
    @Suppress("DEPRECATION")
    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action != START || onStarted == null || onFrame == null) {
            if (intent?.action == STOP) onEnded?.invoke("已从通知停止屏幕共享")
            stopSelf()
            return START_NOT_STICKY
        }
        try {
            check(!(getSystemService(Context.KEYGUARD_SERVICE) as KeyguardManager).isDeviceLocked) { "设备已锁定" }
            val manager = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            val channelId = "remote-screen-share"
            val builder = if (Build.VERSION.SDK_INT >= 26) {
                manager.createNotificationChannel(NotificationChannel(channelId, "屏幕共享", NotificationManager.IMPORTANCE_LOW))
                Notification.Builder(this, channelId)
            } else Notification.Builder(this)
            val stop = PendingIntent.getService(this, 101, Intent(this, ScreenShareService::class.java).setAction(STOP),
                PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
            val n = builder.setContentTitle("正在共享屏幕").setContentText("点按可立即停止共享")
                .setSmallIcon(android.R.drawable.presence_video_online).setContentIntent(stop)
                .addAction(android.R.drawable.ic_media_pause, "停止共享", stop).setOngoing(true).build()
            if (Build.VERSION.SDK_INT >= 29) startForeground(101, n, ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION)
            else startForeground(101, n)
            val token = intent.getParcelableExtra<Intent>("consent") ?: error("缺少系统共享许可")
            val mp = getSystemService(Context.MEDIA_PROJECTION_SERVICE) as MediaProjectionManager
            projection = checkNotNull(mp.getMediaProjection(Activity.RESULT_OK, token))
            projection!!.registerCallback(projectionCallback, main)
            val metrics = resources.displayMetrics
            resize(metrics.widthPixels, metrics.heightPixels)
            onStarted?.invoke(null)
        } catch (e: Exception) {
            onStarted?.invoke(e.localizedMessage ?: "屏幕共享不可用")
            stopSelf()
        }
        return START_NOT_STICKY
    }
    private fun resize(width: Int, height: Int) {
        val scale = minOf(1.0, 1280.0 / maxOf(width, height))
        val w = (width * scale).roundToInt().coerceAtLeast(1)
        val h = (height * scale).roundToInt().coerceAtLeast(1)
        val old = reader
        if (old?.width == w && old.height == h) return
        val next = ImageReader.newInstance(w, h, PixelFormat.RGBA_8888, 2)
        reader = next
        next.setOnImageAvailableListener({ source ->
            if (!stopped) {
                try { encodeLatest(source) }
                catch (_: Exception) {
                    main.post { if (reader === source && !stopped) { onEnded?.invoke("共享画面中断"); stopSelf() } }
                }
            }
        }, frames)
        val density = resources.displayMetrics.densityDpi
        val current = display
        if (current == null) {
            display = checkNotNull(projection!!.createVirtualDisplay("用户授权的屏幕共享", w, h, density,
                DisplayManager.VIRTUAL_DISPLAY_FLAG_AUTO_MIRROR, next.surface, null, main))
        } else {
            current.resize(w, h, density)
            current.surface = next.surface
        }
        old?.setOnImageAvailableListener(null, null)
        if (old != null) frames.post { old.close() }
    }
    private fun encodeLatest(source: ImageReader) {
        val image = source.acquireLatestImage() ?: return
        image.use {
            val now = SystemClock.elapsedRealtime()
            if (now - last < 165 || delivering.get()) return
            last = now
            val plane = it.planes[0]
            val rowBytes = it.width * 4
            check(plane.pixelStride == 4 && plane.rowStride >= rowBytes)
            val pixels = plane.buffer
            // Some producers omit the last row's trailing padding.
            val fullRows = pixels.remaining() >= plane.rowStride * it.height
            val padded = Bitmap.createBitmap(if (fullRows) plane.rowStride / 4 else it.width,
                it.height, Bitmap.Config.ARGB_8888)
            try {
                if (fullRows) padded.copyPixelsFromBuffer(pixels)
                else {
                    val tight = java.nio.ByteBuffer.allocate(rowBytes * it.height)
                    val row = pixels.duplicate()
                    for (y in 0 until it.height) {
                        row.clear()
                        row.position(y * plane.rowStride)
                        row.limit(y * plane.rowStride + rowBytes)
                        tight.put(row)
                    }
                    tight.flip()
                    padded.copyPixelsFromBuffer(tight)
                }
                val cropped = Bitmap.createBitmap(padded, 0, 0, it.width, it.height)
                val bytes = try {
                    ByteArrayOutputStream().use { stream ->
                        if (!cropped.compress(Bitmap.CompressFormat.JPEG, 70, stream)) return
                        stream.toByteArray()
                    }
                } finally { if (cropped !== padded) cropped.recycle() }
                delivering.set(true)
                main.post {
                    try { if (!stopped) onFrame?.invoke(bytes) }
                    finally { delivering.set(false) }
                }
            } finally { padded.recycle() }
        }
    }
    override fun onDestroy() {
        stopped = true
        unregisterReceiver(screenOff)
        projection?.unregisterCallback(projectionCallback)
        display?.release()
        reader?.let { it.setOnImageAvailableListener(null, null); frames.post { it.close() } }
        projection?.stop()
        worker.quitSafely()
        stopForeground(STOP_FOREGROUND_REMOVE)
        super.onDestroy()
    }
}
