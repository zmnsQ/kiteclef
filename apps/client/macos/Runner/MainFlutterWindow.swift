import AVFoundation
import Cocoa
import ServiceManagement
import FlutterMacOS

/// Shares the clear top inset with the native traffic lights. Controls, the
/// streaming HUD and the rest of the Flutter surface keep their own hit tests.
private final class WindowDragRegion: NSView {
  override func hitTest(_ point: NSPoint) -> NSView? {
    guard window?.styleMask.contains(.fullScreen) == false else { return nil }
    return super.hitTest(point)
  }

  override func mouseDown(with event: NSEvent) {
    guard let window else { return }
    if event.clickCount == 2 {
      switch UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") {
      case "Minimize": window.miniaturize(nil)
      case "None": break
      default: window.performZoom(nil)
      }
    } else {
      window.performDrag(with: event)
    }
  }
}

class MainFlutterWindow: NSWindow {
  private var updater: AppUpdater?
  private var tray: TrayController?

  override func close() {
    if tray?.hidesOnClose == true {
      orderOut(nil)
    } else {
      super.close()
    }
  }

  private var inboundPanel: InboundPanel?
  private var settings: FlutterMethodChannel?
  private var wakeActivity: NSObjectProtocol?
  private var permissions: FlutterMethodChannel?
  private var activeObserver: NSObjectProtocol?
  private var nativeMedia: NativeMediaPlugin?
  private let engine = AVAudioEngine()
  private let player = AVAudioPlayerNode()
  private var pending = 0
  private var generation = 0
  private var audio: FlutterMethodChannel?
  private let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!

  override func sendEvent(_ event: NSEvent) {
    if !event.fromRemoteDesktopInput { super.sendEvent(event) }
  }

  override func awakeFromNib() {
    super.awakeFromNib()
    appearance = NSAppearance(named: .aqua)
    title = "筝序 · Kiteclef"
    titleVisibility = .hidden
    titlebarAppearsTransparent = true
    titlebarSeparatorStyle = .none
    styleMask.insert(.fullSizeContentView)
    let controller = FlutterViewController()
    contentViewController = controller
    let dragRegion = WindowDragRegion()
    dragRegion.translatesAutoresizingMaskIntoConstraints = false
    dragRegion.setAccessibilityElement(false)
    controller.view.addSubview(dragRegion)
    NSLayoutConstraint.activate([
      dragRegion.topAnchor.constraint(equalTo: controller.view.topAnchor),
      dragRegion.leadingAnchor.constraint(equalTo: controller.view.leadingAnchor, constant: 84),
      dragRegion.widthAnchor.constraint(equalToConstant: 108),
      dragRegion.heightAnchor.constraint(equalToConstant: 28),
    ])
    setContentSize(NSSize(width: 1130, height: 760))
    minSize = NSSize(width: 720, height: 565)
    center()
    // Benchmarks open their own small visible window without sending system
    // input. Actual users control window placement and focus normally.
    if ProcessInfo.processInfo.environment["RD_NATIVE_TEST_DIR"] != nil {
      minSize = NSSize(width: 320, height: 200)
      setContentSize(NSSize(width: 640, height: 360))
      center()
      level = .floating
      collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
      DispatchQueue.main.async {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        self.makeKeyAndOrderFront(nil)
      }
    }
    RegisterGeneratedPlugins(registry: controller)
    updater = AppUpdater(messenger: controller.engine.binaryMessenger)
    tray = TrayController(window: self, messenger: controller.engine.binaryMessenger)
    inboundPanel = InboundPanel(messenger: controller.engine.binaryMessenger, owner: self)
    permissions = FlutterMethodChannel(
      name: "dev.remotedesktop/permissions", binaryMessenger: controller.engine.binaryMessenger)
    permissions?.setMethodCallHandler { call, reply in HostPermissions.handle(call, reply: reply) }
    // Returning from System Settings: ask Flutter to re-read permissions now.
    activeObserver = NotificationCenter.default.addObserver(
      forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
    ) { [weak self] _ in
      self?.permissions?.invokeMethod("changed", arguments: nil)
    }
    settings = FlutterMethodChannel(name: "dev.remotedesktop/preferences", binaryMessenger: controller.engine.binaryMessenger)
    settings?.setMethodCallHandler { [weak self] call, reply in
      guard let self else { reply(FlutterMethodNotImplemented); return }
      let enabled = (call.arguments as? [String: Any])?["enabled"] as? Bool ?? false
      switch call.method {
      case "setWindowDrag": dragRegion.isHidden = !enabled; reply(nil)
      case "minimize": self.miniaturize(nil); reply(nil)
      case "preventSleep":
        if let token = self.wakeActivity { ProcessInfo.processInfo.endActivity(token); self.wakeActivity = nil }
        if enabled { self.wakeActivity = ProcessInfo.processInfo.beginActivity(options: [.idleSystemSleepDisabled], reason: "Active Remote Desktop session") }
        reply(nil)
      case "startupStatus", "setStartup":
        guard #available(macOS 13, *) else { reply(["supported": false]); return }
        let service = SMAppService.mainApp
        do {
          if call.method == "setStartup" {
            if enabled && service.status != .enabled && service.status != .requiresApproval { try service.register() }
            if !enabled && service.status != .notRegistered { try service.unregister() }
          }
          reply(["supported": true, "enabled": service.status == .enabled, "pending": service.status == .requiresApproval])
        } catch { reply(FlutterError(code: "STARTUP", message: error.localizedDescription, details: nil)) }
      default: reply(FlutterMethodNotImplemented)
      }
    }
    nativeMedia = NativeMediaPlugin(controller.registrar(forPlugin: "NativeMedia"))
    engine.attach(player)
    audio = FlutterMethodChannel(name: "dev.remotedesktop/audio", binaryMessenger: controller.engine.binaryMessenger)
    audio?.setMethodCallHandler { [weak self] call, reply in
      guard let self else { reply(nil); return }
      switch call.method {
      case "pcm":
        do {
          if let packet = call.arguments as? FlutterStandardTypedData { try self.play(packet.data) }
          reply(nil)
        } catch {
          self.stopAudio()
          reply(FlutterError(code: "AUDIO_OUTPUT", message: error.localizedDescription, details: nil))
        }
      case "stop":
        self.stopAudio()
        reply(nil)
      default: reply(FlutterMethodNotImplemented)
      }
    }
    MacUpdateInstaller.acknowledgeRelaunch()
  }

  private func play(_ data: Data) throws {
    guard !data.isEmpty, data.count % 2 == 0, data.count <= 3840, pending < 6 else { return }
    if !engine.isRunning {
      engine.connect(player, to: engine.mainMixerNode, format: format)
      try engine.start()
      player.play()
    }
    let frames = AVAudioFrameCount(data.count / 2)
    guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames),
          let channel = buffer.floatChannelData?[0] else { return }
    buffer.frameLength = frames
    data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
      for i in 0..<Int(frames) {
        let sample = bytes.loadUnaligned(fromByteOffset: i * 2, as: Int16.self)
        channel[i] = Float(Int16(littleEndian: sample)) / 32768
      }
    }
    let epoch = generation
    pending += 1
    player.scheduleBuffer(buffer) { [weak self] in
      DispatchQueue.main.async {
        guard let self, self.generation == epoch else { return }
        self.pending -= 1
      }
    }
  }

  private func stopAudio() {
    generation += 1
    pending = 0
    player.stop()
    engine.stop()
  }
}
