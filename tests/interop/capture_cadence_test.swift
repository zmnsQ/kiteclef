import CoreMedia
import ScreenCaptureKit
@testable import RDCaptureHelper

func timestamp(_ nanoseconds: Int64) -> CMTime {
  CMTime(value: nanoseconds, timescale: 1_000_000_000)
}

// A new stream can deliver its only changed surface with the started flag.
precondition(isSourceFrame(.started, first: true))
precondition(!isSourceFrame(.started, first: false))
for first in [true, false] {
  precondition(isSourceFrame(.complete, first: first))
  for status: SCFrameStatus in [.idle, .blank, .suspended, .stopped] {
    precondition(!isSourceFrame(status, first: first))
  }
}

for target in [30, 60] {
  for source in [29.97, 30, 31, 59.94, 60, 62, 120, 144, 240] {
    var cadence = CaptureCadence(fps: Int32(target))
    let inputFrames = Int(source * 60)
    var outputFrames = 0
    for i in 0..<inputFrames {
      let pts = timestamp(Int64((Double(i) * 1_000_000_000 / source).rounded()))
      if cadence.accepts(pts) { outputFrames += 1 }
      precondition(!cadence.accepts(pts), "Duplicate input timestamp was accepted")
    }
    // Boundary quantization is at most one frame over this 60-second window.
    let expected = min(target * 60, inputFrames)
    precondition(
      abs(outputFrames - expected) <= 1,
      "\(source) Hz input to \(target) FPS produced \(outputFrames), expected \(expected)")
  }
}

var cadence = CaptureCadence(fps: 60)
for i in 0..<600 {
  let jitter: Int64 = i.isMultiple(of: 2) ? 0 : -850_000
  let pts = timestamp(Int64(i) * 16_666_667 + jitter)
  precondition(cadence.accepts(pts), "Sub-millisecond source jitter dropped frame \(i)")
}
precondition(cadence.accepts(timestamp(30_000_000_000)), "The first frame after idle was dropped")
precondition(!cadence.accepts(timestamp(30_001_000_000)), "Idle time accumulated frame credit")
precondition(!cadence.accepts(timestamp(22_000_000_000)), "A backwards timestamp was accepted")
precondition(!cadence.accepts(.invalid), "Invalid time was accepted")
precondition(!cadence.accepts(.positiveInfinity), "Infinite time was accepted")
print("PASS • 18 rate pairs, duplicate timestamps, compositor jitter, idle recovery and invalid times")
