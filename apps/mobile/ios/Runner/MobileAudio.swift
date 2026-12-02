import AVFoundation
import Foundation

final class MobileAudio {
  private let engine = AVAudioEngine()
  private let player = AVAudioPlayerNode()
  private var format: AVAudioFormat?
  private var generation = 0
  private var pending = 0
  init() { engine.attach(player) }

  func play(_ bytes: Data, _ channels: Int) throws -> Bool {
    guard (1...2).contains(channels), !bytes.isEmpty, bytes.count <= 38400,
          bytes.count % (2 * channels) == 0 else { throw NativeFailure("无效 PCM 音频") }
    if Int(format?.channelCount ?? 0) != channels || !engine.isRunning {
      stop()
      guard let f = AVAudioFormat(standardFormatWithSampleRate: 48_000,
        channels: AVAudioChannelCount(channels)) else { throw NativeFailure("音频格式不可用") }
      format = f
      engine.connect(player, to: engine.mainMixerNode, format: f)
      try engine.start()
    }
    guard let format, pending < 6 else { return false }
    let count = bytes.count / (2 * channels)
    guard let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)),
          let output = buf.floatChannelData else { return false }
    buf.frameLength = AVAudioFrameCount(count)
    bytes.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
      for i in 0..<count {
        for ch in 0..<channels {
          let offset = (i * channels + ch) * 2
          let sample = UInt16(raw[offset]) | UInt16(raw[offset + 1]) << 8
          output[ch][i] = Float(Int16(bitPattern: sample)) / 32768
        }
      }
    }
    pending += 1
    let epoch = generation
    player.scheduleBuffer(buf, completionCallbackType: .dataPlayedBack) { [weak self] _ in
      DispatchQueue.main.async { if self?.generation == epoch { self?.pending -= 1 } }
    }
    if !player.isPlaying { player.play() }
    return true
  }
  func stop() {
    generation += 1
    pending = 0
    player.stop()
    engine.stop()
  }
}
