import AVFoundation
import Flutter

/// Microphone capture: the iPad counterpart of the sound half of native/android/MainActivity.kt.
///
/// Sound goes to Flutter as 16-bit mono PCM in chunks of 1/50 s, each stamped with the capture
/// time of its first sample on the host clock. Nothing is written to disk.
///
/// The audio session runs in "measurement" mode, which leaves out automatic gain control and
/// other processing: they would level out exactly the differences in loudness that the force
/// estimate is built on.
final class Microphone {
  struct Running {
    let source: String  // how the sound is captured, shown in the settings
    let input: String  // the microphone in use, "Default input" when iPadOS chose
    let rate: Int  // sample rate actually running
  }

  private struct Entry {
    let id: Int
    let name: String
    let external: Bool
    let port: AVAudioSessionPortDescription
    let source: AVAudioSessionDataSourceDescription?
  }

  private let events: EventStream
  private let queue: DispatchQueue  // start, stop and restart all run here
  private var engine: AVAudioEngine?
  private var observers: [NSObjectProtocol] = []
  private var wanted: (sampleRate: Int, inputId: Int)?

  init(events: EventStream, queue: DispatchQueue) {
    self.events = events
    self.queue = queue
  }

  // ---------------------------------------------------------------- which microphone

  /// Inputs worth offering: the built-in microphones and anything plugged in by USB or cable.
  private static func kind(_ type: AVAudioSession.Port) -> String? {
    switch type {
    case .builtInMic: return "Built-in microphone"
    case .usbAudio: return "USB microphone"
    case .headsetMic: return "Wired headset microphone"
    case .lineIn: return "Line input"
    default: return nil  // Bluetooth is left out: its telephone-quality link is no use for measuring loudness
    }
  }

  /// A number for an input that stays the same from one listing to the next.
  private static func identifier(_ text: String) -> Int {
    var hash: UInt32 = 2_166_136_261
    for byte in text.utf8 { hash = (hash ^ UInt32(byte)) &* 16_777_619 }
    return Int(hash & 0x7FFF_FFFF)
  }

  private static func entries(_ session: AVAudioSession) -> [Entry] {
    var list: [Entry] = []
    for port in session.availableInputs ?? [] {
      guard let kind = kind(port.portType) else { continue }
      let builtIn = port.portType == .builtInMic
      let sources = port.dataSources ?? []
      if builtIn && sources.count > 1 {
        // An iPad has several built-in microphones; each is offered by where it sits.
        for source in sources {
          list.append(
            Entry(
              id: identifier("\(port.uid)#\(source.dataSourceID)"),
              name: "\(kind) (\(source.dataSourceName.lowercased()))",
              external: false, port: port, source: source))
        }
      } else {
        let product = port.portName
        let name = builtIn || product.isEmpty ? kind : "\(kind): \(product)"
        list.append(Entry(id: identifier(port.uid), name: name, external: !builtIn, port: port, source: nil))
      }
    }
    return list
  }

  /// What Flutter shows in its list of microphones. Call again after plugging one in.
  func inputs() -> [[String: Any]] {
    let session = AVAudioSession.sharedInstance()
    // The list is complete only once the session is set up for recording.
    try? session.setCategory(.record, mode: .measurement, options: [])
    return Self.entries(session).map {
      ["id": $0.id, "name": $0.name, "external": $0.external, "rates": [Int]()]  // no rates: any
    }
  }

  // ---------------------------------------------------------------- start / stop

