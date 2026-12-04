import Cocoa
import FlutterMacOS

@main
enum RunnerMain {
  @MainActor static func main() {
    let arguments = CommandLine.arguments
    if arguments.count == 6 && arguments[1] == "--finish-bundle-update" {
      do {
        try MacUpdateInstaller.finishRelaunch(target: URL(fileURLWithPath: arguments[2]), version: arguments[3], oldID: arguments[4], newID: arguments[5])
      } catch { exit(EXIT_FAILURE) }
      return
    }
    if arguments.dropFirst().contains("--permission-status") {
      do {
        let json = try JSONSerialization.data(
          withJSONObject: HostPermissions.status(), options: .sortedKeys)
        try FileHandle.standardOutput.write(contentsOf: json + Data([0x0a]))
      } catch {
        exit(EXIT_FAILURE)
      }
      return
    }
    _ = NSApplicationMain(CommandLine.argc, CommandLine.unsafeArgv)
  }
}

class AppDelegate: FlutterAppDelegate {
  override func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
    if let window = sender.windows.first(where: { $0 is MainFlutterWindow }) {
      window.deminiaturize(nil)
      window.makeKeyAndOrderFront(nil)
    }
    return true
  }

  override func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    return true
  }

  override func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
    return true
  }
}
