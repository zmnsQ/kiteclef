import CoreMedia
import CoreVideo
import Flutter
import VideoToolbox

final class MobileVideo: NSObject, FlutterTexture {
  let registry: FlutterTextureRegistry
  private(set) var id: Int64 = 0
  private let lock = NSLock()
  private let queue = DispatchQueue(label: "rd.mobile.decode", qos: .userInitiated)
  private var pixel: CVPixelBuffer?
  private var parameters: [Int: Data] = [:]
  private var configured: [Data] = []
  private var format: CMVideoFormatDescription?
  private var session: VTDecompressionSession?
  private var closed = false
  private var busy = false

  init(registry: FlutterTextureRegistry) {
    self.registry = registry
    super.init()
    id = registry.register(self)
  }
  func copyPixelBuffer() -> Unmanaged<CVPixelBuffer>? {
    lock.lock()
    defer { lock.unlock() }
    return pixel.map { Unmanaged.passRetained($0) }
  }
  func close() {
    guard !closed else { return }
    closed = true
    registry.unregisterTexture(id)
    queue.async {
      self.resetDecoder()
      self.lock.lock()
      self.pixel = nil
      self.lock.unlock()
    }
  }
  private func resetDecoder() {
    if let session {
      VTDecompressionSessionWaitForAsynchronousFrames(session)
      VTDecompressionSessionInvalidate(session)
    }
    session = nil
    format = nil
    configured = []
  }
  func push(_ bytes: Data, pts: Int64, result: @escaping FlutterResult) {
    guard !closed, !busy, !bytes.isEmpty, bytes.count <= 4 * 1024 * 1024 else { result(false); return }
    busy = true
    queue.async {
      do {
        let accepted = try self.decode(bytes, pts)
        DispatchQueue.main.async { self.busy = false; result(accepted && !self.closed) }
      } catch {
        self.resetDecoder()
        DispatchQueue.main.async {
          self.busy = false
          result(FlutterError(code: "decode", message: error.localizedDescription, details: nil))
        }
      }
    }
  }
  private func configure(_ sets: [Data]) throws {
    resetDecoder()
    let parameters = sets.map { $0 as NSData }
    var pointers = parameters.map { $0.bytes.assumingMemoryBound(to: UInt8.self) }
    var lengths = parameters.map { $0.length }
    let status = withExtendedLifetime(parameters) {
      CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: nil, parameterSetCount: 2,
        parameterSetPointers: &pointers, parameterSetSizes: &lengths, nalUnitHeaderLength: 4,
        formatDescriptionOut: &format)
    }
    guard status == noErr, let format else { throw NativeFailure("无效的 H.264 参数集") }
    let dimensions = CMVideoFormatDescriptionGetDimensions(format)
    guard (1...4096).contains(dimensions.width), (1...4096).contains(dimensions.height)
      else { throw NativeFailure("画面尺寸超限") }
    let attributes: [CFString: Any] = [
      kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
      kCVPixelBufferMetalCompatibilityKey: true, kCVPixelBufferIOSurfacePropertiesKey: [:] as NSDictionary]
    guard VTDecompressionSessionCreate(allocator: nil, formatDescription: format,
      decoderSpecification: nil, imageBufferAttributes: attributes as CFDictionary,
      outputCallback: nil, decompressionSessionOut: &session) == noErr,
      let session else { throw NativeFailure("VideoToolbox 解码器不可用") }
    VTSessionSetProperty(session, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
    configured = sets
  }
  private func decode(_ data: Data, _ pts: Int64) throws -> Bool {
    var sample = Data()
    var hasSlice = false
    var sync = false
    data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
      guard let bytes = raw.bindMemory(to: UInt8.self).baseAddress else { return }
      var start = 0, pos = 2
      func append(_ end: Int) {
        guard start > 0, end > start else { return }
        let type = Int(bytes[start] & 31)
        if type == 7 || type == 8 {
          parameters[type] = Data(bytes: bytes + start, count: end - start)
        } else {
          hasSlice = hasSlice || (1...5).contains(type)
          sync = sync || type == 5
          var length = UInt32(end - start).bigEndian
          withUnsafeBytes(of: &length) { sample.append(contentsOf: $0) }
          sample.append(bytes + start, count: end - start)
        }
      }
      while pos < raw.count, let marker = memchr(bytes + pos, 1, raw.count - pos) {
        let i = bytes.distance(to: UnsafeRawPointer(marker).assumingMemoryBound(to: UInt8.self))
        if bytes[i-1] == 0 && bytes[i-2] == 0 {
          append(i - (i >= 3 && bytes[i-3] == 0 ? 3 : 2))
          start = i + 1
        }
        pos = i + 1
      }
      append(raw.count)
    }
    guard hasSlice, let sps = parameters[7], let pps = parameters[8] else { return false }
    if configured != [sps, pps] {
      guard sync else { return false }
      try configure([sps, pps])
    }
    guard let format, let session else { return false }
    var block: CMBlockBuffer?
    guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil,
      blockLength: sample.count, blockAllocator: nil, customBlockSource: nil, offsetToData: 0,
      dataLength: sample.count, flags: 0, blockBufferOut: &block) == noErr,
      let block else { throw NativeFailure("视频缓冲不可用") }
    let copied = sample.withUnsafeBytes { CMBlockBufferReplaceDataBytes(with: $0.baseAddress!,
      blockBuffer: block, offsetIntoDestination: 0, dataLength: $0.count) }
    var buffer: CMSampleBuffer?
    var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMTime(value: pts, timescale: 1_000_000),
      decodeTimeStamp: .invalid)
    var size = sample.count
    guard copied == noErr, CMSampleBufferCreateReady(allocator: nil, dataBuffer: block,
      formatDescription: format, sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
      sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &buffer) == noErr,
      let buffer else { throw NativeFailure("无效视频帧") }
    let status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: buffer, flags: [], infoFlagsOut: nil) {
      [weak self] status, _, image, _, _ in
      guard let self, status == noErr, let image else { return }
      self.lock.lock()
      self.pixel = image
      self.lock.unlock()
      DispatchQueue.main.async { if !self.closed { self.registry.textureFrameAvailable(self.id) } }
    }
    guard status == noErr else { throw NativeFailure("解码失败（\(status)）") }
    return true
  }
}
