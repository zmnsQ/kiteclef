import Cocoa
import FlutterMacOS

/// A local, nonactivating session control stays visible when the remote desktop
/// is in use and the main app window is behind another app or minimized.
final class InboundPanel: NSObject {
  private static let rows = [
    ("input", "允许对方操作键鼠"), ("clipboard", "共享剪贴板"), ("file", "传输文件"),
    ("input_lock", "锁定本机键鼠"), ("mute", "本机静音"), ("privacy", "防窥黑屏"),
  ]
  private let channel: FlutterMethodChannel
  private weak var owner: NSWindow?
  private var window: NSPanel?
  private var state = [String: Any]()
  private var expanded = false
  private var pending = Set<String>()
  private var micLabel: NSTextField?
  private var elapsedLabel: NSTextField?
  private var timer: Timer?
  private var feedback: String?

  init(messenger: FlutterBinaryMessenger, owner: NSWindow) {
    self.channel = FlutterMethodChannel(name: "dev.remotedesktop/incoming-panel", binaryMessenger: messenger)
    self.owner = owner
    super.init()
    channel.setMethodCallHandler { [weak self] call, reply in
      guard let self, let args = call.arguments as? [String: Any] else { reply(false); return }
      switch call.method {
      case "update":
        guard let sid = args["sid"] as? String, !sid.isEmpty, args["generation"] is Int else { reply(false); return }
        self.update(args)
        reply(true)
      case "expand":
        guard self.matches(args) else { reply(false); return }
        self.expanded = true
        self.render()
        self.window?.orderFrontRegardless()
        reply(true)
      case "hide":
        if self.matches(args) { self.closePanel() }
        reply(true)
      default: reply(FlutterMethodNotImplemented)
      }
    }
  }

  private func matches(_ candidate: [String: Any]) -> Bool {
    guard let sid = state["sid"] as? String, let epoch = state["generation"] as? Int else { return false }
    return candidate["sid"] as? String == sid && candidate["generation"] as? Int == epoch
  }

