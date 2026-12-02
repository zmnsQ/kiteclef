import AVFoundation
import CoreHaptics
#if targetEnvironment(simulator)
import CryptoKit
#endif
import Flutter
import GameController
import Security
import UIKit
import UniformTypeIdentifiers

struct NativeFailure: LocalizedError {
  let errorDescription: String?
  init(_ message: String) { errorDescription = message }
}

final class NativeBridge: NSObject, UIDocumentPickerDelegate {
  let registrar: FlutterPluginRegistrar
  private var video: MobileVideo?
  private var audio = MobileAudio()
  private var exporting = false
  private var pickResult: FlutterResult?
  private let gamepads = GamepadEvents()
  private let share = MobileShare()
  private let ioQueue = DispatchQueue(label: "rd.mobile.files")

  init(registrar: FlutterPluginRegistrar) {
    self.registrar = registrar
    super.init()
    FlutterMethodChannel(name: "rd.mobile/native", binaryMessenger: registrar.messenger())
      .setMethodCallHandler { [weak self] call, result in
        self?.handle(call, result: result)
      }
    FlutterEventChannel(name: "rd.mobile/gamepads", binaryMessenger: registrar.messenger())
      .setStreamHandler(gamepads)
    FlutterEventChannel(name: "rd.mobile/screen", binaryMessenger: registrar.messenger())
      .setStreamHandler(share)
  }

  private var documents: URL {
    FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
  }

  private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any] ?? [:]
    do {
      switch call.method {
      case "readSecret", "writeSecret", "deleteSecret":
        guard let key = args["key"] as? String, !key.isEmpty, key.utf8.count <= 1024 else {
          throw NativeFailure("无效的存储键")
        }
        result(try Self.secret(call.method, key, args["value"] as? String))
      case "documentsPath": result(documents.path)
      case "pickFile", "exportFile":
        guard pickResult == nil, let controller = registrar.viewController,
          controller.view.window != nil, controller.presentedViewController == nil else {
          throw NativeFailure("文件选择器当前不可用")
        }
        let picker: UIDocumentPickerViewController
        exporting = call.method == "exportFile"
        if exporting {
          guard let path = args["path"] as? String else { throw NativeFailure("文件路径无效") }
          let url = URL(fileURLWithPath: path).resolvingSymlinksInPath()
          let base = documents.resolvingSymlinksInPath().path + "/"
          guard url.path.hasPrefix(base), try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true
            else { throw NativeFailure("文件不在应用文稿中") }
          picker = UIDocumentPickerViewController(forExporting: [url], asCopy: true)
        } else {
          picker = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: true)
        }
        picker.allowsMultipleSelection = false
        picker.delegate = self
        pickResult = result
        controller.present(picker, animated: true)
      case "requestMicrophone":
        AVAudioSession.sharedInstance().requestRecordPermission { granted in
          DispatchQueue.main.async { result(granted) }
        }
      case "peripherals": result(gamepads.devices())
      case "rumbleGamepad": result(try gamepads.rumble(args))
      case "openVideo":
        video?.close()
        let texture = MobileVideo(registry: registrar.textures())
        video = texture
        result(texture.id)
      case "closeVideo":
        if video?.id == (args["textureId"] as? NSNumber)?.int64Value {
          video?.close()
          video = nil
        }
        result(nil)
      case "pushH264":
        guard let video, video.id == (args["textureId"] as? NSNumber)?.int64Value,
           let data = args["bytes"] as? FlutterStandardTypedData,
           let pts = args["ptsUs"] as? NSNumber else { throw NativeFailure("解码器未打开") }
        video.push(data.data, pts: pts.int64Value, result: result)
      case "playPcm":
        guard let data = args["bytes"] as? FlutterStandardTypedData,
              let channels = args["channels"] as? Int else { throw NativeFailure("无效音频") }
        result(try audio.play(data.data, channels))
      case "stopAudio": audio.stop(); result(nil)
      case "startScreenShare": share.start(result)
      case "stopScreenShare": share.stop(result)
      default: result(FlutterMethodNotImplemented)
      }
    } catch {
      result(FlutterError(code: "native_unavailable", message: error.localizedDescription, details: nil))
    }
  }

  func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
    pickResult?(exporting ? false : nil)
    pickResult = nil
  }
  func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
    guard let reply = pickResult else { return }
    pickResult = nil
    if exporting { reply(!urls.isEmpty); return }
    guard let url = urls.first else { reply(nil); return }
    let folder = documents.appendingPathComponent("Imports").appendingPathComponent(UUID().uuidString)
    ioQueue.async {
      do {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let resource = try url.resourceValues(forKeys: [.isRegularFileKey])
        guard resource.isRegularFile == true else { throw NativeFailure("请选择文件") }
        let destination = folder.appendingPathComponent(url.lastPathComponent)
        try FileManager.default.copyItem(at: url, to: destination)
        DispatchQueue.main.async { reply(destination.path) }
      } catch {
        try? FileManager.default.removeItem(at: folder)
        DispatchQueue.main.async { reply(FlutterError(code: "file", message: error.localizedDescription, details: nil)) }
      }
    }
  }

  static func secret(_ method: String, _ key: String, _ value: String?) throws -> Any? {
    #if targetEnvironment(simulator)
    func local(_ operation: String) throws -> String? {
      try SimulatorVault.access(operation, key: key, value: value)
    }
    #endif
    var query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: "rd.mobile.identity.v1", kSecAttrAccount as String: key]
    var status: OSStatus
    switch method {
    case "readSecret":
      query[kSecReturnData as String] = true
      query[kSecMatchLimit as String] = kSecMatchLimitOne
      var item: CFTypeRef?
      status = SecItemCopyMatching(query as CFDictionary, &item)
      if status == errSecItemNotFound {
        #if targetEnvironment(simulator)
        return try local("readSecret")
        #else
        return nil
        #endif
      }
      if status == errSecSuccess, let data = item as? Data,
        let text = String(data: data, encoding: .utf8) { return text }
    case "writeSecret":
      guard let value, value.utf8.count <= 65536 else { throw NativeFailure("密钥数据过大") }
      let update: [String: Any] = [kSecValueData as String: Data(value.utf8),
        kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
      status = SecItemUpdate(query as CFDictionary, update as CFDictionary)
      if status == errSecItemNotFound {
        query.merge(update) { _, new in new }
        status = SecItemAdd(query as CFDictionary, nil)
      }
      if status == errSecSuccess {
        #if targetEnvironment(simulator)
        _ = try local("deleteSecret")
        #endif
        return nil
      }
    default:
      status = SecItemDelete(query as CFDictionary)
      if status == errSecSuccess || status == errSecItemNotFound {
        #if targetEnvironment(simulator)
        _ = try local("deleteSecret")
        #endif
        return nil
      }
    }
    #if targetEnvironment(simulator)
    if status == errSecMissingEntitlement { return try local(method) }
    #endif
    throw NativeFailure("钥匙串不可用（\(status)）")
  }
}

