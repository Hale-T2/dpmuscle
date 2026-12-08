import Foundation

/// One clock for camera frames, sound and MIDI, so Dart can line a note up with a movement:
/// seconds of the iPad's host clock. AVFoundation stamps camera frames and sound with it,
/// CoreMIDI stamps notes with it, and it stops while the iPad sleeps.
enum HostClock {
  private static let secondsPerTick: Double = {
    var info = mach_timebase_info_data_t()
    mach_timebase_info(&info)
    return Double(info.numer) / Double(info.denom) / 1e9
  }()

  static func seconds(ticks: UInt64) -> Double {
    Double(ticks) * secondsPerTick
  }

  static var now: Double {
    seconds(ticks: mach_absolute_time())
  }
}
