import AVFoundation
import Flutter
import MediaPipeTasksVision
import UIKit

#if canImport(MediaPipeTasksCommon)
  import MediaPipeTasksCommon
#endif

/// Camera capture and MediaPipe hand tracking: the iPad counterpart of the camera half of
/// native/android/MainActivity.kt.
///
/// Privacy: frames live only in memory and nothing is written to disk by this class.
///
/// Threads: camera frames arrive on `frameQueue`, and the hand tracker is created, called and
/// released on it only. Results come back on a queue of MediaPipe's own. The few numbers that
/// both sides touch are guarded by `lock`.
final class CameraTracker: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
  /// Posted on the main thread when the camera or the screen's orientation has changed, so the
  /// preview can turn its picture.
  static let changed = Notification.Name("dpmuscle.camera.changed")

  /// One session for the whole life of the app. The preview view shows it.
  let session = AVCaptureSession()

  private static let stallSeconds = 0.5  // give up waiting for a result after this long
  private static let fastestRate = 120.0  // "Fastest" stops here: more costs light and gains nothing

  private struct Pending {
    let time: Double  // capture time, host clock
    let start: Double  // when the frame was handed to the tracker
    let width: Int
    let height: Int
  }

  private let events: EventStream
  private let frameQueue = DispatchQueue(label: "dpmuscle.frames")
  private let output = AVCaptureVideoDataOutput()

  // frameQueue only
  private var landmarker: HandLandmarker?
  private var lastTimestampMs = 0
  private var fpsWindowStart = 0.0
  private var fpsWindowFrames = 0
  private var clockOffset: Double?  // camera clock -> host clock
  private var framesSinceOrientationCheck = 0
  private var refusedInARow = 0  // frames the tracker would not take

  // guarded by lock
  private let lock = NSLock()
  private var pending: [Int: Pending] = [:]
  private var inFlight = false
  private var inFlightSince = 0.0
  private var cameraFps = 0.0

  // main thread only
  private var orientation: AVCaptureVideoOrientation = .landscapeRight

  init(events: EventStream) {
    self.events = events
    super.init()
  }

  // ---------------------------------------------------------------- the hand tracker

  /// Loads the hand-tracking model on the graphics chip or the processor. Returns "GPU" or "CPU":
  /// what is actually running, since the graphics chip cannot run it on every device.
  func loadModel(path: String, gpu: Bool) throws -> String {
    try frameQueue.sync {
      self.landmarker = nil
      var running = gpu ? "GPU" : "CPU"
      do {
        self.landmarker = try self.makeLandmarker(path: path, gpu: gpu)
      } catch {
        if !gpu { throw error }
        running = "CPU"
        self.landmarker = try self.makeLandmarker(path: path, gpu: false)
      }
      self.fpsWindowStart = 0
      self.fpsWindowFrames = 0
      self.clockOffset = nil
      self.refusedInARow = 0
      self.lock.lock()
      self.pending.removeAll()
      self.inFlight = false
      self.cameraFps = 0
      self.lock.unlock()
      return running
    }
  }

  func unloadModel() {
    frameQueue.sync { self.landmarker = nil }
  }

  private func makeLandmarker(path: String, gpu: Bool) throws -> HandLandmarker {
    let options = HandLandmarkerOptions(
      baseOptions: BaseOptions(modelAssetPath: path, delegate: gpu ? .gpu : .cpu),
      runningMode: .liveStream,
      numHands: 2,
      minHandDetectionConfidence: 0.5,
      minHandPresenceConfidence: 0.5,
      minTrackingConfidence: 0.5,
      liveStreamResultHandler: { [weak self] outcome, timestamp in
        self?.onHands(outcome, timestampMs: timestamp)
      })
    return try HandLandmarker(options: options)
  }

  // ---------------------------------------------------------------- camera

  /// Starts the camera. Returns the frame rate asked of it, or 0 if it could not be set.
  /// Blocks until the camera runs, so it must not be called on the main thread.
  func start(front: Bool, targetFps: Int) -> Int {
    // The front camera of an iPad follows the player about ("Center Stage") unless told not
    // to. The keys must stay where they are in the picture, so it is switched off.
    AVCaptureDevice.centerStageControlMode = .app
    AVCaptureDevice.isCenterStageEnabled = false

    let position: AVCaptureDevice.Position = front ? .front : .back
    let found = AVCaptureDevice.DiscoverySession(
      deviceTypes: [.builtInWideAngleCamera, .builtInUltraWideCamera],
      mediaType: .video, position: position
    ).devices.first ?? AVCaptureDevice.default(for: .video)

    session.beginConfiguration()
    for input in session.inputs { session.removeInput(input) }
    guard let device = found, let input = try? AVCaptureDeviceInput(device: device), session.canAddInput(input)
    else {
      session.commitConfiguration()
      events.fail("CAMERA", "The camera could not be opened.")
      return 0
    }
    session.addInput(input)
    if !session.outputs.contains(output) {
      // MediaPipe reads BGRA pictures. Frames that arrive while the tracker is busy are dropped.
      output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
      output.alwaysDiscardsLateVideoFrames = true
      output.setSampleBufferDelegate(self, queue: frameQueue)
      if session.canAddOutput(output) { session.addOutput(output) }
    }
    let requested = Self.chooseMode(of: device, targetFps: targetFps)
    let upright = DispatchQueue.main.sync { () -> AVCaptureVideoOrientation in
      self.orientation = Self.interfaceOrientation()
      return self.orientation
    }
    turnPicture(to: upright)
    session.commitConfiguration()
    session.startRunning()
    DispatchQueue.main.async { NotificationCenter.default.post(name: Self.changed, object: nil) }
    return requested
  }

  func stop() {
    if session.isRunning { session.stopRunning() }
  }

  /// Picks the camera mode: a 16:9 picture as close to 1280x720 as the camera offers, at the
  /// highest frame rate up to the target (0 = as fast as this camera goes, up to 120). Among modes
  /// that reach the same rate the one made for the lowest top speed wins: high-speed modes
  /// give a coarser picture. The rate is fixed, so the camera cannot slow down in dim light.
  private static func chooseMode(of device: AVCaptureDevice, targetFps: Int) -> Int {
    let wanted = targetFps <= 0 ? fastestRate : Double(targetFps)
    var best: (format: AVCaptureDevice.Format, range: AVFrameRateRange, rate: Double, off: Double)?
    for format in device.formats {
      let size = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
      guard size.height >= 540, abs(Double(size.width) / Double(size.height) - 16.0 / 9.0) < 0.02 else { continue }
      let off = abs(Double(size.height) - 720)
      for range in format.videoSupportedFrameRateRanges {
        let rate = min(range.maxFrameRate, wanted)
        guard rate >= range.minFrameRate else { continue }
        if let b = best {
          let faster = rate > b.rate + 0.5
          let same = abs(rate - b.rate) <= 0.5
          let closer = off < b.off || (off == b.off && range.maxFrameRate < b.range.maxFrameRate)
          if !(faster || (same && closer)) { continue }
        }
        best = (format, range, rate, off)
      }
    }
    guard let choice = best else { return 0 }
    do {
      try device.lockForConfiguration()
      defer { device.unlockForConfiguration() }
      device.activeFormat = choice.format
      let atTop = choice.rate >= choice.range.maxFrameRate - 0.01
      let duration =
        atTop ? choice.range.minFrameDuration : CMTime(value: 1, timescale: CMTimeScale(choice.rate.rounded()))
      device.activeVideoMinFrameDuration = duration
      device.activeVideoMaxFrameDuration = duration
      return Int(choice.rate.rounded())
    } catch {
      return 0
    }
  }

  /// The way up of the screen right now, as a camera orientation. Main thread only.
  static func interfaceOrientation() -> AVCaptureVideoOrientation {
    let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
    let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
    switch scene?.interfaceOrientation ?? .landscapeRight {
    case .portrait: return .portrait
    case .portraitUpsideDown: return .portraitUpsideDown
    case .landscapeLeft: return .landscapeLeft
    case .landscapeRight: return .landscapeRight
    case .unknown: return .landscapeRight
    @unknown default: return .landscapeRight
    }
  }

  /// Makes the camera deliver upright pictures for the way the iPad is held. The analysis picture
  /// is never mirrored: world coordinates must keep their true left/right sense, and Flutter
  /// mirrors its drawing for the front camera.
  private func turnPicture(to upright: AVCaptureVideoOrientation) {
    guard let connection = output.connection(with: .video) else { return }
    if connection.isVideoOrientationSupported { connection.videoOrientation = upright }
    if connection.isVideoMirroringSupported {
      connection.automaticallyAdjustsVideoMirroring = false
      connection.isVideoMirrored = false
    }
  }

  /// If the iPad has been turned over, turns the analysis picture and the preview with it.
  private func followScreen() {  // main thread
    let now = Self.interfaceOrientation()
    guard now != orientation else { return }
    orientation = now
    frameQueue.async { self.turnPicture(to: now) }
    NotificationCenter.default.post(name: Self.changed, object: nil)
  }

  // ---------------------------------------------------------------- frames

  /// Runs on `frameQueue` for every camera frame.
  func captureOutput(
    _ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection
  ) {
    let now = HostClock.now

    // Camera rate actually delivered, counted before any frame is skipped.
    if fpsWindowStart == 0 { fpsWindowStart = now }
    fpsWindowFrames += 1
    if now - fpsWindowStart >= 1 {
      let fps = Double(fpsWindowFrames) / (now - fpsWindowStart)
      fpsWindowStart = now
      fpsWindowFrames = 0
      lock.lock()
      cameraFps = fps
      lock.unlock()
    }

    framesSinceOrientationCheck += 1
    if framesSinceOrientationCheck >= 15 {
      framesSinceOrientationCheck = 0
      DispatchQueue.main.async { self.followScreen() }
    }

    // Capture time on the host clock, the clock sound and MIDI use. The camera normally stamps
    // frames with it already; otherwise assume the frame is 50 ms old on arrival and keep that
    // offset, since both clocks tick at the same rate.
    let stamp = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
    guard stamp.isFinite else { return }
    let offset: Double
    if let known = clockOffset {
      offset = known
    } else {
      let age = now - stamp
      offset = (age >= 0 && age <= 1.5) ? 0 : age - 0.05
      clockOffset = offset
    }
    let captured = stamp + offset

    guard let landmarker = landmarker else { return }
    lock.lock()
    let busy = inFlight && now - inFlightSince <= Self.stallSeconds
    if !busy {
      inFlight = true
      inFlightSince = now
    }
    lock.unlock()
    if busy { return }  // still working on the previous frame: skip this one

    // MediaPipe wants a time in whole milliseconds that always increases.
    var timestampMs = Int((captured * 1000).rounded())
    if timestampMs <= lastTimestampMs { timestampMs = lastTimestampMs + 1 }
    lastTimestampMs = timestampMs
    guard let pixels = CMSampleBufferGetImageBuffer(sampleBuffer) else {
      giveUp(timestampMs)
      return
    }
    do {
      let image = try MPImage(pixelBuffer: pixels)
      lock.lock()
      pending[timestampMs] = Pending(
        time: captured, start: HostClock.now,
        width: CVPixelBufferGetWidth(pixels), height: CVPixelBufferGetHeight(pixels))
      lock.unlock()
      try landmarker.detectAsync(image: image, timestampInMilliseconds: timestampMs)
      refusedInARow = 0
    } catch {
      giveUp(timestampMs)
      // One refused frame is skipped quietly. A tracker that refuses every frame has to be
      // reported, or the screen would simply show no hands: Flutter then tries the processor.
      refusedInARow += 1
      if refusedInARow == 30 { events.fail("TRACKER", error.localizedDescription) }
    }
  }

  /// Never let one failed frame stall the pipeline.
  private func giveUp(_ timestampMs: Int) {
    lock.lock()
    pending[timestampMs] = nil
    inFlight = false
    lock.unlock()
  }

  /// MediaPipe's result callback. Packs each hand as 63 image + 63 world numbers, the same
  /// packet MainActivity.kt sends.
  private func onHands(_ outcome: Result<HandLandmarkerResult, Error>, timestampMs: Int) {
    let now = HostClock.now
    lock.lock()
    let frame = pending.removeValue(forKey: timestampMs)
    pending = pending.filter { $0.key > timestampMs }  // older frames will never be answered
    inFlight = false
    let fps = cameraFps
    lock.unlock()

    switch outcome {
    case .failure(let error):
      events.fail("TRACKER", error.localizedDescription)
    case .success(let result):
      guard let frame = frame else { return }
      let image = result.landmarks
      let world = result.worldLandmarks
      var data: [Double] = []
      data.reserveCapacity(min(image.count, world.count) * 126)
      var hands = 0
      for i in 0..<min(image.count, world.count) where image[i].count == 21 && world[i].count == 21 {
        for p in image[i] {
          data.append(Double(p.x))
          data.append(Double(p.y))
          data.append(Double(p.z))
        }
        for p in world[i] {
          data.append(Double(p.x))
          data.append(Double(p.y))
          data.append(Double(p.z))
        }
        hands += 1
      }
      let packed = data.withUnsafeBufferPointer { Data(buffer: $0) }
      events.send([
        "t": frame.time,
        "ms": (now - frame.start) * 1000,
        "cameraFps": fps,
        "w": frame.width,
        "h": frame.height,
        "n": hands,
        "data": FlutterStandardTypedData(float64: packed),
      ])
    }
  }
}
