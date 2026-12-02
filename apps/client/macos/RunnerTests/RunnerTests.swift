import Cocoa
import Testing

struct RunnerTests {
  @Test @MainActor
  func closeButtonHidesMainWindowAndDockReopensIt() throws {
    let window = try #require(NSApp.windows.first { NSStringFromClass(type(of: $0)).hasSuffix(".MainFlutterWindow") })
    let defaults = UserDefaults.standard
    let domain = UserDefaults.argumentDomain
    let previous = defaults.volatileDomain(forName: domain)
    var forced = previous
    forced["KiteclefCloseToTray"] = true
    defaults.setVolatileDomain(forced, forName: domain)
    defer { defaults.setVolatileDomain(previous, forName: domain) }

    window.makeKeyAndOrderFront(nil)
    let closed = CloseObserver()
    NotificationCenter.default.addObserver(closed, selector: #selector(CloseObserver.willClose),
      name: NSWindow.willCloseNotification, object: window)
    defer { NotificationCenter.default.removeObserver(closed) }
    let button = try #require(window.standardWindowButton(.closeButton))
    button.performClick(nil)
    #expect(!window.isVisible)
    #expect(!closed.received)
    _ = NSApp.delegate?.applicationShouldHandleReopen?(NSApp, hasVisibleWindows: false)
    #expect(window.isVisible)
  }
}

private final class CloseObserver: NSObject {
  var received = false
  @objc func willClose(_ notification: Notification) { received = true }
}
