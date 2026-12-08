package tech.zmns.kiteclef

import android.Manifest
import android.app.Activity
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.hardware.input.InputManager
import android.hardware.usb.UsbManager
import android.media.projection.MediaProjectionManager
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.provider.OpenableColumns
import android.view.InputDevice
import android.view.KeyEvent
import android.view.MotionEvent
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.util.UUID
import java.util.concurrent.Executors

class MainActivity : FlutterActivity(), InputManager.InputDeviceListener {
    private val vault by lazy { SecretVault(this) }
    private val io = Executors.newSingleThreadExecutor()
    private val main = Handler(Looper.getMainLooper())
    private val documents by lazy { File(filesDir, "Documents").also { check(it.isDirectory || it.mkdirs()) } }
    private var video: MobileVideo? = null
    private val audio = MobileAudio()
    private var picker: MethodChannel.Result? = null
    private var exportSource: File? = null
    private var mic: MethodChannel.Result? = null
    private var sharing: MethodChannel.Result? = null
    private var projectionRequest: Int? = null
    private var nextProjectionRequest = 20000
    private var shareActive = false
    private var channel: MethodChannel? = null
    private var padSink: EventChannel.EventSink? = null
    private var frameSink: EventChannel.EventSink? = null
    private val pads = mutableMapOf<Int, Pad>()
    private lateinit var padChannel: EventChannel
    private lateinit var frameChannel: EventChannel

    override fun configureFlutterEngine(engine: FlutterEngine) {
        super.configureFlutterEngine(engine)
        val messenger = engine.dartExecutor.binaryMessenger
        channel = MethodChannel(messenger, "rd.mobile/native").also { c ->
            c.setMethodCallHandler { call, result ->
                try { handle(engine, call, result) }
                catch (e: Exception) { result.error("native_unavailable", e.localizedMessage, null) }
            }
        }
        (getSystemService(Context.INPUT_SERVICE) as InputManager).registerInputDeviceListener(this, main)
        padChannel = EventChannel(messenger, "rd.mobile/gamepads")
        padChannel.setStreamHandler(streamHandler({ padSink = it }, { padSink = null; pads.clear() }))
        frameChannel = EventChannel(messenger, "rd.mobile/screen")
        frameChannel.setStreamHandler(streamHandler({ frameSink = it }, { frameSink = null; stopShare() }))
    }
    private fun streamHandler(listen: (EventChannel.EventSink) -> Unit, cancel: () -> Unit) =
        object : EventChannel.StreamHandler {
            override fun onListen(args: Any?, events: EventChannel.EventSink) = listen(events)
            override fun onCancel(args: Any?) = cancel()
        }