final class GamepadEvents: NSObject, FlutterStreamHandler {
  private var sink: FlutterEventSink?
  private var ids: [ObjectIdentifier: String] = [:]
  private var observers: [NSObjectProtocol] = []
  private var motors: [String: CHHapticEngine] = [:]
  private var playing: [String: CHHapticPatternPlayer] = [:]
  private func id(_ controller: GCController) -> String {
    let key = ObjectIdentifier(controller)
    if let existing = ids[key] { return existing }
    let value = UUID().uuidString
    ids[key] = value
    return value
  }
  func devices() -> [[String: String]] {
    GCController.controllers().map {
      ["id": id($0), "name": $0.vendorName ?? "游戏手柄", "kind": "gamepad"]
    }
  }
  func rumble(_ args: [String: Any]) throws -> Bool {
    guard let identifier = args["id"] as? String, let low = args["low"] as? Double,
      let high = args["high"] as? Double, let ms = args["durationMs"] as? Int,
      (0...5000).contains(ms), (0...1).contains(low), (0...1).contains(high),
      let controller = GCController.controllers().first(where: { id($0) == identifier }),
      let haptics = controller.haptics else { return false }
    try playing.removeValue(forKey: identifier)?.stop(atTime: CHHapticTimeImmediate)
    if ms == 0 || max(low, high) == 0 { return true }
    guard let motor = motors[identifier] ?? haptics.createEngine(withLocality: .default) else { return false }
    motors[identifier] = motor
    try motor.start()
    let params = [CHHapticEventParameter(parameterID: .hapticIntensity, value: Float(max(low, high))),
                  CHHapticEventParameter(parameterID: .hapticSharpness, value: Float(high / max(low, high)))]
    let event = CHHapticEvent(eventType: .hapticContinuous, parameters: params, relativeTime: 0, duration: Double(ms) / 1000)
    let player = try motor.makePlayer(with: CHHapticPattern(events: [event], parameters: []))
    try player.start(atTime: CHHapticTimeImmediate)
    playing[identifier] = player
    return true
  }
  private func hook(_ controller: GCController) {
    let device = id(controller)
    controller.extendedGamepad?.valueChangedHandler = { [weak self] pad, _ in
      let buttons: [GCControllerButtonInput?] = [pad.buttonA, pad.buttonB, pad.buttonX, pad.buttonY,
        pad.leftShoulder, pad.rightShoulder, pad.buttonOptions, pad.buttonMenu,
        pad.leftThumbstickButton, pad.rightThumbstickButton, pad.dpad.up, pad.dpad.down, pad.dpad.left, pad.dpad.right]
      let mask = buttons.enumerated().reduce(0) { $1.element?.isPressed == true ? $0 | (1 << $1.offset) : $0 }
      let event: [String: Any] = ["id": device, "buttons": mask,
        "lx": Double(pad.leftThumbstick.xAxis.value), "ly": -Double(pad.leftThumbstick.yAxis.value),
        "rx": Double(pad.rightThumbstick.xAxis.value), "ry": -Double(pad.rightThumbstick.yAxis.value),
        "lt": Double(pad.leftTrigger.value), "rt": Double(pad.rightTrigger.value)]
      DispatchQueue.main.async { self?.sink?(event) }
    }
  }
  func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
    sink = events
    for controller in GCController.controllers() { hook(controller) }
    let center = NotificationCenter.default
    observers = [
      center.addObserver(forName: .GCControllerDidConnect, object: nil, queue: .main) { [weak self] note in
        if let controller = note.object as? GCController { self?.hook(controller) }
      },
      center.addObserver(forName: .GCControllerDidDisconnect, object: nil, queue: .main) { [weak self] note in
        guard let self, let controller = note.object as? GCController else { return }
        self.sink?(["id": self.id(controller), "buttons": 0, "lx": 0.0, "ly": 0.0, "rx": 0.0,
                    "ry": 0.0, "lt": 0.0, "rt": 0.0])
        self.motors.removeValue(forKey: self.id(controller))?.stop(completionHandler: nil)
        self.playing.removeValue(forKey: self.id(controller))
        self.ids.removeValue(forKey: ObjectIdentifier(controller))
      }
    ]
    return nil
  }
  func onCancel(withArguments arguments: Any?) -> FlutterError? {
    for observer in observers { NotificationCenter.default.removeObserver(observer) }
    observers.removeAll()
    for motor in motors.values { motor.stop(completionHandler: nil) }
    playing.removeAll()
    motors.removeAll()
    for controller in GCController.controllers() { controller.extendedGamepad?.valueChangedHandler = nil }
    sink = nil
    return nil
  }
}