  /// Starts streaming an input to Flutter. `inputId` picks an input from `inputs()`; a negative
  /// value leaves the choice to iPadOS. Returns what is actually in use, or nil if recording is
  /// not possible.
  func start(sampleRate: Int, inputId: Int) -> Running? {
    stopEngine()
    guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { return nil }
    let session = AVAudioSession.sharedInstance()
    var inputName = "Default input"
    do {
      try session.setCategory(.record, mode: .measurement, options: [])
      try? session.setPreferredSampleRate(Double(sampleRate))
      try? session.setPreferredIOBufferDuration(0.01)
      if inputId >= 0, let entry = Self.entries(session).first(where: { $0.id == inputId }) {
        do {
          try session.setPreferredInput(entry.port)
          if let source = entry.source { try entry.port.setPreferredDataSource(source) }
          inputName = entry.name
        } catch {
          try? session.setPreferredInput(nil)
        }
      } else {
        try? session.setPreferredInput(nil)
      }
      try session.setActive(true)
    } catch {
      return nil
    }

    // A fresh engine each time: it takes the input's format as it is now.
    let engine = AVAudioEngine()
    let input = engine.inputNode
    let format = input.outputFormat(forBus: 0)
    let rate = Int(format.sampleRate.rounded())
    guard rate > 0, format.channelCount > 0 else {
      try? session.setActive(false, options: .notifyOthersOnDeactivation)
      return nil
    }
    let latency = session.inputLatency
    let events = self.events
    input.installTap(onBus: 0, bufferSize: AVAudioFrameCount(max(256, rate / 50)), format: format) { buffer, when in
      Microphone.deliver(buffer, when, rate: rate, latency: latency, to: events)
    }
    engine.prepare()
    do {
      try engine.start()
    } catch {
      input.removeTap(onBus: 0)
      try? session.setActive(false, options: .notifyOthersOnDeactivation)
      return nil
    }
    self.engine = engine
    wanted = (sampleRate, inputId)
    watch(engine)
    return Running(source: "measurement mode", input: inputName, rate: rate)
  }

  func stop() {
    wanted = nil
    stopEngine()
    try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
  }

  private func stopEngine() {
    for observer in observers { NotificationCenter.default.removeObserver(observer) }
    observers.removeAll()
    if let engine = engine {
      engine.inputNode.removeTap(onBus: 0)
      engine.stop()
    }
    engine = nil
  }

  /// A microphone plugged in or pulled out, or a call that took the sound away, stops the
  /// engine. Start again with the same wishes when that happens.
  private func watch(_ engine: AVAudioEngine) {
    let center = NotificationCenter.default
    observers.append(
      center.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { [weak self] _ in
        self?.restart()
      })
    observers.append(
      center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: nil) {
        [weak self] note in
        let kind = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
        if kind == AVAudioSession.InterruptionType.ended.rawValue { self?.restart() }
      })
  }

  private func restart() {
    queue.async { [weak self] in
      guard let self = self, let wanted = self.wanted else { return }
      _ = self.start(sampleRate: wanted.sampleRate, inputId: wanted.inputId)
    }
  }

  // ---------------------------------------------------------------- sound to Flutter

  /// Runs on a thread of the audio engine for every buffer the microphone delivers (about a
  /// tenth of a second each on an iPad, whatever size was asked for).
  private static func deliver(
    _ buffer: AVAudioPCMBuffer, _ when: AVAudioTime, rate: Int, latency: Double, to events: EventStream
  ) {
    guard let channels = buffer.floatChannelData else { return }
    let frames = Int(buffer.frameLength)
    guard frames > 0 else { return }
    let samples = channels[0]
    // Capture time of the first sample. The engine's own time stamp is used where it is valid;
    // the fallback assumes the buffer has just ended.
    let arrived = when.isHostTimeValid ? HostClock.seconds(ticks: when.hostTime) : HostClock.now - Double(frames) / Double(rate)
    let first = arrived - latency

    let chunk = max(1, rate / 50)
    var packets: [[String: Any]] = []
    packets.reserveCapacity(frames / chunk + 1)
    var start = 0
    while start < frames {
      let count = min(chunk, frames - start)
      var bytes = Data(count: count * 2)
      bytes.withUnsafeMutableBytes { raw in
        let out = raw.bindMemory(to: Int16.self)
        for i in 0..<count {
          let value = samples[start + i]
          let clipped = value.isFinite ? max(-1, min(1, value)) : 0
          out[i] = Int16((clipped * 32767).rounded()).littleEndian
        }
      }
      packets.append([
        "t": first + Double(start) / Double(rate),
        "rate": rate,
        "pcm": FlutterStandardTypedData(bytes: bytes),
      ])
      start += count
    }
    events.send(all: packets)
  }
}
