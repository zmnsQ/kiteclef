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

/// A second Flutter view on the existing engine shares the authenticated node,
/// texture registry, and Dart controller with the workspace.
final class RemoteCanvasWindow: NSWindow {
  override func sendEvent(_ event: NSEvent) {
    if !event.fromRemoteDesktopInput { super.sendEvent(event) }
  }
}

private final class RemoteCanvasWindows: NSObject, NSWindowDelegate {
  private let channel: FlutterMethodChannel
  private weak var main: MainFlutterWindow?
  private let engine: FlutterEngine
  private var child: RemoteCanvasWindow?
  private var session: String?
  private var userSized = false
  private var fittedAspect: CGFloat?

  init(engine: FlutterEngine, main: MainFlutterWindow) {
    self.engine = engine
    self.main = main
    channel = FlutterMethodChannel(name: "dev.remotedesktop/session-window", binaryMessenger: engine.binaryMessenger)
    super.init()
    channel.setMethodCallHandler { [weak self] call, reply in
      guard let self else { reply(FlutterMethodNotImplemented); return }
      let args = call.arguments as? [String: Any]
      guard let id = args?["sid"] as? String, !id.isEmpty else {
        reply(FlutterError(code: "INVALID_SESSION", message: "会话已结束", details: nil)); return
      }
      switch call.method {
      case "open":
        if self.session != id { self.dismiss() }
        if self.child == nil {
          let view = FlutterViewController(engine: self.engine, nibName: nil, bundle: nil)
          let window = RemoteCanvasWindow(contentRect: .zero,
            styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
          window.isReleasedWhenClosed = false
          window.contentViewController = view
          window.delegate = self
          window.contentMinSize = NSSize(width: 200, height: 140)
          window.title = args?["title"] as? String ?? "远程控制"
          window.collectionBehavior = [.fullScreenPrimary, .moveToActiveSpace]
          self.userSized = false
          self.fittedAspect = nil
          self.fit(window, on: self.main?.screen ?? NSScreen.main, aspect: self.aspect(from: args) ?? 16.0 / 9.0)
          self.child = window
          self.session = id
        }
        guard let child = self.child, let view = child.contentViewController as? FlutterViewController else {
          reply(FlutterError(code: "WINDOW_UNAVAILABLE", message: "无法创建远控窗口", details: nil)); return
        }
        if child.isMiniaturized { child.deminiaturize(nil) }
        if !NSApp.isActive { NSApp.activate(ignoringOtherApps: true) }
        child.makeKeyAndOrderFront(nil)
        reply(NSNumber(value: view.viewIdentifier))
      case "fit":
        if self.session == id, let window = self.child, let aspect = self.aspect(from: args),
           !self.userSized, !window.inLiveResize, !window.styleMask.contains(.fullScreen) {
          self.fit(window, on: window.screen ?? self.main?.screen ?? NSScreen.main, aspect: aspect)
        }
        reply(nil)
      case "screen":
        // Read the display that owns this Flutter view. The workspace and the
        // streaming window may be on different monitors with different scales.
        let viewId = (args?["view_id"] as? NSNumber)?.int64Value
        let childView = self.child?.contentViewController as? FlutterViewController
        let window: NSWindow? = (viewId == 0) ? self.main :
          ((self.session == id && childView.map { Int64($0.viewIdentifier) } == viewId) ? self.child : nil)
        guard let screen = window?.screen,
              let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
              let mode = CGDisplayCopyDisplayMode(number.uint32Value) else {
          reply(nil); return
        }
        let rotation = Int(CGDisplayRotation(number.uint32Value).rounded()) % 180
        let landscape = rotation == 0
        reply(["width": landscape ? mode.pixelWidth : mode.pixelHeight,
               "height": landscape ? mode.pixelHeight : mode.pixelWidth,
               "scale": screen.backingScaleFactor])
      case "close":
        if self.session == id { self.dismiss() }
        reply(nil)
      case "workspace":
        if self.session == id {
          self.main?.deminiaturize(nil)
          self.main?.makeKeyAndOrderFront(nil)
        }
        reply(nil)
      default: reply(FlutterMethodNotImplemented)
      }
    }
  }

  private func aspect(from args: [String: Any]?) -> CGFloat? {
    guard let w = args?["width"] as? NSNumber, let h = args?["height"] as? NSNumber,
          w.doubleValue.isFinite, h.doubleValue.isFinite,
          w.doubleValue >= 1, h.doubleValue >= 1 else { return nil }
    return CGFloat(w.doubleValue / h.doubleValue)
  }

  private func fit(_ window: NSWindow, on screen: NSScreen?, aspect: CGFloat) {
    guard let screen, fittedAspect != aspect else { return }
    let chrome = window.frameRect(forContentRect: .zero).size
    let frame = RemoteCanvasLayout.frame(in: screen.visibleFrame, chrome: chrome, aspect: aspect)
    window.setFrame(frame, display: window.isVisible)
    fittedAspect = aspect
  }

  func windowWillStartLiveResize(_ notification: Notification) {
    userSized = true
  }

  func windowShouldZoom(_ window: NSWindow, toFrame newFrame: NSRect) -> Bool {
    userSized = true
    return true
  }

  private func dismiss() {
    guard let child else { return }
    child.delegate = nil
    child.orderOut(nil)
    child.contentViewController = nil
    child.close()
    self.child = nil
    session = nil
  }

  func windowShouldClose(_ sender: NSWindow) -> Bool {
    if sender === child, let session {
      channel.invokeMethod("closeRequested", arguments: session)
    }
    return false
  }
}

/// Peer-scoped tool windows share the Flutter engine, not the desktop canvas.
private final class DedicatedToolWindows: NSObject, NSWindowDelegate {
  private let channel: FlutterMethodChannel
  private let engine: FlutterEngine
  private weak var main: MainFlutterWindow?
  private var entries: [String: (window: NSWindow, viewID: Int64)] = [:]