#if targetEnvironment(simulator)
/// Unsigned simulator apps lack application-identifier. Keep development
/// credentials within this simulator's private app container; a device build
/// does not contain this code or its filesystem key.
enum SimulatorVault {
  private static let lock = NSLock()
  static let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    .appendingPathComponent("SimulatorIdentity", isDirectory: true)

  static func record(_ key: String) -> URL {
    let name = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
    return directory.appendingPathComponent(name)
  }
  private static func privateWrite(_ data: Data, to url: URL) throws {
    try data.write(to: url, options: [.atomic, .completeFileProtection])
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
  }
  static func access(_ operation: String, key name: String, value: String?) throws -> String? {
    lock.lock()
    defer { lock.unlock() }
    let manager = FileManager.default
    let url = record(name)
    let exists = manager.fileExists(atPath: url.path)
    if operation == "deleteSecret" {
      if exists { try manager.removeItem(at: url) }
      return nil
    }
    if operation == "readSecret" && !exists { return nil }
    var folder = directory
    try manager.createDirectory(at: folder, withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700, .protectionKey: FileProtectionType.complete])
    var attributes = URLResourceValues()
    attributes.isExcludedFromBackup = true
    try folder.setResourceValues(attributes)
    let keyFile = folder.appendingPathComponent("device-key")
    let secret: SymmetricKey
    if manager.fileExists(atPath: keyFile.path) {
      let raw = try Data(contentsOf: keyFile)
      guard raw.count == 32 else { throw NativeFailure("模拟器身份文件损坏") }
      secret = SymmetricKey(data: raw)
    } else {
      guard operation == "writeSecret", !exists else { throw NativeFailure("缺少模拟器本地密钥") }
      secret = SymmetricKey(size: .bits256)
      try secret.withUnsafeBytes { try privateWrite(Data($0), to: keyFile) }
    }
    let aad = Data(name.utf8)
    if operation == "writeSecret", let value, value.utf8.count <= 65536 {
      let box = try AES.GCM.seal(Data(value.utf8), using: secret, authenticating: aad)
      guard let blob = box.combined else { throw NativeFailure("无法加密模拟器身份") }
      try privateWrite(blob, to: url)
      return nil
    }
    guard operation == "readSecret" else { throw NativeFailure("模拟器存储请求无效") }
    let box = try AES.GCM.SealedBox(combined: Data(contentsOf: url))
    let bytes = try AES.GCM.open(box, using: secret, authenticating: aad)
    guard let text = String(data: bytes, encoding: .utf8) else { throw NativeFailure("身份数据无效") }
    return text
  }
}
#endif
