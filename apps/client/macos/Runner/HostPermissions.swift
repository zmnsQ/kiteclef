import AVFoundation
import ApplicationServices
import CoreGraphics
import FlutterMacOS

enum HostPermissions {
  /// These preflight calls inspect this process's TCC identity without prompting.
  static func status() -> [String: Bool] {
    [
      "screen": CGPreflightScreenCaptureAccess(),
      "input": AXIsProcessTrusted(),
      // Read-only: authorizationStatus never shows a prompt.
      "microphone": AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
    ]
  }

  static func handle(_ call: FlutterMethodCall, reply: @escaping FlutterResult) {
    switch call.method {
    case "diagnosticMode":
      // LaunchServices can add its process serial number. Match only a single
      // known mode flag; the caller cannot specify a destination or PID.
      let flags = CommandLine.arguments.dropFirst().filter { !$0.hasPrefix("-psn_") }
      switch flags {
      case ["--verify-input"]: reply("verify")
      case ["--input-helper-status"]: reply("status")
      default: reply("")
      }
    case "status":
      reply(status())
    case "requestMicrophone":
      switch AVCaptureDevice.authorizationStatus(for: .audio) {
      case .authorized: reply(true)
      case .notDetermined:
        AVCaptureDevice.requestAccess(for: .audio) { allowed in
          DispatchQueue.main.async { reply(allowed) }
        }
      default: reply(false)
      }
    case "requestScreen", "requestInput":
      guard let args = call.arguments as? [String: Any], args["role"] as? String == "host" else {
        reply(FlutterError(code: "HOST_ONLY", message: "请在被控端申请权限", details: nil))
        return
      }
      if call.method == "requestScreen" {
        if !CGPreflightScreenCaptureAccess() {
          _ = CGRequestScreenCaptureAccess()
        }
      } else if !AXIsProcessTrusted() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
      }
      // The user may still be in System Settings. Return the current decision.
      reply(status())
    default:
      reply(FlutterMethodNotImplemented)
    }
  }
}
