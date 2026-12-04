import Cocoa
import FlutterMacOS
import Security

private struct UpdateFailure: LocalizedError {
  let errorDescription: String?
  init(_ message: String) { errorDescription = message }
}

// Only the download completion and signature checks run off the main thread.
// The Flutter-facing state (including the staged update) belongs to the main thread.
final class AppUpdater: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
  private let channel: FlutterMethodChannel
  private let fm = FileManager.default
  private var staged: (folder: URL, version: String)?
  private var busy = false
  private var requestedVersion = ""
  private var completion: FlutterResult?
  private var exitPipe: Pipe?
  private var lastProgress = Date.distantPast

  private lazy var session: URLSession = {
    let cfg = URLSessionConfiguration.ephemeral
    cfg.timeoutIntervalForRequest = 30
    cfg.timeoutIntervalForResource = 900
    cfg.httpCookieStorage = nil
    cfg.urlCredentialStorage = nil
    return URLSession(configuration: cfg, delegate: self, delegateQueue: .main)
  }()

  init(messenger: FlutterBinaryMessenger) {
    channel = FlutterMethodChannel(name: "dev.remotedesktop/updater", binaryMessenger: messenger)
    super.init()
    channel.setMethodCallHandler { [weak self] call, reply in
      guard let self else { reply(FlutterMethodNotImplemented); return }
      do {
        let args = call.arguments as? [String: Any]
        let raw = args?["version"] as? String ?? ""
        let version = raw.hasPrefix("v") ? String(raw.dropFirst()) : raw
        switch call.method {
        case "prepare":
          guard !self.busy else { throw UpdateFailure("更新正在进行中。") }
          guard version.range(of: #"^[0-9]+\.[0-9]+\.[0-9]+\z"#, options: .regularExpression) != nil,
                let current = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String,
                version.compare(current, options: .numeric) == .orderedDescending else {
            throw UpdateFailure("只能安装比当前版本更新的正式版。")
          }
          let official = "https://github.com/zmnsQ/kiteclef/releases/download/v\(version)/Kiteclef-\(version)-macos-universal.dmg"
          guard args?["url"] as? String == official, let url = URL(string: official) else {
            throw UpdateFailure("此下载地址不属于官方 macOS Universal 发行包。")
          }
          try MacUpdateInstaller.checkDestination(Bundle.main.bundleURL)
          if self.staged?.version == version { reply(true); return }
          if let previous = self.staged { try self.fm.removeItem(at: previous.folder); self.staged = nil }
          self.busy = true
          self.completion = reply
          self.requestedVersion = version
          self.lastProgress = .distantPast
          self.session.downloadTask(with: url).resume()
        case "install":
          guard !self.busy, let staged = self.staged, staged.version == version else {
            throw UpdateFailure("请先下载并验证新版安装包。")
          }
          self.busy = true
          DispatchQueue.global(qos: .userInitiated).async {
            do {
              let lifetime = try MacUpdateInstaller.activate(staged.folder, version: version)
              DispatchQueue.main.async {
                self.staged = nil
                self.exitPipe = lifetime
                reply(true)
                NSApp.terminate(nil)
              }
            } catch {
              DispatchQueue.main.async { self.busy = false; reply(Self.error(error)) }
            }
          }
        default: reply(FlutterMethodNotImplemented)
        }
      } catch { reply(Self.error(error)) }
    }
  }

  private static func error(_ e: Error) -> FlutterError {
    FlutterError(code: "MACOS_UPDATE", message: e.localizedDescription, details: nil)
  }

  func urlSession(_ session: URLSession, task: URLSessionTask,
                  willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                  completionHandler: @escaping (URLRequest?) -> Void) {
    let url = request.url
    let hosts = ["github.com", "release-assets.githubusercontent.com", "objects.githubusercontent.com"]
    completionHandler(url?.scheme == "https" && hosts.contains(url?.host ?? "") &&
                      url?.user == nil && url?.password == nil && (url?.port ?? 443) == 443 ? request : nil)
  }

  func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                  didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                  totalBytesExpectedToWrite: Int64) {
    if max(totalBytesWritten,totalBytesExpectedToWrite) > 1024 * 1024 * 1024 { downloadTask.cancel(); return }
    guard Date().timeIntervalSince(lastProgress) > 0.15 || totalBytesWritten == totalBytesExpectedToWrite else { return }
    lastProgress = Date()
    channel.invokeMethod("progress", arguments: ["received":totalBytesWritten,"total":totalBytesExpectedToWrite])
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    if let error { finish(.failure(error)) }
  }

  func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
    do {
      guard (downloadTask.response as? HTTPURLResponse)?.statusCode == 200 else {
        throw UpdateFailure("下载服务器未返回安装包。")
      }
      let folder = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask,
                              appropriateFor: Bundle.main.bundleURL, create: true)
      let image = folder.appendingPathComponent("download.dmg")
      let version = requestedVersion
      do {
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        try fm.moveItem(at: location, to: image)
      } catch {
        try? fm.removeItem(at: folder)
        throw error
      }
      DispatchQueue.global(qos: .userInitiated).async {
        do {
          try MacUpdateInstaller.stage(folder, image: image, version: version)
          DispatchQueue.main.async { self.finish(.success((folder,version))) }
        } catch {
          try? self.fm.removeItem(at: folder)
          DispatchQueue.main.async { self.finish(.failure(error)) }
        }
      }
    } catch { finish(.failure(error)) }
  }

  private func finish(_ result: Result<(URL,String), Error>) {
    guard let reply = completion else { return }
    completion = nil
    busy = false
    switch result {
    case .success(let pair): staged = pair; reply(true)
    case .failure(let e): reply(Self.error(e))
    }
  }

}