    private fun handle(engine: FlutterEngine, call: MethodCall, reply: MethodChannel.Result) {
        when (call.method) {
            "installedUpdateInfo" -> {
                @Suppress("DEPRECATION")
                val version = packageManager.getPackageInfo(packageName, 0).versionName
                reply.success(mapOf("version" to version, "abis" to Build.SUPPORTED_ABIS.toList()))
            }
            "openUpdateUrl" -> {
                val raw = requireNotNull(call.argument<String>("url"))
                val link = java.net.URI(raw)
                require(raw.length <= 4096 && link.scheme.equals("https", ignoreCase = true) &&
                    !link.host.isNullOrBlank() && link.rawUserInfo == null && !link.isOpaque)
                val view = Intent(Intent.ACTION_VIEW, Uri.parse(link.toASCIIString()))
                    .addCategory(Intent.CATEGORY_BROWSABLE)
                // Resolve a general web browser, even when a native app claims the release domain.
                // Android uses the selector for resolution and delivers the original download URL.
                view.selector = Intent(Intent.ACTION_VIEW, Uri.parse("https://browser.invalid/"))
                    .addCategory(Intent.CATEGORY_BROWSABLE)
                startActivity(view)
                reply.success(null)
            }
            "readSecret", "writeSecret", "deleteSecret" -> {
                val key = requireNotNull(call.argument<String>("key"))
                require(key.isNotEmpty() && key.toByteArray().size <= 1024)
                runIO(reply) {
                    when (call.method) {
                        "readSecret" -> vault.read(key)
                        "writeSecret" -> { vault.write(key, requireNotNull(call.argument<String>("value"))); null }
                        else -> { vault.delete(key); null }
                    }
                }
            }
            "deviceDisplayName" -> reply.success(readAndroidDisplayName(contentResolver))
            "documentsPath" -> reply.success(documents.absolutePath)
            "pickFile" -> {
                check(picker == null) { "文件选择器已打开" }
                startActivityForResult(Intent(Intent.ACTION_OPEN_DOCUMENT).setType("*/*")
                    .addCategory(Intent.CATEGORY_OPENABLE), 18041)
                picker = reply
            }
            "exportFile" -> {
                check(picker == null) { "文件选择器已打开" }
                val src = File(requireNotNull(call.argument<String>("path"))).canonicalFile
                require(src.path.startsWith(documents.canonicalPath + File.separator) && src.isFile)
                startActivityForResult(Intent(Intent.ACTION_CREATE_DOCUMENT).setType("application/octet-stream")
                    .addCategory(Intent.CATEGORY_OPENABLE).putExtra(Intent.EXTRA_TITLE, src.name), 18044)
                exportSource = src
                picker = reply
            }
            "requestMicrophone" -> {
                if (checkSelfPermission(Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED) reply.success(true)
                else {
                    check(mic == null)
                    requestPermissions(arrayOf(Manifest.permission.RECORD_AUDIO), 18042)
                    mic = reply
                }
            }
            "peripherals" -> reply.success(peripherals())
            "rumbleGamepad" -> reply.success(rumble(call))
            "openVideo" -> {
                val w = requireNotNull(call.argument<Int>("width")); val h = requireNotNull(call.argument<Int>("height"))
                require(w in 1..4096 && h in 1..4096)
                video?.close()
                video = null
                video = MobileVideo(engine.renderer, w, h)
                reply.success(video!!.id)
            }
            "pushH264" -> {
                val decoder = checkNotNull(video)
                require(decoder.id == call.argument<Number>("textureId")?.toLong())
                val accepted = decoder.push(requireNotNull(call.argument<ByteArray>("bytes")),
                    requireNotNull(call.argument<Number>("ptsUs")).toLong())
                main.removeCallbacks(drain)
                main.postDelayed(drain, 16)
                reply.success(accepted)
            }
            "closeVideo" -> {
                if (video?.id == call.argument<Number>("textureId")?.toLong()) { video?.close(); video = null }
                reply.success(null)
            }
            "playPcm" -> reply.success(audio.play(requireNotNull(call.argument<ByteArray>("bytes")),
                requireNotNull(call.argument<Int>("channels"))))
            "stopAudio" -> { audio.stop(); reply.success(null) }
            "startScreenShare" -> {
                check(sharing == null && !shareActive && frameSink != null) { "当前无法开始共享" }
                val manager = getSystemService(Context.MEDIA_PROJECTION_SERVICE) as MediaProjectionManager
                val request = nextProjectionRequest
                nextProjectionRequest = if (request == 32000) 20000 else request + 1
                startActivityForResult(manager.createScreenCaptureIntent(), request)
                projectionRequest = request
                sharing = reply
            }
            "stopScreenShare" -> { stopShare(); reply.success(null) }
            "projectionJpeg" -> {
                check(shareActive) { "系统屏幕共享已停止" }
                val frame = call.arguments as ByteArray
                runIO(reply) { ScreenShareService.boundedJpeg(frame) }
            }
            else -> reply.notImplemented()
        }
    }
    private val drain = Runnable { runCatching { video?.drain() } }
    private fun runIO(reply: MethodChannel.Result, task: () -> Any?) {
        io.execute {
            try { val value = task(); main.post { reply.success(value) } }
            catch (e: Exception) { main.post { reply.error("native_io", e.localizedMessage, null) } }
        }
    }
    @Deprecated("Activity result callback for embedding")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == 18041) {
            val reply = picker ?: return
            picker = null
            val uri = data?.data
            if (resultCode != Activity.RESULT_OK || uri == null) { reply.success(null); return }
            runIO(reply) {
                val reported = contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use {
                    if (it.moveToFirst()) it.getString(0) else null
                }
                val name = reported?.substringAfterLast('/')?.substringAfterLast('\\')
                    ?.takeIf { it.isNotBlank() && it != "." && it != ".." } ?: "file"
                val dir = File(File(documents, "Imports"), UUID.randomUUID().toString())
                check(dir.mkdirs())
                val dst = File(dir, name)
                try {
                    checkNotNull(contentResolver.openInputStream(uri)).use { source ->
                        dst.outputStream().use { target -> source.copyTo(target) }
                    }
                    dst.absolutePath
                } catch (e: Exception) { dst.delete(); dir.delete(); throw e }
            }
        }
        if (requestCode == 18044) {
            val reply = picker ?: return
            val src = exportSource
            picker = null
            exportSource = null
            val uri = data?.data
            if (resultCode != Activity.RESULT_OK || uri == null || src == null) { reply.success(false); return }
            runIO(reply) {
                checkNotNull(contentResolver.openOutputStream(uri, "wt")).use { target ->
                    src.inputStream().use { source -> source.copyTo(target) }
                }
                true
            }
        }
        if (requestCode == projectionRequest) {
            projectionRequest = null
            val reply = sharing ?: return
            if (data == null || resultCode != Activity.RESULT_OK) {
                sharing = null; reply.error("share_declined", "已取消屏幕共享", null); return
            }
            ScreenShareService.onFrame = { bytes -> frameSink?.success(bytes) }
            ScreenShareService.onStarted = { error ->
                val pending = sharing
                sharing = null
                ScreenShareService.onStarted = null
                shareActive = error == null && pending != null
                if (error == null) pending?.success(null) else pending?.error("share_unavailable", error, null)
            }
            ScreenShareService.onEnded = {
                shareActive = false
                frameSink?.error("share_ended", it, null)
            }
            val intent = Intent(this, ScreenShareService::class.java).setAction(ScreenShareService.START)
                .putExtra("consent", data)
            try {
                if (Build.VERSION.SDK_INT >= 26) startForegroundService(intent) else startService(intent)
            } catch (e: Exception) {
                sharing = null
                stopShare()
                reply.error("share_unavailable", e.localizedMessage, null)
            }
        }
    }
    private fun stopShare() {
        val pendingRequest = projectionRequest
        projectionRequest = null
        if (pendingRequest != null) finishActivity(pendingRequest)
        sharing?.error("share_cancelled", "屏幕共享已取消", null)
        sharing = null
        shareActive = false
        ScreenShareService.onFrame = null
        ScreenShareService.onStarted = null
        ScreenShareService.onEnded = null
        stopService(Intent(this, ScreenShareService::class.java))
    }
    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>, results: IntArray) {
        super.onRequestPermissionsResult(requestCode, permissions, results)
        if (requestCode == 18042) { mic?.success(results.firstOrNull() == PackageManager.PERMISSION_GRANTED); mic = null }
    }
    @Suppress("DEPRECATION")
    private fun rumble(call: MethodCall): Boolean {
        val id = call.argument<String>("id")?.takeIf { it.startsWith("pad-") }?.removePrefix("pad-")?.toIntOrNull() ?: return false
        val controller = InputDevice.getDevice(id) ?: return false
        if (!controller.supportsSource(InputDevice.SOURCE_GAMEPAD) && !controller.supportsSource(InputDevice.SOURCE_JOYSTICK)) return false
        val low = requireNotNull(call.argument<Double>("low"))
        val high = requireNotNull(call.argument<Double>("high"))
        val duration = requireNotNull(call.argument<Int>("durationMs")).toLong()
        require(duration in 0..5000 && low in 0.0..1.0 && high in 0.0..1.0)
        val amplitude = (maxOf(low, high) * 255).toInt()
        val motor = controller.vibrator
        if (!motor.hasVibrator()) return false
        if (duration == 0L || amplitude == 0) motor.cancel()
        else if (Build.VERSION.SDK_INT >= 26) motor.vibrate(android.os.VibrationEffect.createOneShot(duration, amplitude))
        else motor.vibrate(duration)
        return true
    }
    private fun peripherals(): List<Map<String, String>> {
        val devices = mutableListOf<Map<String, String>>()
        val usb = getSystemService(Context.USB_SERVICE) as UsbManager
        for (d in usb.deviceList.values) devices += mapOf("id" to "usb-${d.deviceId}", "name" to
            (runCatching { d.productName }.getOrNull() ?: "USB ${d.vendorId}:${d.productId}"), "kind" to "usb")
        for (id in InputDevice.getDeviceIds()) {
            val d = InputDevice.getDevice(id) ?: continue
            if (d.isVirtual) continue
            if (d.supportsSource(InputDevice.SOURCE_GAMEPAD) || d.supportsSource(InputDevice.SOURCE_JOYSTICK))
                devices += mapOf("id" to "pad-$id", "name" to d.name, "kind" to "gamepad")
        }
        return devices
    }
    private class Pad(val id: Int) {
        var buttons = 0
        var hat = 0
        val axes = DoubleArray(6)
        fun map(): Map<String, Any> = mapOf("id" to "pad-$id", "buttons" to (buttons or hat),
            "lx" to axes[0], "ly" to axes[1], "rx" to axes[2], "ry" to axes[3], "lt" to axes[4], "rt" to axes[5])
    }
    private val keys = listOf(KeyEvent.KEYCODE_BUTTON_A, KeyEvent.KEYCODE_BUTTON_B, KeyEvent.KEYCODE_BUTTON_X,
        KeyEvent.KEYCODE_BUTTON_Y, KeyEvent.KEYCODE_BUTTON_L1, KeyEvent.KEYCODE_BUTTON_R1,
        KeyEvent.KEYCODE_BUTTON_SELECT, KeyEvent.KEYCODE_BUTTON_START, KeyEvent.KEYCODE_BUTTON_THUMBL,
        KeyEvent.KEYCODE_BUTTON_THUMBR, KeyEvent.KEYCODE_DPAD_UP, KeyEvent.KEYCODE_DPAD_DOWN,
        KeyEvent.KEYCODE_DPAD_LEFT, KeyEvent.KEYCODE_DPAD_RIGHT)
    override fun dispatchKeyEvent(event: KeyEvent): Boolean {
        val key = keys.indexOf(event.keyCode)
        if (padSink != null && event.device?.isVirtual == false && key >= 0 && (event.device?.supportsSource(InputDevice.SOURCE_GAMEPAD) == true ||
            event.device?.supportsSource(InputDevice.SOURCE_JOYSTICK) == true)) {
            val p = pads.getOrPut(event.deviceId) { Pad(event.deviceId) }
            val mask = 1 shl key
            p.buttons = if (event.action == KeyEvent.ACTION_UP) p.buttons and mask.inv() else p.buttons or mask
            padSink?.success(p.map()); return true
        }
        return super.dispatchKeyEvent(event)
    }
    override fun dispatchGenericMotionEvent(event: MotionEvent): Boolean {
        if (padSink != null && event.device?.isVirtual == false && event.isFromSource(InputDevice.SOURCE_JOYSTICK) && event.action == MotionEvent.ACTION_MOVE) {
            val p = pads.getOrPut(event.deviceId) { Pad(event.deviceId) }
            val axes = intArrayOf(MotionEvent.AXIS_X, MotionEvent.AXIS_Y, MotionEvent.AXIS_Z, MotionEvent.AXIS_RZ,
                MotionEvent.AXIS_LTRIGGER, MotionEvent.AXIS_RTRIGGER)
            for (i in axes.indices) p.axes[i] = event.getAxisValue(axes[i]).toDouble()
            val x = event.getAxisValue(MotionEvent.AXIS_HAT_X); val y = event.getAxisValue(MotionEvent.AXIS_HAT_Y)
            p.hat = (if (x < -.5) 1 shl 12 else if (x > .5) 1 shl 13 else 0) or
                (if (y < -.5) 1 shl 10 else if (y > .5) 1 shl 11 else 0)
            padSink?.success(p.map()); return true
        }
        return super.dispatchGenericMotionEvent(event)
    }
    override fun onInputDeviceRemoved(id: Int) {
        pads.remove(id)
        padSink?.success(Pad(id).map() + ("disconnected" to true))
    }
    override fun onInputDeviceAdded(id: Int) {}
    override fun onInputDeviceChanged(id: Int) {}
    override fun cleanUpFlutterEngine(engine: FlutterEngine) {
        stopShare()
        picker?.success(null); picker = null
        mic?.success(false); mic = null
        (getSystemService(Context.INPUT_SERVICE) as InputManager).unregisterInputDeviceListener(this)
        main.removeCallbacks(drain); video?.close(); video = null; audio.stop()
        channel?.setMethodCallHandler(null)
        padChannel.setStreamHandler(null); frameChannel.setStreamHandler(null)
        super.cleanUpFlutterEngine(engine)
    }
    override fun onDestroy() { super.onDestroy(); io.shutdown() }
}
