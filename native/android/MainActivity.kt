package com.tubitak.dpmuscle // tool/setup_android.dart rewrites this line to match your project

import android.Manifest
import android.annotation.SuppressLint
import android.app.Activity
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.Bitmap
import android.graphics.Matrix
import android.media.AudioDeviceInfo
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioRecord
import android.media.AudioTimestamp
import android.media.MediaRecorder
import android.media.midi.MidiDevice
import android.media.midi.MidiDeviceInfo
import android.media.midi.MidiManager
import android.media.midi.MidiOutputPort
import android.media.midi.MidiReceiver
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.util.Range
import android.util.Size
import android.view.View
import android.view.ViewGroup
import android.view.WindowManager
import androidx.camera.core.CameraSelector
import androidx.camera.core.ImageAnalysis
import androidx.camera.core.ImageProxy
import androidx.camera.core.Preview
import androidx.camera.core.resolutionselector.AspectRatioStrategy
import androidx.camera.core.resolutionselector.ResolutionSelector
import androidx.camera.core.resolutionselector.ResolutionStrategy
import androidx.camera.lifecycle.ProcessCameraProvider
import androidx.camera.view.PreviewView
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import com.google.mediapipe.framework.image.BitmapImageBuilder
import com.google.mediapipe.framework.image.MPImage
import com.google.mediapipe.tasks.core.BaseOptions
import com.google.mediapipe.tasks.core.Delegate
import com.google.mediapipe.tasks.vision.core.RunningMode
import com.google.mediapipe.tasks.vision.handlandmarker.HandLandmarker
import com.google.mediapipe.tasks.vision.handlandmarker.HandLandmarkerResult
import com.google.mediapipe.tasks.vision.poselandmarker.PoseLandmarker
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.StandardMessageCodec
import io.flutter.plugin.platform.PlatformView
import io.flutter.plugin.platform.PlatformViewFactory
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Native layer of DPmuscle (the same code as dptutor's): CameraX capture, MediaPipe hand (and
 * optional forearm) tracking, microphone capture, MIDI input from a digital
 * piano, and small services for Flutter: permissions, the preview view, and
 * "save as" for CSV export.
 *
 * Privacy: video frames and sound live only in RAM, nothing is written to
 * disk by this class, and the release manifest carries no INTERNET permission.
 *
 * Clocks: camera frames, audio chunks and MIDI notes are all stamped in the
 * elapsedRealtime (boot) clock, so Dart can line a note up with a movement.
 *
 * Threading: both models are created, used and closed on [cameraExecutor]
 * only. MediaPipe's GPU delegate is bound to the thread that created it.
 */
class MainActivity : FlutterActivity() {
    companion object {
        private const val CONTROL_CHANNEL = "dpmuscle/control"
        private const val FRAME_CHANNEL = "dpmuscle/frames"
        private const val AUDIO_CHANNEL = "dpmuscle/audio"
        private const val MIDI_CHANNEL = "dpmuscle/midi"
        private const val PREVIEW_VIEW = "dpmuscle/preview"
        private const val HAND_MODEL = "flutter_assets/assets/models/hand_landmarker.task"
        private const val POSE_MODEL = "flutter_assets/assets/models/pose_landmarker_lite.task"

        // Preview and analysis share one aspect ratio so both show the same field of view.
        // A larger analysis size sharpens small hands at some cost in speed; 640x360 is the fast option.
        private val PREVIEW_SIZE = Size(1280, 720)
        private val ANALYSIS_SIZE = Size(960, 540)

        // Above 30 frames a second a smaller image is analysed, so the tracker spends less time
        // per frame. What the tablet actually delivers is measured and shown.
        private val FAST_ANALYSIS_SIZE = Size(640, 360)

        // Sound is sent to Flutter in chunks of 1/50 s. If the requested sample rate is not
        // available on the chosen input, these are tried next.
        private val FALLBACK_SAMPLE_RATES = listOf(48000, 44100)
        private const val POSE_INTERVAL_MS = 120L // forearm tracking runs at about 8 Hz
        private const val STALL_MS = 500L // give up waiting for a result after this long

        private const val REQ_ACCESS = 4101
        private const val REQ_SAVE = 4102
    }

