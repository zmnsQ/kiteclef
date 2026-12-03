import AVFoundation
import ApplicationServices
import CoreGraphics
import FlutterMacOS
#if canImport(ScreenCaptureKit)
// Weak so the Runner still launches on macOS 12.0–12.2 (deployment target).
@_weakLinked import ScreenCaptureKit
#endif

enum HostPermissions {
  /// These preflight calls inspect this process's TCC identity without prompting.
  static func status() -> [String: Bool] {
    [
      "screen": CGPreflightScreenCaptureAccess(),
      "input": AXIsProcessTrusted(),
      "post_event": CGPreflightPostEventAccess(),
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
          requestScreenCaptureKit()
        }
      } else {
        if !AXIsProcessTrusted() {
          let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
          _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
        }
        // The input helper also checks CGPreflightPostEventAccess().
        if !CGPreflightPostEventAccess() {
          _ = CGRequestPostEventAccess()
        }
      }
      // The user may still be in System Settings. Return the current decision.
      reply(status())
    default:
      reply(FlutterMethodNotImplemented)
    }
  }

  /// Modern macOS only shows the "Screen & System Audio Recording" prompt and
  /// lists the app in System Settings once ScreenCaptureKit is asked for
  /// content. Only called from an explicit request, never from status().
  private static func requestScreenCaptureKit() {
    #if canImport(ScreenCaptureKit)
    if #available(macOS 12.3, *) {
      SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) { _, _ in }
    }
    #endif
  }
}
