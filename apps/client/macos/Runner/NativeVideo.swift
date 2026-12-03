import CoreMedia
import CoreVideo
import FlutterMacOS
import VideoToolbox

/// Called by VideoToolbox on its decode queue and by Flutter on the raster thread.
final class NativeTexture: NSObject, FlutterTexture {
  private let lock = NSLock()
  private var current: (pixel: CVPixelBuffer, pts: UInt32, consumed: Bool)?
  private weak var peer: MediaPeer?
  private var presented = 0, decoded = 0, errors = 0
  private var width = 0, height = 0
  private var codec = "", hardware = false
  private var recent: [Double] = []
  private var decodeSamples: [(completed: Double, milliseconds: Double)] = []
  private var decoderGeneration: UInt64 = 0
  private var began = 0.0, firstCopyMs = 0.0
  private var firstCopyUnixUS: Int64 = 0
  private var lastCopyUnixUS: Int64 = 0
  private var streamID = ""
  private var scheduled = false
  var notify: (() -> Void)?

  func begin(_ p: MediaPeer, _ kind: WireKind) {
    lock.lock()
    defer { lock.unlock() }
    peer?.interrupt()
    peer = p
    current = nil
    began = ProcessInfo.processInfo.systemUptime
    firstCopyMs = 0
    firstCopyUnixUS = 0
    lastCopyUnixUS = 0
    streamID = UUID().uuidString
    resetDecodeMeasurements()
    decoded = 0
    presented = 0
    errors = 0
    recent.removeAll()
    codec = kind == .hevc ? "hevc" : "h264"
  }
  // Called under lock when the socket or the negotiated format changes.
  private func resetDecodeMeasurements() {
    decoderGeneration &+= 1
    decodeSamples.removeAll(keepingCapacity: true)
    width = 0
    height = 0
    hardware = false
  }
  func replaceDecoder(_ p: MediaPeer) -> UInt64? {
    lock.lock()
    defer { lock.unlock() }
    guard peer === p else { return nil }
    resetDecodeMeasurements()
    if current != nil {
      current = nil
      signal()
    }
    return decoderGeneration
  }
  func failure(_ p: MediaPeer, generation: UInt64? = nil) {
    lock.lock()
    defer { lock.unlock() }
    if peer === p && (generation == nil || generation == decoderGeneration) { errors += 1 }
  }
  func ended(_ p: MediaPeer) {
    lock.lock()
    defer { lock.unlock() }
    if peer === p {
      peer = nil
      resetDecodeMeasurements()
      current = nil
      signal()
    }
  }
  func frame(_ pixel: CVPixelBuffer, _ pts: UInt32, _ p: MediaPeer, generation: UInt64,
             submitted: Double, completed: Double) {
    lock.lock()
    defer { lock.unlock() }
    guard peer === p, generation == decoderGeneration else { return }
    decodeSamples.removeAll { completed - $0.completed > 2 }
    decodeSamples.append((completed, (completed - submitted) * 1_000))
    current = (pixel, pts, false)
    width = CVPixelBufferGetWidth(pixel)
    height = CVPixelBufferGetHeight(pixel)
    hardware = true  // the session requires hardware acceleration
    decoded += 1
    signal()
  }
  private func signal() {
    guard !scheduled else { return }
    scheduled = true
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      self.lock.lock()
      self.scheduled = false
      self.lock.unlock()
      self.notify?()
    }
  }
  func copyPixelBuffer() -> Unmanaged<CVPixelBuffer>? {
    lock.lock()
    guard let frame = current else {
      lock.unlock()
      return nil
    }
    var receipt: (MediaPeer, [UInt8])?
    if !frame.consumed {
      current?.consumed = true
      presented += 1
      let now = ProcessInfo.processInfo.systemUptime
      lastCopyUnixUS = Int64(Date().timeIntervalSince1970 * 1_000_000)
      if presented == 1 {
        firstCopyMs = (now - began) * 1_000
        firstCopyUnixUS = lastCopyUnixUS
      }
      recent.removeAll { now - $0 > 2 }
      recent.append(now)
      let p = frame.pts
      let ack: [UInt8] = [
        80, UInt8(truncatingIfNeeded: p >> 24), UInt8(truncatingIfNeeded: p >> 16),
        UInt8(truncatingIfNeeded: p >> 8), UInt8(truncatingIfNeeded: p), UInt8(width >> 8),
        UInt8(truncatingIfNeeded: width), UInt8(height >> 8), UInt8(truncatingIfNeeded: height),
      ]
      if let peer { receipt = (peer, ack) }
    }
    lock.unlock()
    if let (peer, bytes) = receipt { peer.send(bytes) }
    return Unmanaged.passRetained(frame.pixel)
  }
  func stats() -> [String: Any] {
    lock.lock()
    defer { lock.unlock() }
    let now = ProcessInfo.processInfo.systemUptime
    let samples = recent.filter { now - $0 <= 2 }
    let span = (samples.last ?? 0) - (samples.first ?? 0)
    let output = decodeSamples.filter { now - $0.completed <= 2 }
    // Asynchronous callbacks can acquire our lock in a different order.
    let times = output.map(\.completed)
    let decodeSpan = (times.max() ?? 0) - (times.min() ?? 0)
    let decodeFPS = decodeSpan > 0 ? Double(times.count - 1) / decodeSpan : 0
    var result: [String: Any] = [
      "fps": decodeFPS, "decode_fps": decodeFPS,
      "presented_frames": presented, "decoded_frames": decoded,
      "render_fps": span > 0 ? Double(samples.count - 1) / span : 0,
      "width": width, "height": height, "codec": codec, "hardware_decode": hardware,
      "video_stream_id": streamID, "first_copy_unix_us": firstCopyUnixUS,
      "last_copy_unix_us": lastCopyUnixUS,
      "decode_errors": errors, "video_connected": peer != nil, "first_copy_ms": firstCopyMs,
    ]
    if !output.isEmpty {
      result["decode_ms"] = output.reduce(0.0) { $0 + $1.milliseconds } / Double(output.count)
    }
    return result
  }
}