    private val cameraExecutor: ExecutorService = Executors.newSingleThreadExecutor()
    private lateinit var previewView: PreviewView
    private var events: EventChannel.EventSink? = null
    private var audioEvents: EventChannel.EventSink? = null
    private var midiEvents: EventChannel.EventSink? = null
    private var midiDevice: MidiDevice? = null
    private var midiPort: MidiOutputPort? = null
    private val mainHandler = Handler(Looper.getMainLooper())
    private var audioThread: Thread? = null
    @Volatile private var audioRunning = false
    private var cameraProvider: ProcessCameraProvider? = null
    private var analysisUseCase: ImageAnalysis? = null

    // Touched on cameraExecutor only.
    private var handLandmarker: HandLandmarker? = null
    private var poseLandmarker: PoseLandmarker? = null
    private var reusableBitmap: Bitmap? = null
    private val rotation = Matrix()
    private var lastPoseMs = 0L
    private var lastDisplayRotation = -1

    private val inFlight = AtomicBoolean(false)
    @Volatile private var inFlightSinceMs = 0L
    @Volatile private var frameStartNs = 0L
    @Volatile private var frameTimeNs = 0L // capture time of the frame in flight, boot clock
    @Volatile private var cameraFps = 0.0
    private var cameraClockOffsetNs: Long? = null // sensor clock -> boot clock
    private var fpsWindowStartNs = 0L
    private var fpsWindowFrames = 0
    @Volatile private var frameWidth = 0
    @Volatile private var frameHeight = 0
    @Volatile private var pendingArms: DoubleArray? = null

