import Flutter
import Foundation

/// One stream of events to Flutter (camera results, sound or MIDI). Flutter may only be called
/// on the main thread, so everything sent here hops to it first.
final class EventStream: NSObject, FlutterStreamHandler {
  private var sink: FlutterEventSink?  // main thread only

  func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
    sink = events
    return nil
  }

  func onCancel(withArguments arguments: Any?) -> FlutterError? {
    sink = nil
    return nil
  }

  func send(_ event: [String: Any]) {
    DispatchQueue.main.async { self.sink?(event) }
  }

  /// Several events in their order, with one hop to the main thread.
  func send(all events: [[String: Any]]) {
    DispatchQueue.main.async {
      guard let sink = self.sink else { return }
      for event in events { sink(event) }
    }
  }

  func fail(_ code: String, _ message: String) {
    DispatchQueue.main.async { self.sink?(FlutterError(code: code, message: message, details: nil)) }
  }
}
