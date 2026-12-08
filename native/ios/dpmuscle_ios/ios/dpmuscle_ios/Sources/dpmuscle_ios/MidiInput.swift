import CoreMIDI
import Foundation

/// MIDI input from a digital piano: the iPad counterpart of the MIDI half of
/// native/android/MainActivity.kt. A piano on a USB cable shows up here by itself.
///
/// Forwards key presses, releases and the sustain pedal, stamped on the host clock.
final class MidiInput {
  private let events: EventStream

  // main thread only
  private var client = MIDIClientRef()
  private var port = MIDIPortRef()
  private var awake = false
  private var connected: MIDIEndpointRef?

  /// How many 32-bit words a message of each type takes in a MIDI event packet.
  private static let wordsPerMessage = [1, 1, 1, 2, 2, 4, 1, 1, 2, 2, 2, 3, 3, 4, 4, 4]

  init(events: EventStream) {
    self.events = events
  }

  /// Opens CoreMIDI the first time the player asks about MIDI pianos, not when the app starts:
  /// someone playing an acoustic piano never needs it.
  private func wake() {
    guard !awake else { return }
    awake = true
    MIDIClientCreateWithBlock("DPmuscle" as CFString, &client) { [weak self] notification in
      // Something was plugged in or pulled out.
      guard notification.pointee.messageID == .msgSetupChanged else { return }
      DispatchQueue.main.async { [weak self] in self?.devicesChanged() }
    }
    // Asking for the MIDI 1.0 protocol makes CoreMIDI deliver plain note messages whatever
    // the piano speaks.
    MIDIInputPortCreateWithProtocol(client, "DPmuscle notes" as CFString, ._1_0, &port) { [weak self] list, _ in
      self?.receive(list)
    }
  }

  // ---------------------------------------------------------------- which piano

  private static func identifier(_ source: MIDIEndpointRef) -> Int? {
    var unique: Int32 = 0
    guard MIDIObjectGetIntegerProperty(source, kMIDIPropertyUniqueID, &unique) == noErr else { return nil }
    return Int(UInt32(bitPattern: unique))  // never negative: Flutter uses -1 for "none"
  }

  private static func name(_ source: MIDIEndpointRef) -> String {
    var value: Unmanaged<CFString>?
    if MIDIObjectGetStringProperty(source, kMIDIPropertyDisplayName, &value) == noErr, let value = value {
      return value.takeRetainedValue() as String
    }
    return "MIDI device"
  }

  private static func allSources() -> [(id: Int, endpoint: MIDIEndpointRef)] {
    var list: [(id: Int, endpoint: MIDIEndpointRef)] = []
    for index in 0..<MIDIGetNumberOfSources() {
      let endpoint = MIDIGetSource(index)
      if endpoint != 0, let id = identifier(endpoint) { list.append((id, endpoint)) }
    }
    return list
  }

  /// MIDI devices that send notes to the iPad, e.g. a digital piano on its USB TO HOST socket.
  func sources() -> [[String: Any]] {
    wake()
    return Self.allSources().map { ["id": $0.id, "name": Self.name($0.endpoint)] }
  }

  func open(id: Int) -> Bool {
    wake()
    close()
    guard let source = Self.allSources().first(where: { $0.id == id }) else { return false }
    guard MIDIPortConnectSource(port, source.endpoint, nil) == noErr else { return false }
    connected = source.endpoint
    return true
  }

  func close() {
    if let endpoint = connected { MIDIPortDisconnectSource(port, endpoint) }
    connected = nil
  }

  /// Tells Flutter when a piano is plugged in or pulled out, so it can refresh its list.
  private func devicesChanged() {
    if let endpoint = connected, !Self.allSources().contains(where: { $0.endpoint == endpoint }) { close() }
    events.send(["type": "devices"])
  }

  // ---------------------------------------------------------------- notes

  /// Runs on a CoreMIDI thread. Each packet holds whole messages, one or more 32-bit words each.
  private func receive(_ list: UnsafePointer<MIDIEventList>) {
    var out: [[String: Any]] = []
    for packet in list.unsafeSequence() {
      let stamp = packet.pointee.timeStamp
      let t = stamp == 0 ? HostClock.now : HostClock.seconds(ticks: stamp)
      let words = packet.words()
      var i = words.startIndex
      while i < words.endIndex {
        let word = words[i]
        let type = Int(word >> 28)
        i += Self.wordsPerMessage[type]
        guard type == 2 else { continue }  // 2 = a MIDI 1.0 note, controller or similar message
        let status = Int((word >> 16) & 0xF0)
        let first = Int((word >> 8) & 0x7F)
        let second = Int(word & 0x7F)
        switch status {
        case 0x90:  // a note-on with velocity 0 is a release
          out.append(["type": "note", "t": t, "key": first, "velocity": second, "on": second > 0])
        case 0x80:
          out.append(["type": "note", "t": t, "key": first, "velocity": 0, "on": false])
        case 0xB0 where first == 64:
          out.append(["type": "pedal", "t": t, "value": second])
        default:
          break
        }
      }
    }
    if !out.isEmpty { events.send(all: out) }
  }
}