    private var pendingPermission: MethodChannel.Result? = null
    private var pendingSave: MethodChannel.Result? = null
    private var pendingText = ""

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        // PreviewView takes care of rotation, cropping and front-camera mirroring.
        // COMPATIBLE (TextureView) is the mode that composes correctly inside Flutter.
        previewView = PreviewView(this).apply {
            implementationMode = PreviewView.ImplementationMode.COMPATIBLE
            scaleType = PreviewView.ScaleType.FIT_CENTER
        }
        flutterEngine.platformViewsController.registry
            .registerViewFactory(PREVIEW_VIEW, PreviewFactory(previewView))

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CONTROL_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "requestAccess" -> requestAccess(result)
                    "start" -> start(
                        call.argument<Boolean>("front") ?: false,
                        call.argument<Boolean>("gpu") ?: true,
                        call.argument<Boolean>("forearm") ?: false,
                        call.argument<Int>("cameraFps") ?: 30,
                        call.argument<Boolean>("audio") ?: true,
                        call.argument<Int>("sampleRate") ?: 48000,
                        call.argument<Int>("inputId") ?: -1,
                        result
                    )
                    "audioInputs" -> result.success(audioInputs())
                    "midiInputs" -> result.success(midiInputs())
                    "openMidi" -> openMidi(call.argument<Int>("id") ?: -1, result)
                    "closeMidi" -> {
                        closeMidi()
                        result.success(null)
                    }
                    "stop" -> {
                        stop()
                        result.success(null)
                    }
                    "saveText" -> saveText(
                        call.argument<String>("name") ?: "dpmuscle.csv",
                        call.argument<String>("text") ?: "",
                        result
                    )
                    else -> result.notImplemented()
                }
            }

        EventChannel(flutterEngine.dartExecutor.binaryMessenger, FRAME_CHANNEL)
            .setStreamHandler(object : EventChannel.StreamHandler {
                override fun onListen(arguments: Any?, sink: EventChannel.EventSink?) {
                    events = sink
                }

                override fun onCancel(arguments: Any?) {
                    events = null
                }
            })

        EventChannel(flutterEngine.dartExecutor.binaryMessenger, AUDIO_CHANNEL)
            .setStreamHandler(object : EventChannel.StreamHandler {
                override fun onListen(arguments: Any?, sink: EventChannel.EventSink?) {
                    audioEvents = sink
                }

                override fun onCancel(arguments: Any?) {
                    audioEvents = null
                }
            })

        EventChannel(flutterEngine.dartExecutor.binaryMessenger, MIDI_CHANNEL)
            .setStreamHandler(object : EventChannel.StreamHandler {
                override fun onListen(arguments: Any?, sink: EventChannel.EventSink?) {
                    midiEvents = sink
                }

                override fun onCancel(arguments: Any?) {
                    midiEvents = null
                }
            })
        watchMidiDevices()
    }

    // ---------------------------------------------------------------- permission

    private fun granted(permission: String) =
        ContextCompat.checkSelfPermission(this, permission) == PackageManager.PERMISSION_GRANTED

    private fun accessNow() = mapOf(
        "camera" to granted(Manifest.permission.CAMERA),
        "microphone" to granted(Manifest.permission.RECORD_AUDIO)
    )

    /** Asks for the camera and the microphone together. The app still works without the microphone. */
    private fun requestAccess(result: MethodChannel.Result) {
        val missing = listOf(Manifest.permission.CAMERA, Manifest.permission.RECORD_AUDIO).filter { !granted(it) }
        if (missing.isEmpty()) {
            result.success(accessNow())
            return
        }
        pendingPermission?.success(accessNow())
        pendingPermission = result
        ActivityCompat.requestPermissions(this, missing.toTypedArray(), REQ_ACCESS)
    }

    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>, grantResults: IntArray) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode != REQ_ACCESS) return
        pendingPermission?.success(accessNow())
        pendingPermission = null
    }

    // ---------------------------------------------------------------- start / stop

    private fun start(
        front: Boolean,
        gpu: Boolean,
        forearm: Boolean,
        cameraFps: Int,
        audio: Boolean,
        sampleRate: Int,
        inputId: Int,
        result: MethodChannel.Result
    ) {
        cameraProvider?.unbindAll()
        stopAudio()
        cameraExecutor.execute {
            closeModels()
            var delegate = if (gpu) "GPU" else "CPU"
            val hands: HandLandmarker = try {
                try {
                    createHandLandmarker(if (gpu) Delegate.GPU else Delegate.CPU)
                } catch (e: Exception) {
                    if (!gpu) throw e
                    delegate = "CPU" // the GPU delegate is not available on every device
                    createHandLandmarker(Delegate.CPU)
                }
            } catch (e: Exception) {
                runOnUiThread { result.error("MODEL", e.message ?: e.toString(), null) }
                return@execute
            }
            handLandmarker = hands

            var forearmReady = false
            if (forearm) {
                try {
                    poseLandmarker = createPoseLandmarker()
                    forearmReady = true
                } catch (e: Exception) {
                    // Model file missing: carry on without wrist angles; Flutter tells the user.
                }
            }
            inFlight.set(false)
            pendingArms = null
            runOnUiThread {
                window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                val sound = if (audio) startAudio(sampleRate, inputId) else null
                bindCamera(front, cameraFps) { requestedFps ->
                    result.success(
                        mapOf(
                            "delegate" to delegate,
                            "forearm" to forearmReady,
                            "microphone" to (sound?.get("source") ?: ""),
                            "input" to (sound?.get("input") ?: ""),
                            "sampleRate" to (sound?.get("rate") ?: 0),
                            "requestedFps" to requestedFps
                        )
                    )
                }
            }
        }
    }

    private fun stop() {
        stopAudio()
        cameraProvider?.unbindAll()
        analysisUseCase = null
        window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        cameraExecutor.execute { closeModels() }
    }

    private fun closeModels() {
        handLandmarker?.close()
        handLandmarker = null
        poseLandmarker?.close()
        poseLandmarker = null
        reusableBitmap = null
    }

    private fun createHandLandmarker(delegate: Delegate): HandLandmarker {
        val base = BaseOptions.builder().setModelAssetPath(HAND_MODEL).setDelegate(delegate).build()
        val options = HandLandmarker.HandLandmarkerOptions.builder()
            .setBaseOptions(base)
            .setNumHands(2)
            .setMinHandDetectionConfidence(0.5f)
            .setMinHandPresenceConfidence(0.5f)
            .setMinTrackingConfidence(0.5f)
            .setRunningMode(RunningMode.LIVE_STREAM)
            .setResultListener { result, _ -> onHands(result) }
            .setErrorListener { error ->
                inFlight.set(false) // never let one failed frame stall the pipeline
                runOnUiThread { events?.error("TRACKER", error.message ?: error.toString(), null) }
            }
            .build()
        return HandLandmarker.createFromOptions(this, options)
    }

    // The forearm model runs on the CPU so it does not compete with the hand model for the GPU.
    private fun createPoseLandmarker(): PoseLandmarker {
        val base = BaseOptions.builder().setModelAssetPath(POSE_MODEL).setDelegate(Delegate.CPU).build()
        val options = PoseLandmarker.PoseLandmarkerOptions.builder()
            .setBaseOptions(base)
            .setNumPoses(1)
            .setRunningMode(RunningMode.VIDEO)
            .build()
        return PoseLandmarker.createFromOptions(this, options)
    }

    // ---------------------------------------------------------------- camera

    /** [onBound] receives the frame rate asked of the camera (0 if the camera offered no choice). */
    private fun bindCamera(front: Boolean, targetFps: Int, onBound: (Int) -> Unit) {
        val future = ProcessCameraProvider.getInstance(this)
        future.addListener({
            val provider = future.get()
            cameraProvider = provider
            val camera = if (front) CameraSelector.DEFAULT_FRONT_CAMERA else CameraSelector.DEFAULT_BACK_CAMERA

            // The highest frame rate the camera supports, up to the target. The rate is a property of
            // the whole camera session, so setting it on the preview also speeds up the analysis stream.
            // A target of 0 means "as fast as this camera goes". Among ranges with the same top
            // rate the one with the highest floor wins, e.g. [60, 60] over [30, 60], so that the
            // camera cannot slow down in dim light.
            val target = if (targetFps <= 0) Int.MAX_VALUE else targetFps
            val fast = targetFps != 30
            val ranges: Set<Range<Int>> = try {
                camera.filter(provider.availableCameraInfos).firstOrNull()?.supportedFrameRateRanges ?: emptySet()
            } catch (e: Exception) {
                emptySet()
            }
            val rate = ranges.filter { it.upper <= target }
                .maxWithOrNull(compareBy<Range<Int>>({ it.upper }, { it.lower }))

            fun selector(size: Size) = ResolutionSelector.Builder()
                .setAspectRatioStrategy(AspectRatioStrategy.RATIO_16_9_FALLBACK_AUTO_STRATEGY)
                .setResolutionStrategy(
                    ResolutionStrategy(size, ResolutionStrategy.FALLBACK_RULE_CLOSEST_HIGHER_THEN_LOWER)
                )
                .build()

            val previewBuilder = Preview.Builder().setResolutionSelector(selector(PREVIEW_SIZE))
            if (rate != null) previewBuilder.setTargetFrameRate(rate)
            val preview = previewBuilder.build()
            preview.setSurfaceProvider(previewView.surfaceProvider)

            val analysis = ImageAnalysis.Builder()
                .setResolutionSelector(selector(if (fast) FAST_ANALYSIS_SIZE else ANALYSIS_SIZE))
                .setBackpressureStrategy(ImageAnalysis.STRATEGY_KEEP_ONLY_LATEST)
                .setOutputImageFormat(ImageAnalysis.OUTPUT_IMAGE_FORMAT_RGBA_8888)
                .build()
            analysis.setAnalyzer(cameraExecutor) { image -> analyze(image) }
            analysisUseCase = analysis
            lastDisplayRotation = -1
            cameraClockOffsetNs = null
            fpsWindowStartNs = 0L

            try {
                provider.unbindAll()
                provider.bindToLifecycle(this, camera, preview, analysis)
            } catch (e: Exception) {
                events?.error("CAMERA", e.message ?: e.toString(), null)
            }
            onBound(rate?.upper ?: 0)
        }, ContextCompat.getMainExecutor(this))
    }

    /** Runs on [cameraExecutor] for every camera frame. */
    private fun analyze(image: ImageProxy) {
        val now = SystemClock.uptimeMillis()
        val bootNs = SystemClock.elapsedRealtimeNanos()

        // Camera rate actually delivered, counted before any frame is skipped.
        if (fpsWindowStartNs == 0L) fpsWindowStartNs = bootNs
        fpsWindowFrames++
        if (bootNs - fpsWindowStartNs >= 1_000_000_000L) {
            cameraFps = fpsWindowFrames * 1e9 / (bootNs - fpsWindowStartNs)
            fpsWindowStartNs = bootNs
            fpsWindowFrames = 0
        }

        // Put the sensor timestamp on the boot clock, the clock the microphone uses. Most cameras
        // already stamp frames with it; otherwise assume the frame is 50 ms old on arrival and keep
        // that offset, since both clocks tick at the same rate while the tablet is awake.
        val sensorNs = image.imageInfo.timestamp
        val offset = cameraClockOffsetNs ?: run {
            val age = bootNs - sensorNs
            val o = if (age in 0L..1_500_000_000L) 0L else age - 50_000_000L
            cameraClockOffsetNs = o
            o
        }
        val captureNs = sensorNs + offset

        val hands = handLandmarker
        val stalled = now - inFlightSinceMs > STALL_MS
        if (hands == null || (inFlight.get() && !stalled)) {
            image.close() // still busy with the previous frame: skip this one
            return
        }
        if (inFlight.get()) reusableBitmap = null // previous frame may still be in use; do not overwrite it
        inFlight.set(true)
        inFlightSinceMs = now
        try {
            // If the tablet is turned upside down, keep the analysis image upright.
            val displayRotation = previewView.display?.rotation ?: -1
            if (displayRotation >= 0 && displayRotation != lastDisplayRotation) {
                lastDisplayRotation = displayRotation
                runOnUiThread { analysisUseCase?.targetRotation = displayRotation }
            }

            val bitmap = uprightBitmap(image)
            frameWidth = bitmap.width
            frameHeight = bitmap.height
            val mpImage = BitmapImageBuilder(bitmap).build()
            // Capture time of this frame: the Dart engine computes speeds from real capture times.
            val timestampMs = captureNs / 1_000_000L
            frameTimeNs = captureNs

            val pose = poseLandmarker
            if (pose != null && now - lastPoseMs >= POSE_INTERVAL_MS) {
                lastPoseMs = now
                pendingArms = detectArms(pose, mpImage, timestampMs)
            }

            frameStartNs = SystemClock.elapsedRealtimeNanos()
            hands.detectAsync(mpImage, timestampMs)
        } catch (e: Exception) {
            inFlight.set(false)
        } finally {
            image.close()
        }
    }

    /**
     * RGBA frame as an upright bitmap. The pixel buffer is copied into one
     * reused bitmap (no allocation per frame) when the row layout allows it,
     * and a rotated copy is made only when the sensor is not already upright.
     * The image is never mirrored: world coordinates must keep their true
     * left/right sense, and Flutter mirrors the drawing for the front camera.
     */
    private fun uprightBitmap(image: ImageProxy): Bitmap {
        val plane = image.planes[0]
        val w = image.width
        val h = image.height
        val source: Bitmap = if (plane.pixelStride == 4 && plane.rowStride == w * 4) {
            val bitmap = reusableBitmap?.takeIf { it.width == w && it.height == h }
                ?: Bitmap.createBitmap(w, h, Bitmap.Config.ARGB_8888).also { reusableBitmap = it }
            plane.buffer.rewind()
            bitmap.copyPixelsFromBuffer(plane.buffer)
            bitmap
        } else {
            image.toBitmap()
        }
        val degrees = image.imageInfo.rotationDegrees
        if (degrees == 0) return source
        rotation.reset()
        rotation.postRotate(degrees.toFloat())
        return Bitmap.createBitmap(source, 0, 0, w, h, rotation, false)
    }

    /** Elbow and wrist of each visible arm as [elbowX, elbowY, wristX, wristY, ...], normalised. */
    private fun detectArms(pose: PoseLandmarker, image: MPImage, timestampMs: Long): DoubleArray {
        val landmarks = pose.detectForVideo(image, timestampMs).landmarks().firstOrNull()
            ?: return DoubleArray(0)
        val out = ArrayList<Double>(8)
        for ((elbowIndex, wristIndex) in listOf(13 to 15, 14 to 16)) {
            if (landmarks.size <= wristIndex) continue
            val elbow = landmarks[elbowIndex]
            val wrist = landmarks[wristIndex]
            if (elbow.visibility().orElse(1f) > 0.5f && wrist.visibility().orElse(1f) > 0.5f) {
                out.add(elbow.x().toDouble())
                out.add(elbow.y().toDouble())
                out.add(wrist.x().toDouble())
                out.add(wrist.y().toDouble())
            }
        }
        return out.toDoubleArray()
    }

    /** MediaPipe result callback. Packs each hand as 63 image + 63 world numbers. */
    private fun onHands(result: HandLandmarkerResult) {
        val latencyMs = (SystemClock.elapsedRealtimeNanos() - frameStartNs) / 1_000_000.0
        inFlight.set(false)

        val image = result.landmarks()
        val world = result.worldLandmarks()
        val valid = (0 until minOf(image.size, world.size)).filter { image[it].size == 21 && world[it].size == 21 }
        val data = DoubleArray(valid.size * 126)
        var k = 0
        for (i in valid) {
            for (lm in image[i]) {
                data[k++] = lm.x().toDouble()
                data[k++] = lm.y().toDouble()
                data[k++] = lm.z().toDouble()
            }
            for (lm in world[i]) {
                data[k++] = lm.x().toDouble()
                data[k++] = lm.y().toDouble()
                data[k++] = lm.z().toDouble()
            }
        }

        val packet = HashMap<String, Any?>()
        packet["t"] = frameTimeNs / 1e9
        packet["ms"] = latencyMs
        packet["cameraFps"] = cameraFps
        packet["w"] = frameWidth
        packet["h"] = frameHeight
        packet["n"] = valid.size
        packet["data"] = data
        val arms = pendingArms
        if (arms != null) {
            pendingArms = null
            packet["arms"] = arms
        }
        runOnUiThread { events?.success(packet) }
    }

    // ---------------------------------------------------------------- microphone

    /** Inputs worth offering: the built-in microphone and anything plugged in by USB or cable. */
    private fun inputKind(type: Int): String? = when (type) {
        AudioDeviceInfo.TYPE_BUILTIN_MIC -> "Built-in microphone"
        AudioDeviceInfo.TYPE_USB_DEVICE, AudioDeviceInfo.TYPE_USB_HEADSET -> "USB microphone"
        AudioDeviceInfo.TYPE_WIRED_HEADSET -> "Wired headset microphone"
        AudioDeviceInfo.TYPE_LINE_ANALOG -> "Line input"
        else -> null // Bluetooth is left out: its telephone-quality link is no use for measuring loudness
    }

    private fun inputLabel(device: AudioDeviceInfo): String {
        val kind = inputKind(device.type) ?: "Input"
        if (device.type == AudioDeviceInfo.TYPE_BUILTIN_MIC) {
            val where = if (Build.VERSION.SDK_INT >= 28) device.address else ""
            return if (where.isNullOrEmpty()) kind else "$kind ($where)"
        }
        val product = device.productName?.toString().orEmpty()
        return if (product.isEmpty() || product == Build.MODEL) kind else "$kind: $product"
    }

    private fun inputDevices(): List<AudioDeviceInfo> {
        val manager = getSystemService(Context.AUDIO_SERVICE) as AudioManager
        return manager.getDevices(AudioManager.GET_DEVICES_INPUTS).filter { inputKind(it.type) != null }
    }

    /** What Flutter shows in its list of microphones. Call again after plugging one in. */
    private fun audioInputs(): List<Map<String, Any>> = inputDevices().map { device ->
        mapOf(
            "id" to device.id,
            "name" to inputLabel(device),
            "external" to (device.type != AudioDeviceInfo.TYPE_BUILTIN_MIC),
            "rates" to device.sampleRates // empty means "any rate"
        )
    }

    /**
     * Starts streaming an input to Flutter as 16-bit mono PCM in chunks of 1/50 s, each stamped
     * with the capture time of its first sample. [inputId] picks a device from [audioInputs]; a
     * negative value leaves the choice to Android. Returns the source, input and sample rate
     * actually in use, or null if recording is not possible.
     *
     * The UNPROCESSED source is used where the tablet supports it, otherwise VOICE_RECOGNITION:
     * both leave out automatic gain control, which would otherwise level out exactly the
     * differences in loudness that the force estimate is built on.
     */
    @SuppressLint("MissingPermission") // checked just below
    private fun startAudio(sampleRate: Int, inputId: Int): Map<String, Any>? {
        if (!granted(Manifest.permission.RECORD_AUDIO)) return null
        val manager = getSystemService(Context.AUDIO_SERVICE) as AudioManager
        val unprocessed = manager.getProperty(AudioManager.PROPERTY_SUPPORT_AUDIO_SOURCE_UNPROCESSED) == "true"
        val source =
            if (unprocessed) MediaRecorder.AudioSource.UNPROCESSED else MediaRecorder.AudioSource.VOICE_RECOGNITION

        var opened: AudioRecord? = null
        var rate = 0
        for (candidateRate in (listOf(sampleRate) + FALLBACK_SAMPLE_RATES).distinct()) {
            val minBuffer = AudioRecord.getMinBufferSize(
                candidateRate, AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT
            )
            if (minBuffer <= 0) continue
            val candidate = try {
                AudioRecord(
                    source, candidateRate, AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT,
                    maxOf(minBuffer, candidateRate / 50 * 2 * 8)
                )
            } catch (e: Exception) {
                null
            } ?: continue
            if (candidate.state == AudioRecord.STATE_INITIALIZED) {
                opened = candidate
                rate = candidateRate
                break
            }
            candidate.release()
        }
        val record = opened ?: return null
        val device = if (inputId >= 0) inputDevices().firstOrNull { it.id == inputId } else null
        val routed = device != null && record.setPreferredDevice(device)
        val chunk = rate / 50

        audioRunning = true
        val worker = Thread({
            val samples = ShortArray(chunk)
            val stamp = AudioTimestamp()
            var framesRead = 0L
            try {
                record.startRecording()
                while (audioRunning) {
                    val n = record.read(samples, 0, chunk)
                    if (n < 0) break
                    if (n == 0) continue
                    // Capture time of the first sample of this chunk. The recorder's own timestamp
                    // accounts for input latency; the fallback assumes the chunk has just ended.
                    var firstNs = SystemClock.elapsedRealtimeNanos() - n * 1_000_000_000L / rate
                    if (record.getTimestamp(stamp, AudioTimestamp.TIMEBASE_BOOTTIME) == AudioRecord.SUCCESS) {
                        firstNs = stamp.nanoTime + (framesRead - stamp.framePosition) * 1_000_000_000L / rate
                    }
                    framesRead += n
                    val bytes = ByteArray(n * 2)
                    ByteBuffer.wrap(bytes).order(ByteOrder.LITTLE_ENDIAN).asShortBuffer().put(samples, 0, n)
                    val packet = HashMap<String, Any>()
                    packet["t"] = firstNs / 1e9
                    packet["rate"] = rate
                    packet["pcm"] = bytes
                    runOnUiThread { audioEvents?.success(packet) }
                }
            } catch (e: Exception) {
                // The microphone was taken away: sound analysis simply stops.
            } finally {
                try {
                    record.stop()
                } catch (e: Exception) {
                    // already stopped
                }
                record.release()
            }
        }, "piano-audio")
        audioThread = worker
        worker.start()
        return mapOf(
            "source" to (if (unprocessed) "unprocessed" else "voice recognition"),
            "input" to (if (routed) inputLabel(device!!) else "Default input"),
            "rate" to rate
        )
    }

    private fun stopAudio() {
        audioRunning = false
        val worker = audioThread ?: return
        audioThread = null
        try {
            worker.join(300)
        } catch (e: InterruptedException) {
            // carry on
        }
    }

    // ---------------------------------------------------------------- MIDI piano

    private fun midiManager(): MidiManager? =
        if (packageManager.hasSystemFeature(PackageManager.FEATURE_MIDI)) {
            getSystemService(Context.MIDI_SERVICE) as? MidiManager
        } else {
            null
        }

    /** MIDI devices that send notes to the tablet, e.g. a digital piano on its USB TO HOST socket. */
    @Suppress("DEPRECATION") // getDevices() still works everywhere and needs no API-level branch
    private fun midiSources(): List<MidiDeviceInfo> =
        midiManager()?.devices?.filter { it.outputPortCount > 0 } ?: emptyList()

    private fun midiLabel(info: MidiDeviceInfo): String {
        val p = info.properties
        return p.getString(MidiDeviceInfo.PROPERTY_NAME)
            ?: p.getString(MidiDeviceInfo.PROPERTY_PRODUCT)
            ?: p.getString(MidiDeviceInfo.PROPERTY_MANUFACTURER)
            ?: "MIDI device"
    }

    private fun midiInputs(): List<Map<String, Any>> =
        midiSources().map { mapOf("id" to it.id, "name" to midiLabel(it)) }

    @Suppress("DEPRECATION") // the newer overload needs API 33
    private fun watchMidiDevices() {
        midiManager()?.registerDeviceCallback(midiPlugged, mainHandler)
    }

    /** Tells Flutter when a piano is plugged in or pulled out, so it can refresh its list. */
    private val midiPlugged = object : MidiManager.DeviceCallback() {
        override fun onDeviceAdded(device: MidiDeviceInfo) {
            midiEvents?.success(mapOf("type" to "devices"))
        }

        override fun onDeviceRemoved(device: MidiDeviceInfo) {
            if (device.id == midiDevice?.info?.id) closeMidi()
            midiEvents?.success(mapOf("type" to "devices"))
        }
    }

    private fun openMidi(id: Int, result: MethodChannel.Result) {
        val manager = midiManager()
        val info = midiSources().firstOrNull { it.id == id }
        if (manager == null || info == null) {
            result.success(false)
            return
        }
        closeMidi()
        manager.openDevice(info, { device ->
            val port = device?.openOutputPort(0)
            if (device == null || port == null) {
                device?.close()
                result.success(false)
            } else {
                port.connect(midiReceiver)
                midiDevice = device
                midiPort = port
                result.success(true)
            }
        }, mainHandler)
    }

    private fun closeMidi() {
        try {
            midiPort?.close()
            midiDevice?.close()
        } catch (e: Exception) {
            // already gone
        }
        midiPort = null
        midiDevice = null
    }

    /**
     * Reads the piano's MIDI stream and forwards key presses, releases and the sustain pedal.
     * One call may carry several messages, a message may be split across calls, and a piano may
     * leave out a repeated status byte ("running status"), so the bytes are parsed one at a time.
     */
    private val midiReceiver = object : MidiReceiver() {
        private var status = 0
        private val data = IntArray(2)
        private var have = 0

        override fun onSend(msg: ByteArray, offset: Int, count: Int, timestamp: Long) {
            // MIDI timestamps are on the System.nanoTime() clock; camera and sound use the boot clock.
            val nano = if (timestamp != 0L) timestamp else System.nanoTime()
            val t = (nano + (SystemClock.elapsedRealtimeNanos() - System.nanoTime())) / 1e9
            for (i in offset until offset + count) {
                val b = msg[i].toInt() and 0xFF
                if (b >= 0xF8) continue // timing bytes may appear anywhere
                if (b >= 0x80) {
                    status = if (b < 0xF0) b else 0 // system messages end running status
                    have = 0
                    continue
                }
                if (status == 0) continue
                data[have++] = b
                val kind = status and 0xF0
                if (have < (if (kind == 0xC0 || kind == 0xD0) 1 else 2)) continue
                have = 0
                val event: Map<String, Any>? = when (kind) {
                    // A note-on with velocity 0 is a release.
                    0x90 -> mapOf("type" to "note", "t" to t, "key" to data[0], "velocity" to data[1], "on" to (data[1] > 0))
                    0x80 -> mapOf("type" to "note", "t" to t, "key" to data[0], "velocity" to 0, "on" to false)
                    0xB0 -> if (data[0] == 64) mapOf("type" to "pedal", "t" to t, "value" to data[1]) else null
                    else -> null
                }
                if (event != null) mainHandler.post { midiEvents?.success(event) }
            }
        }
    }

    // ---------------------------------------------------------------- CSV export

    /** Lets the user pick where to save; needs no storage permission. */
    private fun saveText(name: String, text: String, result: MethodChannel.Result) {
        pendingSave?.success(false)
        pendingSave = result
        pendingText = text
        val intent = Intent(Intent.ACTION_CREATE_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = "text/csv"
            putExtra(Intent.EXTRA_TITLE, name)
        }
        try {
            startActivityForResult(intent, REQ_SAVE)
        } catch (e: Exception) {
            pendingSave = null
            pendingText = ""
            result.error("SAVE", e.message ?: e.toString(), null)
        }
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode != REQ_SAVE) return
        val reply = pendingSave ?: return
        val text = pendingText
        pendingSave = null
        pendingText = ""
        val uri = data?.data
        if (resultCode != Activity.RESULT_OK || uri == null) {
            reply.success(false)
            return
        }
        try {
            contentResolver.openOutputStream(uri)?.use { it.write(text.toByteArray(Charsets.UTF_8)) }
            reply.success(true)
        } catch (e: Exception) {
            reply.error("SAVE", e.message ?: e.toString(), null)
        }
    }

    override fun onDestroy() {
        midiManager()?.unregisterDeviceCallback(midiPlugged)
        closeMidi()
        stopAudio()
        cameraProvider?.unbindAll()
        cameraExecutor.execute { closeModels() }
        cameraExecutor.shutdown()
        super.onDestroy()
    }
}

/** Hands the single camera preview view to Flutter's AndroidView. */
private class PreviewFactory(private val preview: PreviewView) : PlatformViewFactory(StandardMessageCodec.INSTANCE) {
    override fun create(context: Context, viewId: Int, args: Any?): PlatformView {
        (preview.parent as? ViewGroup)?.removeView(preview)
        return object : PlatformView {
            override fun getView(): View = preview

            override fun dispose() {}
        }
    }
}