// This code also runs in the previous, signed application as a short-lived relaunch helper.
enum MacUpdateInstaller {
  private static let fm = FileManager.default
  static func checkDestination(_ installed: URL) throws {
    let bundle = installed.standardizedFileURL
    let parent = bundle.deletingLastPathComponent()
    let dirs = fm.urls(for: .applicationDirectory, in: [.userDomainMask,.localDomainMask])
    guard dirs.contains(where: { $0.standardizedFileURL.path == parent.path }),
          fm.isWritableFile(atPath: parent.path),
          bundle.resolvingSymlinksInPath().path == bundle.path else {
      throw UpdateFailure("请先将筝序移至可写的「应用程序」文件夹，再使用应用内更新。")
    }
  }

  static func stage(_ folder: URL, image: URL, version: String) throws {
    // macOS protects TemporaryItems from mounted-volume traversal. Stage the app
    // there for an atomic swap, but mount the image in a separate private directory.
    let mount = fm.temporaryDirectory.appendingPathComponent("KiteclefVolume-" + UUID().uuidString)
    try fm.createDirectory(at: mount, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    var attached = false
    defer {
      if attached { try? run("/usr/bin/hdiutil", ["detach", mount.path]) }
      // rmdir never unlinks a mounted/nonempty tree.
      _ = rmdir(mount.path)
    }
    try run("/usr/bin/hdiutil", ["attach","-readonly","-nobrowse","-noautoopen","-mountpoint",mount.path,image.path])
    attached = true
    let apps = try fm.contentsOfDirectory(at: mount, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
      .filter { $0.pathExtension.lowercased() == "app" }
    guard apps.count == 1, try apps[0].resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false else {
      throw UpdateFailure("安装映像中缺少唯一的筝序应用。")
    }
    let candidate = folder.appendingPathComponent("Update.app")
    try run("/usr/bin/ditto", [apps[0].path, candidate.path])
    try verify(candidate, version: version)
    try run("/usr/bin/hdiutil", ["detach", mount.path])
    attached = false
    try fm.removeItem(at: image)
  }

  private static func verify(_ bundle: URL, version: String) throws {
    let signer = try signingRequirement()
    try run("/usr/bin/codesign", ["--verify","--deep","--strict","--all-architectures","-R=\(signer)",bundle.path])
    let plist = try Data(contentsOf: bundle.appendingPathComponent("Contents/Info.plist"))
    guard let info = try PropertyListSerialization.propertyList(from: plist, format: nil) as? [String:Any],
          info["CFBundleIdentifier"] as? String == Bundle.main.bundleIdentifier,
          info["CFBundleShortVersionString"] as? String == version else {
      throw UpdateFailure("安装包标识或版本与本次更新不符。")
    }
  }

  private static func signingRequirement() throws -> String {
    var running: SecCode?
    var staticCode: SecStaticCode?
    var dr: SecRequirement?
    var requirement: CFString?
    guard SecCodeCopySelf([], &running) == errSecSuccess, let running,
          SecCodeCopyStaticCode(running, [], &staticCode) == errSecSuccess, let staticCode,
          SecCodeCopyDesignatedRequirement(staticCode, [], &dr) == errSecSuccess, let dr,
          SecRequirementCopyString(dr, [], &requirement) == errSecSuccess, let requirement else {
      throw UpdateFailure("无法读取当前筝序的签名身份。")
    }
    // Match the running app's designated requirement (also used by TCC), plus the
    // official Apple signing team. An ad-hoc signature can never pass this check.
    return  "(\(requirement)) and anchor apple generic and certificate leaf[subject.OU] = \"2XDHCK33UG\""
  }

  private static func bundleIdentity(_ url: URL) throws -> String {
    var file = stat()
    guard lstat(url.path, &file) == 0, file.st_mode & S_IFMT == S_IFDIR else {
      throw UpdateFailure("更新目录已发生变化。")
    }
    return "\(file.st_dev):\(file.st_ino)"
  }

  private static func checkParent(_ target: URL, _ backup: URL) throws {
    // Only the live, same-signed GUI process can delegate this swap. An additional
    // invocation of the command line helper by a shell must never restore anything.
    let pid = getppid()
    let attrs = [kSecGuestAttributePid as String: NSNumber(value: pid)] as CFDictionary
    let expression = try signingRequirement() as CFString
    var parent: SecCode?
    var onDisk: SecStaticCode?
    var url: CFURL?
    var req: SecRequirement?
    guard pid > 1, SecCodeCopyGuestWithAttributes(nil, attrs, [], &parent) == errSecSuccess,
          let parent, SecRequirementCreateWithString(expression, [], &req) == errSecSuccess, let req,
          SecCodeCheckValidity(parent, [], req) == errSecSuccess,
          SecCodeCopyStaticCode(parent, [], &onDisk) == errSecSuccess, let onDisk,
          SecCodeCopyPath(onDisk, [], &url) == errSecSuccess, let url else {
      throw UpdateFailure("更新操作未由已验证的筝序应用发起。")
    }
    let origin = (url as URL).standardizedFileURL.resolvingSymlinksInPath().path
    guard [target, backup].contains(where: {
      origin == $0.standardizedFileURL.resolvingSymlinksInPath().path
    }) else { throw UpdateFailure("更新请求的应用路径不匹配。") }
  }

  private static func run(_ tool: String, _ args: [String]) throws {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: tool)
    p.arguments = args
    p.standardInput = FileHandle.nullDevice
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    try p.run()
    p.waitUntilExit()
    guard p.terminationStatus == 0 else {
      throw UpdateFailure(tool.hasSuffix("codesign") ? "安装包签名与当前筝序不符，更新已停止。" : "无法处理安装包（\(p.executableURL!.lastPathComponent)，\(p.terminationStatus)）。")
    }
  }

  static func activate(_ folder: URL, version: String) throws -> Pipe {
    let target = Bundle.main.bundleURL
    try checkDestination(target)
    let fd = open(target.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
    guard fd >= 0 else { throw UpdateFailure("无法读取已安装的筝序应用。") }
    defer { close(fd) }
    guard flock(fd, LOCK_EX | LOCK_NB) == 0,
          let oldVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String,
          version.compare(oldVersion, options: .numeric) == .orderedDescending else {
      throw UpdateFailure("另一份筝序正在更新，或当前版本已变更。")
    }
    try verify(target, version: oldVersion)
    let candidate = folder.appendingPathComponent("Update.app")
    try verify(candidate, version: version)
    let oldID = try bundleIdentity(target)
    let newID = try bundleIdentity(candidate)
    guard renamex_np(candidate.path, target.path, UInt32(RENAME_SWAP)) == 0 else {
      throw UpdateFailure("系统未允许替换筝序。请检查应用程序文件夹的写入权限。")
    }

    // Run the old, trusted binary from the swapped-out bundle. Waiting for EOF
    // allows the main process to finish shutting down its nodes before relaunch.
    let pipe = Pipe()
    let p = Process()
    guard let executable = Bundle.main.executableURL?.lastPathComponent else {
      _ = renamex_np(candidate.path, target.path, UInt32(RENAME_SWAP))
      throw UpdateFailure("无法找到筝序的启动程序。")
    }
    p.executableURL = candidate.appendingPathComponent("Contents/MacOS").appendingPathComponent(executable)
    let ready = Pipe()
    p.arguments = ["--finish-bundle-update", target.path, version, oldID, newID]
    p.standardInput = pipe
    p.standardOutput = ready
    p.standardError = FileHandle.nullDevice
    do {
      try p.run()
      var event = pollfd(fd: ready.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
      guard poll(&event, 1, 15000) > 0,
            ready.fileHandleForReading.readData(ofLength: 1) == Data([1]) else {
        throw UpdateFailure("新版启动程序未确认更新交接。")
      }
      return pipe
    } catch {
      if p.isRunning { p.terminate() }
      guard try bundleIdentity(target) == newID, try bundleIdentity(candidate) == oldID,
            renamex_np(candidate.path, target.path, UInt32(RENAME_SWAP)) == 0 else {
        throw UpdateFailure("启动失败，请从 \(folder.path) 取回原应用。")
      }
      throw error
    }
  }

  private static func launchMarker(_ nonce: UUID) -> URL {
    fm.temporaryDirectory.appendingPathComponent("KiteclefUpdateReady-" + nonce.uuidString)
  }

  static func acknowledgeRelaunch() {
    let args = CommandLine.arguments
    guard let flag = args.firstIndex(of: "--update-ready"), flag + 1 < args.count,
          let nonce = UUID(uuidString: args[flag + 1]) else { return }
    let fd = open(launchMarker(nonce).path, O_CREAT | O_EXCL | O_NOFOLLOW | O_WRONLY, 0o600)
    if fd >= 0 { close(fd) }
  }

  static func finishRelaunch(target: URL, version: String, oldID: String, newID: String) throws {
    let backup = Bundle.main.bundleURL
    let folder = backup.deletingLastPathComponent()
    guard backup.lastPathComponent == "Update.app",
          folder.lastPathComponent.hasPrefix("NSIRD_"),
          target.standardizedFileURL.path != backup.standardizedFileURL.path,
          let oldVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String,
          version.compare(oldVersion, options: .numeric) == .orderedDescending else {
      throw UpdateFailure("无效的更新恢复位置。")
    }
    try checkDestination(target)
    try checkParent(target, backup)
    guard try bundleIdentity(backup) == oldID, try bundleIdentity(target) == newID else {
      throw UpdateFailure("更新交接与已交换的应用不匹配。")
    }
    try verify(target, version: version)
    try FileHandle.standardOutput.write(contentsOf: Data([1]))
    // The parent closes this pipe only when the GUI has finished quitting.
    while !FileHandle.standardInput.readData(ofLength: 64).isEmpty {}
    guard try bundleIdentity(backup) == oldID, try bundleIdentity(target) == newID else {
      throw UpdateFailure("更新交接时应用已变更。")
    }
    try verify(target, version: version)
    do {
      let nonce = UUID()
      let marker = launchMarker(nonce)
      defer { try? fm.removeItem(at: marker) }
      try run("/usr/bin/open", ["-n", target.path, "--args", "--update-ready", nonce.uuidString])
      let deadline = ProcessInfo.processInfo.systemUptime + 60
      while !fm.fileExists(atPath: marker.path) {
        guard ProcessInfo.processInfo.systemUptime < deadline else {
          throw UpdateFailure("新版本未能启动。")
        }
        Thread.sleep(forTimeInterval: 0.2)
      }
    } catch {
      // Fail closed if another process changed the target since the attempted launch.
      try verify(target, version: version)
      try verify(backup, version: oldVersion)
      guard try bundleIdentity(backup) == oldID, try bundleIdentity(target) == newID,
            renamex_np(backup.path, target.path, UInt32(RENAME_SWAP)) == 0 else {
        throw UpdateFailure("无法还原版本；原应用保存在 \(backup.path)。")
      }
      try run("/usr/bin/open", ["-n", target.path])
      return
    }
    try? fm.removeItem(at: backup)
    _ = rmdir(folder.path)
  }
}
