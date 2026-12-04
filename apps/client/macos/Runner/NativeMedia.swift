import AVFAudio
import AppKit
import FlutterMacOS
import VideoToolbox

final class NativeSound {
  private let queue = DispatchQueue(label: "rd.media.playout", qos: .userInitiated)
  private let engine = AVAudioEngine()
  private let player = AVAudioPlayerNode()
  private let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
  private weak var peer: MediaPeer?
  private var epoch = 0, pending = 0, played = 0, dropped = 0
  private var queuedSamples = 0
  private var muted = false, lastError = ""
  private var observer: NSObjectProtocol?

  init() {
    engine.attach(player)
    engine.connect(player, to: engine.mainMixerNode, format: format)
    observer = NotificationCenter.default.addObserver(
      forName: .AVAudioEngineConfigurationChange,
      object: engine, queue: nil
    ) { [weak self] _ in
      guard let self else { return }
      self.queue.async { self.reset() }
    }
  }
  deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }
  private func reset() {
    epoch += 1
    pending = 0
    queuedSamples = 0
    player.stop()
    engine.stop()
  }
  func begin(_ p: MediaPeer) {
    queue.sync {
      peer?.interrupt()
      reset()
      played = 0
      dropped = 0
      lastError = ""
      peer = p
    }
  }
  func end(_ p: MediaPeer) {
    queue.sync {
      if peer === p {
        reset()
        peer = nil
      }
    }
  }
  func stop() {
    queue.sync {
      reset()
      peer = nil
    }
  }
  func mute(_ value: Bool) {
    queue.sync {
      muted = value
      player.volume = value ? 0 : 1
    }
  }
  func stats() -> [String: Any] {
    queue.sync {
      [
        "audio_queued_ms": Double(queuedSamples) / 48,
        "audio_played": played, "audio_dropped": dropped, "audio_pending": pending,
        "audio_error": lastError, "muted": muted, "audio_running": engine.isRunning,
      ]
    }
  }
  func pcm(_ data: Data, _ p: MediaPeer) {
    queue.sync {
      guard peer === p else { return }
      guard pending < 6, queuedSamples + data.count / 2 <= 5_760 else {
        dropped += 1
        return
      }
      let frames = AVAudioFrameCount(data.count / 2)
      guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames),
        let out = buffer.floatChannelData?[0]
      else {
        dropped += 1
        return
      }
      buffer.frameLength = frames
      data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
        for i in 0..<Int(frames) {
          out[i] = Float(raw.loadUnaligned(fromByteOffset: i * 2, as: Int16.self)) / 32768
        }
      }
      if !engine.isRunning {
        do { try engine.start() } catch {
          dropped += 1
          lastError = error.localizedDescription
          return
        }
      }
      pending += 1
      queuedSamples += Int(frames)
      let generation = epoch
      player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
        guard let self else { return }
        self.queue.async {
          guard generation == self.epoch else { return }
          self.pending -= 1
          self.queuedSamples -= Int(frames)
          self.played += 1
        }
      }
      if !player.isPlaying { player.play() }
    }
  }
}

