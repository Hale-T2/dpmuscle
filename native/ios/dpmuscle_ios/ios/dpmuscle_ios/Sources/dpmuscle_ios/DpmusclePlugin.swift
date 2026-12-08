import AVFoundation
import Flutter
import UIKit

/// Native layer of DPmuscle for the iPad: the counterpart of native/android/MainActivity.kt.
/// It answers the same calls on the same channels (see lib/services/pose_service.dart), so the
/// Dart side is the same program on both tablets.
///
///   CameraTracker   camera capture and MediaPipe hand tracking
///   PreviewView     the camera picture under Flutter's drawing
///   Microphone      sound for the note detector
///   MidiInput       notes from a digital piano
///
/// Privacy: video frames and sound live only in memory; nothing is written to disk and this code
/// opens no network connection. iPadOS has no permission that would forbid the network to an
/// app, as Android's manifest does; see "Privacy on the iPad" in README.md.
///
/// Clocks: camera frames, sound and MIDI notes are all stamped on the host clock (HostClock).
public class DpmusclePlugin: NSObject, FlutterPlugin {
  private static let controlChannel = "dpmuscle/control"
  private static let frameChannel = "dpmuscle/frames"
  private static let audioChannel = "dpmuscle/audio"
  private static let midiChannel = "dpmuscle/midi"
  private static let previewViewType = "dpmuscle/preview"
  private static let handModelAsset = "assets/models/hand_landmarker.task"

  /// Starting and stopping take a moment and must not hold up the screen: they run here, one
  /// after the other.
  private let work = DispatchQueue(label: "dpmuscle.control")
  private let frames = EventStream()
  private let sound = EventStream()
  private let notes = EventStream()
  private let camera: CameraTracker
  private let microphone: Microphone
  private let midi: MidiInput
  private let modelPath: String?

  public static func register(with registrar: FlutterPluginRegistrar) {
    // The model is one of the app's Flutter assets, as on Android.
    let key = registrar.lookupKey(forAsset: handModelAsset)
    let instance = DpmusclePlugin(modelPath: Bundle.main.path(forResource: key, ofType: nil))
    let messenger = registrar.messenger()
    registrar.addMethodCallDelegate(
      instance, channel: FlutterMethodChannel(name: controlChannel, binaryMessenger: messenger))
    FlutterEventChannel(name: frameChannel, binaryMessenger: messenger).setStreamHandler(instance.frames)
    FlutterEventChannel(name: audioChannel, binaryMessenger: messenger).setStreamHandler(instance.sound)
    FlutterEventChannel(name: midiChannel, binaryMessenger: messenger).setStreamHandler(instance.notes)
    registrar.register(PreviewFactory(session: instance.camera.session), withId: previewViewType)
  }

  init(modelPath: String?) {
    self.modelPath = modelPath
    camera = CameraTracker(events: frames)
    microphone = Microphone(events: sound, queue: work)
    midi = MidiInput(events: notes)
    super.init()
  }

  public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let arguments = call.arguments as? [String: Any] ?? [:]
    switch call.method {
    case "requestAccess":
      requestAccess(result)
    case "start":
      start(
        front: arguments["front"] as? Bool ?? false,
        gpu: arguments["gpu"] as? Bool ?? true,
        cameraFps: arguments["cameraFps"] as? Int ?? 30,
        audio: arguments["audio"] as? Bool ?? true,
        sampleRate: arguments["sampleRate"] as? Int ?? 48000,
        inputId: arguments["inputId"] as? Int ?? -1,
        result: result)
    case "audioInputs":
      result(microphone.inputs())
    case "midiInputs":
      result(midi.sources())
    case "openMidi":
      result(midi.open(id: arguments["id"] as? Int ?? -1))
    case "closeMidi":
      midi.close()
      result(nil)
    case "stop":
      stop()
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  // ---------------------------------------------------------------- permission

  /// Asks for the camera and then the microphone. The app still works without the microphone.
  private func requestAccess(_ result: @escaping FlutterResult) {
    AVCaptureDevice.requestAccess(for: .video) { camera in
      AVCaptureDevice.requestAccess(for: .audio) { microphone in
        DispatchQueue.main.async { result(["camera": camera, "microphone": microphone]) }
      }
    }
  }

  // ---------------------------------------------------------------- start / stop

  private func start(
    front: Bool, gpu: Bool, cameraFps: Int, audio: Bool, sampleRate: Int, inputId: Int,
    result: @escaping FlutterResult
  ) {
    work.async {
      self.camera.stop()
      self.microphone.stop()
      guard let modelPath = self.modelPath else {
        DispatchQueue.main.async {
          result(FlutterError(code: "MODEL", message: "hand_landmarker.task is not in the app.", details: nil))
        }
        return
      }
      let delegate: String
      do {
        delegate = try self.camera.loadModel(path: modelPath, gpu: gpu)
      } catch {
        DispatchQueue.main.async {
          result(FlutterError(code: "MODEL", message: error.localizedDescription, details: nil))
        }
        return
      }
      let listening = audio ? self.microphone.start(sampleRate: sampleRate, inputId: inputId) : nil
      let requestedFps = self.camera.start(front: front, targetFps: cameraFps)
      DispatchQueue.main.async {
        UIApplication.shared.isIdleTimerDisabled = true  // keep the screen on while playing
        result([
          "delegate": delegate,
          "forearm": false,
          "microphone": listening?.source ?? "",
          "input": listening?.input ?? "",
          "sampleRate": listening?.rate ?? 0,
          "requestedFps": requestedFps,
        ])
      }
    }
  }

  private func stop() {
    UIApplication.shared.isIdleTimerDisabled = false
    work.async {
      self.camera.stop()
      self.microphone.stop()
      self.camera.unloadModel()
    }
  }
}
