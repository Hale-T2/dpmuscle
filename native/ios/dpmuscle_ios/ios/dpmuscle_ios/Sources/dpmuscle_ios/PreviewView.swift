import AVFoundation
import Flutter
import UIKit

/// The camera picture under Flutter's drawing: the iPad counterpart of Android's PreviewView.
/// It fits the whole picture inside the view, keeps it upright when the iPad is turned, and
/// mirrors the front camera like a mirror, as iPadOS does by itself for a preview.
final class PreviewView: UIView {
  override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }

  private var previewLayer: AVCaptureVideoPreviewLayer? { layer as? AVCaptureVideoPreviewLayer }

  init(frame: CGRect, session: AVCaptureSession) {
    super.init(frame: frame)
    backgroundColor = .clear
    isOpaque = false
    isUserInteractionEnabled = false
    previewLayer?.videoGravity = .resizeAspect
    previewLayer?.session = session
    NotificationCenter.default.addObserver(
      self, selector: #selector(turnPicture), name: CameraTracker.changed, object: nil)
  }

  required init?(coder: NSCoder) {
    return nil  // never built from a storyboard
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    turnPicture()
  }

  @objc private func turnPicture() {
    guard let connection = previewLayer?.connection, connection.isVideoOrientationSupported else { return }
    connection.videoOrientation = CameraTracker.interfaceOrientation()
  }
}

/// Hands a preview view to Flutter's UiKitView.
final class PreviewFactory: NSObject, FlutterPlatformViewFactory {
  private let session: AVCaptureSession

  init(session: AVCaptureSession) {
    self.session = session
    super.init()
  }

  func create(withFrame frame: CGRect, viewIdentifier viewId: Int64, arguments args: Any?) -> FlutterPlatformView {
    PreviewHost(frame: frame, session: session)
  }
}

private final class PreviewHost: NSObject, FlutterPlatformView {
  private let preview: PreviewView

  init(frame: CGRect, session: AVCaptureSession) {
    preview = PreviewView(frame: frame, session: session)
    super.init()
  }

  func view() -> UIView {
    preview
  }
}
