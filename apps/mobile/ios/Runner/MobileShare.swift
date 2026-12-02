import CoreImage
import Flutter
import ReplayKit
import UIKit

/// ReplayKit supplies pixels from this app only, after the system prompt.
final class MobileShare: NSObject, FlutterStreamHandler {
  private let recorder = RPScreenRecorder.shared()
  private let context = CIContext(options: [.cacheIntermediates: false])
  private var sink: FlutterEventSink?
  private let gate = NSLock()
  private var epoch = 0
  private var active = false
  private var busy = false
  private var last = 0.0
  private var background: NSObjectProtocol?
  private var starting = false

  func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
    sink = events
    return nil
  }
  func onCancel(withArguments arguments: Any?) -> FlutterError? {
    sink = nil
    stop { _ in }
    return nil
  }
  func start(_ result: @escaping FlutterResult) {
    guard sink != nil, recorder.isAvailable, !starting, !recorder.isRecording else {
      result(FlutterError(code: "share_unavailable", message: "当前无法共享应用画面", details: nil))
      return
    }
    starting = true
    gate.lock()
    epoch += 1
    let ticket = epoch
    active = true
    last = 0
    gate.unlock()
    recorder.isMicrophoneEnabled = false
    recorder.isCameraEnabled = false
    recorder.startCapture(handler: { [weak self] sample, kind, error in
      guard let self else { return }
      if let error {
        DispatchQueue.main.async { self.failed(error, ticket) }
      } else if kind == .video, let pixel = CMSampleBufferGetImageBuffer(sample) {
        self.deliver(pixel, sample, ticket)
      }
    }, completionHandler: { [weak self] error in
      DispatchQueue.main.async {
        guard let self else { return }
        self.starting = false
        guard self.current(ticket), error == nil else {
          if self.recorder.isRecording { self.recorder.stopCapture { _ in } }
          self.invalidate()
          result(FlutterError(code: "share_unavailable", message: error?.localizedDescription ?? "共享已取消", details: nil))
          return
        }
        self.background = NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification,
          object: nil, queue: .main) { [weak self] _ in
          self?.failed(NativeFailure("应用进入后台，共享已停止"), ticket)
        }
        result(nil)
      }
    })
  }
  private func current(_ ticket: Int) -> Bool {
    gate.lock(); defer { gate.unlock() }
    return active && epoch == ticket
  }
  private func invalidate() {
    gate.lock(); active = false; epoch += 1; gate.unlock()
    if let background { NotificationCenter.default.removeObserver(background); self.background = nil }
  }
  private func failed(_ error: Error, _ ticket: Int) {
    guard current(ticket) else { return }
    sink?(FlutterError(code: "share_ended", message: error.localizedDescription, details: nil))
    stop { _ in }
  }
  func stop(_ result: @escaping FlutterResult) {
    invalidate()
    guard recorder.isRecording else { result(nil); return }
    recorder.stopCapture { error in
      DispatchQueue.main.async {
        if let error { result(FlutterError(code: "share_stop", message: error.localizedDescription, details: nil)) }
        else { result(nil) }
      }
    }
  }
  private func deliver(_ pixel: CVPixelBuffer, _ sample: CMSampleBuffer, _ ticket: Int) {
    let now = ProcessInfo.processInfo.systemUptime
    gate.lock()
    guard active, ticket == epoch, !busy, now - last >= 1 / 6.0 else { gate.unlock(); return }
    busy = true; last = now; gate.unlock()
    var image = CIImage(cvImageBuffer: pixel)
    if let n = CMGetAttachment(sample, key: RPVideoSampleOrientationKey as CFString, attachmentModeOut: nil) as? NSNumber {
      image = image.oriented(forExifOrientation: n.int32Value)
    }
    let scale = min(1, 1280 / max(image.extent.width, image.extent.height))
    image = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
    let data = context.jpegRepresentation(of: image, colorSpace: CGColorSpaceCreateDeviceRGB(),
                                          options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.7])
    DispatchQueue.main.async {
      self.gate.lock()
      self.busy = false
      let valid = self.active && ticket == self.epoch
      self.gate.unlock()
      if valid, let data { self.sink?(FlutterStandardTypedData(bytes: data)) }
    }
  }
}