  private func update(_ value: [String: Any]) {
    if matches(value), window != nil {
      var previous = state
      var next = value
      previous.removeValue(forKey: "mic_level")
      next.removeValue(forKey: "mic_level")
      if NSDictionary(dictionary: previous).isEqual(to: next) {
        state = value
        micLabel?.stringValue = microphoneTitle
        return
      }
    } else { closePanel() }
    state = value
    if window == nil {
      let panel = LocalControlPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                          backing: .buffered, defer: false)
      panel.title = "来访控制"
      panel.setAccessibilityLabel("来访控制")
      panel.isOpaque = false
      panel.backgroundColor = .clear
      panel.hasShadow = true
      panel.isFloatingPanel = true
      panel.level = .floating
      panel.hidesOnDeactivate = false
      panel.isReleasedWhenClosed = false
      panel.becomesKeyOnlyIfNeeded = true
      panel.isMovableByWindowBackground = true
      panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
      window = panel
      render(initial: true)
      panel.orderFrontRegardless()
      let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.updateElapsed() }
      RunLoop.main.add(timer, forMode: .common)
      self.timer = timer
    } else {
      render()
    }
  }

  private func closePanel() {
    timer?.invalidate()
    timer = nil
    window?.orderOut(nil)
    window?.close()
    window = nil
    elapsedLabel = nil
    pending.removeAll()
    expanded = false
    feedback = nil
    state = [:]
  }

  private var microphoneTitle: String {
    let level = min(10, max(0, state["mic_level"] as? Int ?? 0))
    return "接收对端麦克风  " + String(level * 10) + "%"
  }

  private func render(initial: Bool = false) {
    guard let panel = window else { return }
    let controls = state["controls"] as? [String: [String: Bool]] ?? [:]
    let hasMic = controls["mic"] != nil
    let activity = state["tool_activity"] as? String ?? ""
    let extra = (hasMic ? 32 : 0) + (activity.isEmpty ? 0 : 22)
    micLabel = nil
    let rows = Self.rows + (hasMic ? [("mic", microphoneTitle)] : [])
    let size = expanded ? NSSize(width: 296, height: 318 + extra) : NSSize(width: 216, height: 40)
    let desktop = (initial ? owner?.screen : panel.screen)?.visibleFrame ?? NSScreen.main?.visibleFrame ?? panel.frame
    let corner = initial ? NSPoint(x: desktop.maxX - 18, y: desktop.maxY - 18) :
      NSPoint(x: panel.frame.maxX, y: panel.frame.maxY)
    let x = max(desktop.minX, min(desktop.maxX - size.width, corner.x - size.width))
    let y = max(desktop.minY, min(desktop.maxY - size.height, corner.y - size.height))
    let frame = NSRect(origin: NSPoint(x: x, y: y), size: size)
    if panel.frame != frame { panel.setFrame(frame, display: true) }
    let card = PanelSurface(frame: NSRect(origin: .zero, size: size))
    card.material = .hudWindow
    card.blendingMode = .behindWindow
    card.appearance = NSAppearance(named: .darkAqua)
    card.state = .active
    card.wantsLayer = true
    card.layer?.cornerRadius = expanded ? 18 : 20
    card.layer?.cornerCurve = .continuous
    card.layer?.masksToBounds = true
    card.layer?.borderWidth = 0.75
    card.layer?.borderColor = NSColor.white.withAlphaComponent(0.20).cgColor
    let tint = PanelTint(frame: card.bounds)
    tint.wantsLayer = true
    tint.layer?.backgroundColor = NSColor(srgbRed: 0.09, green: 0.11, blue: 0.15, alpha: 0.65).cgColor
    card.addSubview(tint)
    panel.contentView = card
    let peer = (state["peer_name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "远程设备"
    let ready = state["ready"] as? Bool == true
    let dot = NSView(frame: NSRect(x: 15, y: expanded ? 27 : 16, width: 8, height: 8))
    dot.wantsLayer = true
    dot.layer?.cornerRadius = 4
    dot.layer?.backgroundColor = (ready ? NSColor.systemGreen : NSColor.systemOrange).cgColor
    if !expanded && ready && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
      let pulse = CABasicAnimation(keyPath: "opacity")
      pulse.fromValue = 1
      pulse.toValue = 0.55
      pulse.duration = 1.4
      pulse.autoreverses = true
      pulse.repeatCount = .infinity
      dot.layer?.add(pulse, forKey: "visiting")
    }
    card.addSubview(dot)
    elapsedLabel = nil
    let expandButton = NSButton(title: "", target: self, action: #selector(togglePanel))
    expandButton.isBordered = false
    expandButton.image = NSImage(systemSymbolName: expanded ? "chevron.up" : "chevron.down",
                                 accessibilityDescription: nil)
    expandButton.contentTintColor = .white
    expandButton.toolTip = expanded ? "收起来访控制" : "展开来访控制"
    expandButton.setAccessibilityLabel(expandButton.toolTip)
    if expanded {
      label(peer, at: NSRect(x: 34, y: 12, width: 152, height: 21), font: .systemFont(ofSize: 16, weight: .semibold), on: card)
      elapsedLabel = label("", at: NSRect(x: 34, y: 35, width: 228, height: 16),
                           font: .monospacedDigitSystemFont(ofSize: 11, weight: .medium), secondary: true, on: card)
      updateElapsed()
      expandButton.frame = NSRect(x: 251, y: 15, width: 30, height: 28)
      for (i, item) in rows.enumerated() {
        let (key, name) = item
        let top = 65 + i * 32
        if i == 3 { divider(y: top - 4, on: card) }
        let available = controls[key]?["available"] == true
        let title = label(name, at: NSRect(x: 19, y: top + 4, width: 202, height: 19),
                          font: .systemFont(ofSize: 13, weight: .medium), secondary: !available, on: card)
        if key == "mic" { micLabel = title }
        let control = NSSwitch(frame: NSRect(x: 238, y: top, width: 39, height: 25))
        control.identifier = NSUserInterfaceItemIdentifier(key)
        control.setAccessibilityLabel(name)
        control.controlSize = .small
        control.state = controls[key]?["enabled"] == true ? .on : .off
        control.isEnabled = available && !pending.contains(key)
        control.target = self
        control.action = #selector(switchChanged(_:))
        if !available { title.toolTip = "当前设备或本次授权暂不支持"; control.toolTip = title.toolTip }
        card.addSubview(control)
      }
      if !activity.isEmpty {
        label(activity, at: NSRect(x: 19, y: 261 + (hasMic ? 32 : 0), width: 240, height: 18),
              font: .systemFont(ofSize: 12, weight: .medium), secondary: true, on: card)
      }
      divider(y: 264 + extra, on: card)
      let footer = label(feedback ?? "仅对本次连接生效", at: NSRect(x: 19, y: 282 + extra, width: 185, height: 17),
                         font: .systemFont(ofSize: 11), secondary: true, on: card)
      footer.toolTip = feedback
    } else {
      label(peer, at: NSRect(x: 31, y: 4, width: 104, height: 17),
            font: .systemFont(ofSize: 12, weight: .semibold), on: card)
      label(ready ? (activity.isEmpty ? "正在远程访问" : activity) : "正在连接", at: NSRect(x: 31, y: 21, width: 104, height: 15),
            font: .systemFont(ofSize: 10), secondary: true, on: card)
      expandButton.frame = NSRect(x: 134, y: 7, width: 27, height: 26)
    }
    card.addSubview(expandButton)
    let end = NSButton(title: "断开", target: self, action: #selector(disconnect))
    end.isBordered = false
    end.wantsLayer = true
    end.layer?.cornerRadius = expanded ? 9 : 10
    end.layer?.backgroundColor = NSColor(srgbRed: 0.81, green: 0.21, blue: 0.29, alpha: 1).cgColor
    end.attributedTitle = NSAttributedString(string: "断开", attributes: [
      .font: NSFont.systemFont(ofSize: expanded ? 13 : 11, weight: .semibold),
      .foregroundColor: NSColor.white,
    ])
    end.controlSize = expanded ? .regular : .small
    end.frame = expanded ? NSRect(x: 216, y: 273 + extra, width: 65, height: 30) : NSRect(x: 161, y: 7, width: 46, height: 26)
    end.contentTintColor = .white
    end.setAccessibilityLabel("断开远程连接")
    end.isEnabled = !pending.contains("disconnect")
    card.addSubview(end)
    panel.invalidateShadow()
  }

  @discardableResult private func label(_ text: String, at frame: NSRect, font: NSFont,
                                        secondary: Bool = false, on view: NSView) -> NSTextField {
    let field = NSTextField(labelWithString: text)
    field.frame = frame
    field.font = font
    field.textColor = NSColor.white.withAlphaComponent(secondary ? 0.68 : 0.97)
    field.lineBreakMode = .byTruncatingTail
    field.cell?.usesSingleLineMode = true
    field.toolTip = text
    view.addSubview(field)
    return field
  }

  private func divider(y: Int, on card: NSView) {
    let line = NSBox(frame: NSRect(x: 18, y: y, width: 260, height: 1))
    line.boxType = .separator
    card.addSubview(line)
  }

  private func updateElapsed() {
    let start = (state["started_at_ms"] as? NSNumber)?.doubleValue ?? Date().timeIntervalSince1970 * 1000
    let secs = max(0, Int(Date().timeIntervalSince1970 - start / 1000))
    let elapsed = secs >= 3600 ? String(format: "%d:%02d:%02d", secs / 3600, secs / 60 % 60, secs % 60) :
      String(format: "%02d:%02d", secs / 60, secs % 60)
    let path = state["path"] as? String ?? ""
    elapsedLabel?.stringValue = [path.isEmpty ? "连接中" : path, elapsed].joined(separator: "   ·   ")
  }

  @objc private func togglePanel() { expanded.toggle(); render() }
  @objc private func disconnect() { send(action: "disconnect", enabled: nil) }
  @objc private func switchChanged(_ sender: NSSwitch) {
    guard let key = sender.identifier?.rawValue else { return }
    send(action: key, enabled: sender.state == .on)
  }

  private func send(action: String, enabled: Bool?) {
    guard let sid = state["sid"], let epoch = state["generation"], !pending.contains(action) else { return }
    if action != "disconnect" {
      let controls = state["controls"] as? [String: [String: Bool]]
      guard controls?[action]?["available"] == true else { return }
    }
    var args: [String: Any] = ["sid": sid, "generation": epoch, "action": action]
    if let enabled { args["enabled"] = enabled }
    pending.insert(action)
    feedback = nil
    render()
    channel.invokeMethod("action", arguments: args) { [weak self] result in
      guard let self, self.matches(args) else { return }
      self.pending.remove(action)
      let response = result as? [String: Any]
      guard response?["ok"] as? Bool == true else {
        self.feedback = response?["error"] as? String ?? "操作未完成，请重试"
        self.render()
        return
      }
      if let confirmed = response?["state"] as? [String: Any], self.matches(confirmed) {
        self.update(confirmed)
      } else {
        self.render()
      }
    }
  }

  deinit { timer?.invalidate() }
}

private final class PanelTint: NSView {
  override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private final class PanelSurface: NSVisualEffectView {
  override var isFlipped: Bool { true }
  override var mouseDownCanMoveWindow: Bool { true }
}

/// rd-screen-helper marks events posted on the remote user's behalf. Keep the
/// application's consent and permission controls operable only from local input.
extension NSEvent {
  var fromRemoteDesktopInput: Bool {
    cgEvent?.getIntegerValueField(.eventSourceUserData) == 0x5244494e
  }
}

private final class LocalControlPanel: NSPanel {
  override func sendEvent(_ event: NSEvent) {
    if !event.fromRemoteDesktopInput { super.sendEvent(event) }
  }
}