/// Each callback receives a complete H.264/HEVC access unit, in Annex B order.
final class NativeDecoder {
  private let kind: WireKind
  private let texture: NativeTexture
  private let peer: MediaPeer
  private var parameters: [Int: Data] = [:]
  private var configured: [Data] = []
  private var generation: UInt64 = 0
  private var session: VTDecompressionSession?
  private var format: CMVideoFormatDescription?
  private var needIDR = true
  private var outputStatus: OSStatus = noErr
  private var lastRTP: UInt32?
  private var extendedPTS: Int64 = 0

  init(_ kind: WireKind, _ texture: NativeTexture, _ peer: MediaPeer) {
    self.kind = kind
    self.texture = texture
    self.peer = peer
  }
  deinit { reset() }
  private func reset() {
    if let session {
      VTDecompressionSessionWaitForAsynchronousFrames(session)
      VTDecompressionSessionInvalidate(session)
    }
    session = nil
    format = nil
    needIDR = true
  }
  private func configure(_ all: [Data]) throws -> Bool {
    // Invalidate old callbacks before draining the previous VT session.
    guard let next = texture.replaceDecoder(peer) else { throw MediaError("视频流已结束") }
    generation = next
    reset()
    let sets = all.map { $0 as NSData }
    var pointers: [UnsafePointer<UInt8>] = sets.map { $0.bytes.assumingMemoryBound(to: UInt8.self) }
    var lengths = sets.map { $0.length }
    let status = withExtendedLifetime(sets) {
      if kind == .h264 {
        return CMVideoFormatDescriptionCreateFromH264ParameterSets(
          allocator: nil,
          parameterSetCount: pointers.count, parameterSetPointers: &pointers,
          parameterSetSizes: &lengths,
          nalUnitHeaderLength: 4, formatDescriptionOut: &format)
      }
      return CMVideoFormatDescriptionCreateFromHEVCParameterSets(
        allocator: nil,
        parameterSetCount: pointers.count, parameterSetPointers: &pointers,
        parameterSetSizes: &lengths,
        nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &format)
    }
    // A later keyframe may carry a fresh set after a format switch.
    guard status == noErr, let format else {
      texture.failure(peer, generation: generation)
      return false
    }
    let dims = CMVideoFormatDescriptionGetDimensions(format)
    guard dims.width > 0, dims.height > 0, dims.width <= 8192, dims.height <= 8192 else {
      throw MediaError("解码尺寸超限")
    }
    let spec =
      [kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder: true] as CFDictionary
    let image: [CFString: Any] = [
      kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
      kCVPixelBufferMetalCompatibilityKey: true,
      kCVPixelBufferIOSurfacePropertiesKey: [:] as NSDictionary,
    ]
    let result = VTDecompressionSessionCreate(
      allocator: nil, formatDescription: format,
      decoderSpecification: spec, imageBufferAttributes: image as CFDictionary,
      outputCallback: nil, decompressionSessionOut: &session)
    if result == kVTVideoDecoderNotAvailableNowErr {
      texture.failure(peer, generation: generation)
      return false
    }
    guard result == noErr, let session else { throw MediaError("硬件解码器创建失败 \(result)") }
    VTSessionSetProperty(session, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
    configured = all
    return true
  }

  func decode(_ bytes: Data, _ pts: UInt32) throws {
    let types = kind == .h264 ? [7, 8] : [32, 33, 34]
    var sample = Data()
    sample.reserveCapacity(bytes.count)
    var slice = false
    var sync = false
    bytes.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
      guard let start = raw.bindMemory(to: UInt8.self).baseAddress else { return }
      // memchr skips whole payload runs; emulation-prevention bytes keep the
      // 00 00 01 delimiter unambiguous inside H.26x EBSP payloads.
      var pos = 2
      var nal = 0
      func appendNAL(_ end: Int) {
        guard nal > 0, end > nal else { return }
        let type = kind == .h264 ? Int(start[nal] & 31) : Int((start[nal] >> 1) & 63)
        if types.contains(type) {
          parameters[type] = Data(bytes: start + nal, count: end - nal)
        } else {
          slice = slice || (kind == .h264 ? (1...5).contains(type) : type <= 31)
          sync = sync || (kind == .h264 ? type == 5 : (16...21).contains(type))
          var size = UInt32(end - nal).bigEndian
          withUnsafeBytes(of: &size) { sample.append(contentsOf: $0) }
          sample.append(start + nal, count: end - nal)
        }
      }
      while pos < raw.count, let match = memchr(start + pos, 1, raw.count - pos) {
        let i = start.distance(to: UnsafeRawPointer(match).assumingMemoryBound(to: UInt8.self))
        if i >= 2 && start[i - 1] == 0 && start[i - 2] == 0 {
          let extra = i >= 3 && start[i - 3] == 0 ? 1 : 0
          appendNAL(i - 2 - extra)
          nal = i + 1
        }
        pos = i + 1
      }
      appendNAL(raw.count)
    }
    guard slice else { return }
    let sets = types.compactMap { parameters[$0] }
    guard sets.count == types.count else { return }
    if sets != configured || session == nil {
      guard sync else { return }
      guard try configure(sets) else { return }
    }
    guard let session, let format, !needIDR || sync else { return }
    needIDR = false
    var block: CMBlockBuffer?
    var buffer: CMSampleBuffer?
    var status = CMBlockBufferCreateWithMemoryBlock(
      allocator: nil, memoryBlock: nil, blockLength: sample.count,
      blockAllocator: nil, customBlockSource: nil, offsetToData: 0, dataLength: sample.count,
      flags: 0, blockBufferOut: &block)
    guard status == noErr, let block else { throw MediaError("无法分配解码缓冲") }
    status = sample.withUnsafeBytes {
      CMBlockBufferReplaceDataBytes(
        with: $0.baseAddress!, blockBuffer: block,
        offsetIntoDestination: 0, dataLength: $0.count)
    }
    guard status == noErr else { throw MediaError("无法复制编码帧") }
    // WebRTC starts its 90 kHz clock at a random UInt32. Preserve the media
    // timeline if that clock wraps in the middle of a session.
    if let lastRTP { extendedPTS += Int64(Int32(bitPattern: pts &- lastRTP)) }
    lastRTP = pts
    var timing = CMSampleTimingInfo(
      duration: .invalid, presentationTimeStamp: CMTime(value: extendedPTS, timescale: 90_000),
      decodeTimeStamp: .invalid)
    var length = sample.count
    status = CMSampleBufferCreateReady(
      allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1,
      sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 1,
      sampleSizeArray: &length, sampleBufferOut: &buffer)
    guard status == noErr, let buffer else { throw MediaError("无效视频帧") }
    // Keep one access unit in flight for bounded latency and memory. The driver
    // calls the handler synchronously when asynchronous decompression is omitted.
    let submitted = ProcessInfo.processInfo.systemUptime
    outputStatus = noErr
    status = VTDecompressionSessionDecodeFrame(
      session, sampleBuffer: buffer, flags: [], infoFlagsOut: nil
    ) {
      [self, generation] result, _, image, _, _ in
      let completed = ProcessInfo.processInfo.systemUptime
      guard result == noErr else {
        outputStatus = result
        return
      }
      guard let image, CVPixelBufferGetIOSurface(image) != nil else {
        texture.failure(peer, generation: generation)
        return
      }
      texture.frame(image, pts, peer, generation: generation, submitted: submitted,
                    completed: completed)
    }
    let failure = status == noErr ? outputStatus : status
    if failure != noErr {
      texture.failure(peer, generation: generation)
      if failure == kVTInvalidSessionErr || failure == kVTVideoDecoderMalfunctionErr {
        reset()
      } else {
        needIDR = true
      }
    }
  }
}