private final class NativeEndpoint {
  let texture = NativeTexture(), sound = NativeSound()
  private var socket: MediaSocket?
  private let registry: FlutterTextureRegistry
  var id: Int64 = 0
  init(registry: FlutterTextureRegistry) throws {
    guard VTIsHardwareDecodeSupported(kCMVideoCodecType_H264) else {
      throw MediaError("此设备未提供 H.264 硬解")
    }
    self.registry = registry
    id = registry.register(texture)
    guard id != 0 else { throw MediaError("纹理注册失败") }
    texture.notify = { [weak self] in
      if let self, self.id != 0 { self.registry.textureFrameAvailable(self.id) }
    }
    do {
      socket = try MediaSocket { [weak self] peer, kind in self?.consume(peer, kind) }
    } catch {
      registry.unregisterTexture(id)
      id = 0
      throw error
    }
  }
  var credentials: [String: String] {
    guard let socket else { return [:] }
    var env = [
      "RD_NATIVE_MEDIA_SOCKET": socket.path,
      "RD_NATIVE_MEDIA_TOKEN": socket.secret.map { String(format: "%02x", $0) }.joined(),
    ]
    if VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC) { env["RD_NATIVE_HEVC"] = "1" }
    return env
  }
  func stop() {
    socket?.stop()
    socket = nil
    sound.stop()
    if id != 0 {
      registry.unregisterTexture(id)
      id = 0
    }
  }
  private func consume(_ peer: MediaPeer, _ kind: WireKind) {
    if kind == .hevc && !VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC) { return }
    // macOS may coalesce media queue wakeups after the viewer loses focus.
    // Keep only the duration of an authenticated active video stream latency-sensitive.
    let activity =
      kind == .pcm
      ? nil
      : ProcessInfo.processInfo.beginActivity(
        options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
        reason: "Rendering live remote video")
    defer { if let activity { ProcessInfo.processInfo.endActivity(activity) } }
    let decoder: NativeDecoder?
    if kind == .pcm {
      sound.begin(peer)
      decoder = nil
    } else {
      texture.begin(peer, kind)
      decoder = NativeDecoder(kind, texture, peer)
    }
    defer { if kind == .pcm { sound.end(peer) } else { texture.ended(peer) } }
    guard peer.send(Array("OKAY".utf8)) else { return }
    while let header = peer.read(9) {
      let count = Int(header.wireUInt32(at: 0))
      let pts = header.wireUInt32(at: 4)
      guard count > 0, count <= (kind == .pcm ? 11_520 : 16 * 1024 * 1024),
        kind != .pcm || count % 2 == 0, let body = peer.read(count)
      else { return }
      do {
        try autoreleasepool {
          if let decoder { try decoder.decode(body, pts) } else { sound.pcm(body, peer) }
        }
      } catch {
        texture.failure(peer)
        return
      }
    }
  }
}

final class NativeMediaPlugin {
  private let channel: FlutterMethodChannel
  private let registry: FlutterTextureRegistry
  private var endpoints: [Int64: NativeEndpoint] = [:]
  init(_ registrar: FlutterPluginRegistrar) {
    registry = registrar.textures
    channel = FlutterMethodChannel(
      name: "dev.remotedesktop/native-media", binaryMessenger: registrar.messenger)
    channel.setMethodCallHandler { [weak self] call, reply in
      guard let self else {
        reply(nil)
        return
      }
      if call.method == "open" {
        do {
          let endpoint = try NativeEndpoint(registry: self.registry)
          self.endpoints[endpoint.id] = endpoint
          reply(["texture_id": endpoint.id, "environment": endpoint.credentials] as [String: Any])
        } catch {
          reply(
            FlutterError(code: "NATIVE_MEDIA", message: error.localizedDescription, details: nil))
        }
        return
      }
      let args = call.arguments as? [String: Any]
      guard let id = (args?["texture_id"] as? NSNumber)?.int64Value,
        let endpoint = self.endpoints[id]
      else {
        reply(nil)
        return
      }
      switch call.method {
      case "stats":
        var stats = endpoint.texture.stats().merging(endpoint.sound.stats()) { old, _ in old }
        stats["window_visible"] = NSApp.windows.contains {
          ($0 is MainFlutterWindow || $0 is RemoteCanvasWindow) && $0.occlusionState.contains(.visible)
        }
        stats["app_active"] = NSApp.isActive
        reply(stats)
      case "mute":
        endpoint.sound.mute(args?["muted"] as? Bool ?? false)
        reply(nil)
      case "dispose":
        endpoint.stop()
        self.endpoints.removeValue(forKey: id)
        reply(nil)
      default: reply(FlutterMethodNotImplemented)
      }
    }
  }
  deinit { for endpoint in endpoints.values { endpoint.stop() } }
}