  init(engine: FlutterEngine, main: MainFlutterWindow) {
    self.engine = engine
    self.main = main
    channel = FlutterMethodChannel(
      name: "dev.remotedesktop/tool-window", binaryMessenger: engine.binaryMessenger)
    super.init()
    channel.setMethodCallHandler { [weak self] call, reply in
      guard let self else { reply(FlutterMethodNotImplemented); return }
      guard let args = call.arguments as? [String: Any],
            let key = args["key"] as? String, !key.isEmpty else {
        reply(FlutterError(code: "INVALID_TOOL", message: "缺少工具窗口标识", details: nil))
        return
      }
      switch call.method {
      case "open":
        if let existing = self.entries[key] {
          if existing.window.isMiniaturized { existing.window.deminiaturize(nil) }
          let size = existing.window.contentRect(forFrameRect: existing.window.frame).size
          if size.width < 2 || size.height < 2 { self.place(existing.window) }
          existing.window.makeKeyAndOrderFront(nil)
          reply(NSNumber(value: existing.viewID))
          return
        }
        let view = FlutterViewController(engine: self.engine, nibName: nil, bundle: nil)
        let window = RemoteCanvasWindow(contentRect: .zero,
          styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.contentViewController = view
        window.title = args["title"] as? String ?? "设备工具"
        let viewID = Int64(view.viewIdentifier)
        self.entries[key] = (window, viewID)
        self.place(window)
        window.makeKeyAndOrderFront(nil)
        reply(NSNumber(value: viewID))
      case "close":
        if let selected = self.entries[key],
           (args["view_id"] as? NSNumber)?.int64Value == selected.viewID {
          selected.window.close()
        }
        reply(nil)
      default:
        reply(FlutterMethodNotImplemented)
      }
    }
  }

  private func place(_ window: NSWindow) {
    // Installing the Flutter controller can replace the constructor's initial
    // content geometry. Size the actual window only after attaching the view.
    let chrome = window.frameRect(forContentRect: .zero).size
    guard let screen = main?.screen ?? NSScreen.main ?? NSScreen.screens.first else {
      window.contentMinSize = NSSize(width: 540, height: 360)
      window.setContentSize(NSSize(width: 900, height: 640))
      return
    }
    let visible = screen.visibleFrame
    let width = min(900, max(1, visible.width - chrome.width))
    let height = min(640, max(1, visible.height - chrome.height))
    window.contentMinSize = NSSize(width: min(540, width), height: min(360, height))
    let size = window.frameRect(forContentRect: NSRect(x: 0, y: 0, width: width, height: height)).size
    let frame = NSRect(x: visible.midX - size.width / 2, y: visible.midY - size.height / 2,
                       width: size.width, height: size.height)
    window.setFrame(frame, display: window.isVisible)
  }

  func windowWillClose(_ notification: Notification) {
    guard let window = notification.object as? NSWindow,
          let selected = entries.first(where: { $0.value.window === window }) else { return }
    entries.removeValue(forKey: selected.key)
    channel.invokeMethod("closed", arguments: NSNumber(value: selected.value.viewID))
    // Unregister only this Flutter view. Another tool or the desktop canvas
    // must not lose its view or its authenticated controller.
    window.delegate = nil
    window.contentViewController = nil
  }
}

class MainFlutterWindow: NSWindow {
  private var canvasWindows: RemoteCanvasWindows?
  private var toolWindows: DedicatedToolWindows?
  private var updater: AppUpdater?
  private var tray: TrayController?

