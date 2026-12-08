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
    #expect(NSApp.delegate?.applicationShouldTerminateAfterLastWindowClosed?(NSApp) == false)
    _ = NSApp.delegate?.applicationShouldHandleReopen?(NSApp, hasVisibleWindows: false)
    #expect(window.isVisible)
  }

  @Test @MainActor
  func disablesCloseToTrayAllowsTerminationAfterLastWindowClosed() throws {
    let defaults = UserDefaults.standard
    let domain = UserDefaults.argumentDomain
    let previous = defaults.volatileDomain(forName: domain)
    var forced = previous
    forced["KiteclefCloseToTray"] = false
    defaults.setVolatileDomain(forced, forName: domain)
    defer { defaults.setVolatileDomain(previous, forName: domain) }

    #expect(NSApp.delegate?.applicationShouldTerminateAfterLastWindowClosed?(NSApp) == true)
  }
}

private final class CloseObserver: NSObject {
  var received = false
  @objc func willClose(_ notification: Notification) { received = true }
}

struct RemoteCanvasLayoutTests {
  @Test func fitsLargeRetinaUltrawideAndPortraitDisplays() {
    for visible in [CGRect(x: 0, y: 44, width: 2560, height: 1380),
                    CGRect(x: -1440, y: 160, width: 1440, height: 836)] {
      for aspect in [16.0 / 9.0, 21.0 / 9.0, 9.0 / 16.0, 1.0] {
        let f = RemoteCanvasLayout.frame(in: visible, chrome: CGSize(width: 0, height: 28), aspect: aspect)
        #expect(visible.contains(f))
        #expect(abs(f.midX - visible.midX) <= 1 && abs(f.midY - visible.midY) <= 1)
        #expect(abs(f.width / (f.height - 28) - aspect) < 0.01)
        #expect(f.width >= visible.width * 0.94 - 1 || f.height >= visible.height * 0.94 - 1)
      }
    }
  }
}
