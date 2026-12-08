import Cocoa
import FlutterMacOS

final class TrayController: NSObject {
  private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
  private let channel: FlutterMethodChannel
  private weak var window: NSWindow?
  private let status = NSMenuItem(title: "筝序 · 离线", action: nil, keyEquivalent: "")
  private let incoming = NSMenuItem(title: "允许本机被控", action: #selector(toggleIncoming), keyEquivalent: "")
  private let defaults = UserDefaults.standard
  private let preference = "KiteclefCloseToTray"

  var hidesOnClose: Bool { item.isVisible && defaults.bool(forKey: preference) }

  init(window: NSWindow, messenger: FlutterBinaryMessenger) {
    self.window = window
    channel = FlutterMethodChannel(name: "dev.remotedesktop/tray", binaryMessenger: messenger)
    super.init()
    defaults.register(defaults: [preference: true])
    item.button?.image = Self.mark()
    item.button?.toolTip = "筝序 · Kiteclef"
    let menu = NSMenu()
    menu.autoenablesItems = false
    status.isEnabled = false
    incoming.isEnabled = false
    menu.addItem(status)
    menu.addItem(.separator())
    menu.addItem(withTitle: "显示主窗口", action: #selector(show), keyEquivalent: "").target = self
    incoming.target = self
    menu.addItem(incoming)
    menu.addItem(withTitle: "检查更新…", action: #selector(checkUpdates), keyEquivalent: "").target = self
    menu.addItem(.separator())
    menu.addItem(withTitle: "退出筝序", action: #selector(quit), keyEquivalent: "").target = self
    item.menu = menu
    channel.setMethodCallHandler { [weak self] call, reply in
      guard let self else { reply(FlutterMethodNotImplemented); return }
      switch call.method {
      case "getCloseToTray": reply(self.defaults.bool(forKey: self.preference))
      case "setCloseToTray":
        guard let value = call.arguments as? Bool else {
          reply(FlutterError(code: "ARGUMENT", message: nil, details: nil)); return
        }
        self.defaults.set(value, forKey: self.preference)
        reply(value)
      case "sync":
        let state = call.arguments as? [String: Bool] ?? [:]
        let allowed = state["incoming"] == true
        self.incoming.state = allowed ? .on : .off
        self.incoming.isEnabled = state["canToggle"] == true
        self.status.title = state["online"] != true ? "筝序 · 离线" :
          (allowed ? "筝序 · 在线（允许被控）" : "筝序 · 仅主控")
        reply(nil)
      case "openHttps":
        guard let text = call.arguments as? String, let url = URL(string: text),
              url.scheme == "https", url.host?.isEmpty == false, url.user == nil, url.password == nil,
              NSWorkspace.shared.open(url) else {
          reply(FlutterError(code: "OPEN", message: "无法打开更新链接", details: nil)); return
        }
        reply(nil)
      default: reply(FlutterMethodNotImplemented)
      }
    }
  }

  private static func mark() -> NSImage {
    let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { _ in
      let path = NSBezierPath()
      path.lineWidth = 1.45
      path.lineJoinStyle = .round
      path.lineCapStyle = .round
      path.move(to: NSPoint(x: 2, y: 11))
      path.line(to: NSPoint(x: 15.5, y: 16))
      path.line(to: NSPoint(x: 12, y: 5.5))
      path.line(to: NSPoint(x: 7.5, y: 8))
      path.close()
      path.move(to: NSPoint(x: 15.5, y: 16))
      path.line(to: NSPoint(x: 7.5, y: 8))
      path.curve(to: NSPoint(x: 4, y: 2), controlPoint1: NSPoint(x: 4, y: 5),
                 controlPoint2: NSPoint(x: 8, y: 2))
      NSColor.black.setStroke()
      path.stroke()
      return true
    }
    image.isTemplate = true
    return image
  }

  @objc private func show() {
    window?.deminiaturize(nil)
    NSApp.activate(ignoringOtherApps: true)
    window?.makeKeyAndOrderFront(nil)
  }
  @objc private func toggleIncoming() { show(); channel.invokeMethod("toggleIncoming", arguments: nil) }
  @objc private func checkUpdates() { show(); channel.invokeMethod("checkUpdates", arguments: nil) }
  @objc private func quit() {
    AppDelegate.isTerminating = true
    NSApp.terminate(nil)
  }

  deinit {
    channel.setMethodCallHandler(nil)
    NSStatusBar.system.removeStatusItem(item)
  }
}