  var staysInTray: Bool { tray?.hidesOnClose == true }

  override func performClose(_ sender: Any?) {
    if staysInTray && !AppDelegate.isTerminating {
      if styleMask.contains(.fullScreen) {
        toggleFullScreen(nil)
      }
      orderOut(nil)
      return
    }
    super.performClose(sender)
  }

  override func close() {
    if staysInTray && !AppDelegate.isTerminating {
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
  private var audio: FlutterMethodChannel?
  private var audioBySession: [UUID: SessionPcmPlayback] = [:]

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
    let sharedEngine = FlutterEngine(name: "kiteclef.desktop", project: nil, allowHeadlessExecution: true)
    let controller = FlutterViewController(engine: sharedEngine, nibName: nil, bundle: nil)
    // Flutter 3.50's macOS embedder uses this same switch when its window
    // controller creates multiple views. Keep ID 0 for the main window and
    // for plugins that still obtain their presenter through engine.viewController.
    let multiView = NSSelectorFromString("enableMultiView")
    if sharedEngine.responds(to: multiView) {
      sharedEngine.viewController = nil
      _ = sharedEngine.perform(multiView)
      sharedEngine.viewController = controller
      canvasWindows = RemoteCanvasWindows(engine: sharedEngine, main: self)
      toolWindows = DedicatedToolWindows(engine: sharedEngine, main: self)
    }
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
    audio = FlutterMethodChannel(name: "dev.remotedesktop/audio", binaryMessenger: controller.engine.binaryMessenger)
    audio?.setMethodCallHandler { [weak self] call, reply in
      guard let self else { reply(nil); return }
      let args = call.arguments as? [String: Any]
      guard let rawSID = args?["sid"] as? String, let sid = UUID(uuidString: rawSID) else {
        reply(FlutterError(code: "AUDIO_OUTPUT", message: "无效的音频会话", details: nil)); return
      }
      switch call.method {
      case "pcm":
        guard let packet = args?["bytes"] as? FlutterStandardTypedData,
              self.audioBySession[sid] != nil || self.audioBySession.count < 4 else {
          reply(nil); return
        }
        let playback = self.audioBySession[sid] ?? SessionPcmPlayback()
        self.audioBySession[sid] = playback
        do {
          try playback.play(packet.data)
          reply(nil)
        } catch {
          self.audioBySession.removeValue(forKey: sid)?.stop()
          reply(FlutterError(code: "AUDIO_OUTPUT", message: error.localizedDescription, details: nil))
        }
      case "stop":
        self.audioBySession.removeValue(forKey: sid)?.stop()
        reply(nil)
      default: reply(FlutterMethodNotImplemented)
      }
    }
    MacUpdateInstaller.acknowledgeRelaunch()
  }

}

private final class SessionPcmPlayback {
  private let engine = AVAudioEngine()
  private let player = AVAudioPlayerNode()
  private var pending = 0
  private var generation = 0
  private let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!

  init() { engine.attach(player) }

  func play(_ data: Data) throws {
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

  func stop() {
    generation += 1
    pending = 0
    player.stop()
    engine.stop()
  }
}
