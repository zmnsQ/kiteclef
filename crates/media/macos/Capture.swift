import AppKit
import AudioToolbox
import CoreAudio
import CoreGraphics
import CoreMedia
import QuartzCore
import ScreenCaptureKit
import VideoToolbox

enum Failure: Error { case unavailable(String) }

func checked(_ status: OSStatus) throws {
  if status != noErr { throw Failure.unavailable("OSStatus \(status)") }
}

func option(_ flag: String) -> String? {
  guard let i = CommandLine.arguments.firstIndex(of: flag), i + 1 < CommandLine.arguments.count
  else { return nil }
  return CommandLine.arguments[i + 1]
}

func stableID(_ id: CGDirectDisplayID) -> String? {
  guard let value = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue() else { return nil }
  return CFUUIDCreateString(nil, value) as String
}

@MainActor func displays() -> [[String: Any]] {
  NSScreen.screens.compactMap { screen in
    guard let n = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
    else { return nil }
    let id = n.uint32Value
    guard let uuid = stableID(id) else { return nil }
    let mode = CGDisplayCopyDisplayMode(id)
    let name = screen.localizedName
    let hint = ["virtual", "dummy", "airplay", "虚拟"].contains { name.lowercased().contains($0) }
    return [
      "display_id": uuid, "name": name, "primary": id == CGMainDisplayID(),
      "width": mode?.pixelWidth ?? CGDisplayPixelsWide(id),
      "height": mode?.pixelHeight ?? CGDisplayPixelsHigh(id),
      "logical_width": Int(screen.frame.width), "logical_height": Int(screen.frame.height),
      "scale": screen.backingScaleFactor,
      "refresh_hz": (mode?.refreshRate ?? 0) > 0
        ? mode!.refreshRate : Double(screen.maximumFramesPerSecond),
      "rotation": CGDisplayRotation(id),
      "kind": CGDisplayIsBuiltin(id) != 0
        ? "builtin" : (hint ? "virtual_or_dummy_hint" : "external_unknown"),
    ]
  }
}
func emit(_ value: Any) throws {
  var data = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
  data.append(10)
  try stdout.write(contentsOf: data)
}
let probeModes: [(Int32, Int32)] = [(320, 180), (1920, 1080), (2560, 1440), (3840, 2160),
  (2560, 1600), (2880, 1800), (3440, 1440)]
func profileRates(_ w: Int32, _ h: Int32) -> [Int32] {
  switch (w, h) {
  case (1920, 1080), (2560, 1440): return [60, 30, 90, 120, 144, 240]
  case (3840, 2160): return [60, 30, 90, 120, 144]
  case (2560, 1600), (2880, 1800), (3440, 1440): return [60, 120, 144]
  default: return [60, 30] // Standalone callers can also use custom raster sizes.
  }
}
func probeBitrate(_ w: Int32, _ fps: Int32) -> Int {
  let base: Int
  switch w {
  case 3840: base = 45_000_000
  case 3440: base = 34_000_000
  case 2880: base = 32_000_000
  case 2560: base = 28_000_000
  case 1920: base = 18_000_000
  default: base = 800_000
  }
  return min(120_000_000, base * Int(max(60, fps)) / 60)
}
func videoProperties(_ codec: CMVideoCodecType, _ fps: Int32, _ bps: Int) -> CFDictionary {
  let properties: [CFString: Any] = [
    kVTCompressionPropertyKey_RealTime: true,
    kVTCompressionPropertyKey_AllowFrameReordering: false,
    kVTCompressionPropertyKey_ProfileLevel: codec == kCMVideoCodecType_HEVC ? kVTProfileLevel_HEVC_Main_AutoLevel : kVTProfileLevel_H264_Baseline_AutoLevel,
    kVTCompressionPropertyKey_ExpectedFrameRate: fps,
    kVTCompressionPropertyKey_MaxKeyFrameInterval: (fps + 3) / 4,
    kVTCompressionPropertyKey_AverageBitRate: bps,
  ]
  return properties as CFDictionary
}
func hardware(_ codec: CMVideoCodecType, _ w: Int32, _ h: Int32, _ fps: Int32, _ bps: Int) -> Bool {
  var session: VTCompressionSession?
  let result = VTCompressionSessionCreate(
    allocator: nil, width: w, height: h, codecType: codec,
    encoderSpecification: [
      kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true
    ] as CFDictionary,
    imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil, refcon: nil,
    compressionSessionOut: &session)
  guard result == noErr, let session else { return false }
  defer { VTCompressionSessionInvalidate(session) }
  return VTSessionSetProperties(session, propertyDictionary: videoProperties(codec, fps, bps)) == noErr
    && VTCompressionSessionPrepareToEncodeFrames(session) == noErr
}
func muteControl() throws -> (AudioDeviceID, AudioObjectPropertyAddress) {
  var address = AudioObjectPropertyAddress(
    mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal,
    mElement: kAudioObjectPropertyElementMain)
  var device = AudioDeviceID(0)
  var size = UInt32(MemoryLayout<UInt32>.size)
  try checked(
    AudioObjectGetPropertyData(
      AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device))
  // Some output devices expose a settable master level instead of a mute switch.
  // Keep the original 32-bit value and the same device ID for restoration.
  let choices = [kAudioDevicePropertyMute, kAudioDevicePropertyVolumeScalar]
  guard
    let selector = choices.first(where: { candidate in
      var property = AudioObjectPropertyAddress(
        mSelector: candidate,
        mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
      var writable = DarwinBoolean(false)
      return AudioObjectHasProperty(device, &property)
        && AudioObjectIsPropertySettable(device, &property, &writable) == noErr
        && writable.boolValue
    })
  else { throw Failure.unavailable("output device has no settable master mute or volume") }
  address = AudioObjectPropertyAddress(
    mSelector: selector, mScope: kAudioDevicePropertyScopeOutput,
    mElement: kAudioObjectPropertyElementMain)
  return (device, address)
}

func muteLease() throws {
  let (device, property) = try muteControl()
  var address = property
  var size = UInt32(MemoryLayout<UInt32>.size)
  var previous: UInt32 = 0
  var muted: UInt32 = address.mSelector == kAudioDevicePropertyMute ? 1 : Float32(0).bitPattern
  try checked(AudioObjectGetPropertyData(device, &address, 0, nil, &size, &previous))
  try checked(AudioObjectSetPropertyData(device, &address, 0, nil, size, &muted))
  do {
    try emit(["ready": true])
    _ = readLine()
  } catch {
    try checked(AudioObjectSetPropertyData(device, &address, 0, nil, size, &previous))
    throw error
  }
  try checked(AudioObjectSetPropertyData(device, &address, 0, nil, size, &previous))

}

// USB HID page 7 to macOS hardware key codes. Unknown usages never become a different key.
let keyCodes: [Int: Int] = {
  let letters = [
    0, 11, 8, 2, 14, 3, 5, 4, 34, 38, 40, 37, 46, 45, 31, 35, 12, 15, 1, 17, 32, 9, 13, 7, 16, 6,
  ]
  var map = Dictionary(
    uniqueKeysWithValues: letters.enumerated().map { ($0.offset + 4, $0.element) })
  for (i, v) in [18, 19, 20, 21, 23, 22, 26, 28, 25, 29].enumerated() { map[30 + i] = v }
  for (i, v) in [36, 53, 51, 48, 49, 27, 24, 33, 30, 42, 42, 41, 39, 50, 43, 47, 44, 57]
    .enumerated()
  { map[40 + i] = v }
  for (i, v) in [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111].enumerated() {
    map[58 + i] = v
  }
  for (k, v) in [
    73: 114, 74: 115, 75: 116, 76: 117, 77: 119, 78: 121, 79: 124, 80: 123, 81: 125, 82: 126,
    83: 71, 84: 75, 85: 67, 86: 78, 87: 69, 88: 76, 89: 83, 90: 84, 91: 85, 92: 86, 93: 87, 94: 88,
    95: 89, 96: 91, 97: 92, 98: 82, 99: 65, 100: 10, 103: 81, 104: 105, 105: 107, 106: 113,
    107: 106, 108: 64, 109: 79, 110: 80, 111: 90,
    127: 74, 128: 72, 129: 73, 133: 95, 135: 94, 137: 93, 144: 104, 145: 102,
    224: 59, 225: 56, 226: 58, 227: 55, 228: 62, 229: 60, 230: 61, 231: 54,
  ] { map[k] = v }
  return map
}()
private let inputMark: Int64 = 0x5244494e
private func procPath(_ pid: pid_t) -> String? {
  var path = [CChar](repeating:0,count:4096)
  guard proc_pidpath(pid,&path,UInt32(path.count)) > 0 else {return nil}
  return String(cString:path)
}
private func parentPID(_ pid:pid_t) -> pid_t? {
  var info = proc_bsdinfo()
  guard proc_pidinfo(pid,PROC_PIDTBSDINFO,0,&info,Int32(MemoryLayout.size(ofValue:info))) > 0 else {return nil}
  return pid_t(info.pbi_ppid)
}
private struct InputWindow {
  let pid:pid_t, id:CGWindowID, bounds:CGRect
  init() throws {
    let env = ProcessInfo.processInfo.environment
    guard let raw=env["RD_DIAGNOSTIC_OWNER_PID"], let owner=pid_t(raw), owner>1,
      let n=env["RD_DIAGNOSTIC_WINDOW"], let wid=CGWindowID(n),wid>0,
      let ownPath=procPath(getpid()), procPath(owner)==ownPath,
      let gui=parentPID(owner), gui>1, parentPID(getppid())==gui,
      let infos=CGWindowListCopyWindowInfo([.optionIncludingWindow],wid) as? [[String:Any]],
      let row=infos.first,row[kCGWindowOwnerPID as String] as? pid_t == owner,
      let b=row[kCGWindowBounds as String] as? [String:Double], let x=b["X"], let y=b["Y"],
      let w=b["Width"],let h=b["Height"], w>0,h>0
    else {throw Failure.unavailable("test window ownership changed")}
    pid=owner;id=wid;bounds=CGRect(x:x,y:y,width:w,height:h)
  }
  func post(_ event:CGEvent?) {
    guard let event,let target=try? InputWindow(), target.pid==pid,target.id==id else{return}
    if [.mouseMoved,.leftMouseDown,.leftMouseUp,.rightMouseDown,.rightMouseUp,.otherMouseDown,
        .otherMouseUp,.leftMouseDragged,.otherMouseDragged,.rightMouseDragged].contains(event.type) {
      guard target.bounds.insetBy(dx:4,dy:4).contains(event.location) else{return}
    } else {event.location=CGPoint(x:target.bounds.midX,y:target.bounds.midY)}
    event.setIntegerValueField(.eventSourceUserData,value:inputMark)
    event.setIntegerValueField(.mouseEventWindowUnderMousePointer,value:Int64(id))
    event.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent,value:Int64(id))
    event.postToPid(pid)
  }
}
@MainActor private func openInputTestWindow() throws {
  let app=NSApplication.shared
  app.setActivationPolicy(.regular);app.finishLaunching()
  guard let screen=NSScreen.screens.first(where: {s in
    (s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == CGMainDisplayID()
  }) else{throw Failure.unavailable("primary display unavailable")}
  let w=NSWindow(contentRect:CGRect(x:screen.frame.midX-240,y:screen.frame.midY-150,width:480,height:300),
                 styleMask:[.titled,.closable],backing:.buffered,defer:false)
  w.title="Remote Desktop · 输入诊断";w.acceptsMouseMovedEvents=true
  let label=NSTextField(labelWithString:"本窗口验证经批准的远程键鼠输入")
  label.alignment = .center;label.frame=NSRect(x:0,y:120,width:480,height:32);w.contentView?.addSubview(label)
  w.makeKeyAndOrderFront(nil);app.activate(ignoringOtherApps:true)
  guard let monitor=NSEvent.addLocalMonitorForEvents(matching:.any,handler:{ e in
    guard let cg=e.cgEvent,cg.getIntegerValueField(.eventSourceUserData)==inputMark else{return e}
    try? emit(["event":["type":Int(cg.type.rawValue),"key":cg.getIntegerValueField(.keyboardEventKeycode),
      "button":cg.getIntegerValueField(.mouseEventButtonNumber),"dy":cg.getIntegerValueField(.scrollWheelEventDeltaAxis1),
      "dx":cg.getIntegerValueField(.scrollWheelEventDeltaAxis2),"flags":cg.flags.rawValue,"window":w.windowNumber,
      "pid":getpid(),"appkit_window":e.windowNumber,"target_window":cg.getIntegerValueField(.mouseEventWindowUnderMousePointer),
      "x":cg.location.x,"y":cg.location.y] as [String:Any]])
    return nil
  }) else{throw Failure.unavailable("AppKit event monitoring unavailable")}
  try emit(["pid":getpid(),"window":w.windowNumber])
  DispatchQueue.global().async {_ = readLine(); DispatchQueue.main.async {app.terminate(nil)}}
  withExtendedLifetime((w,monitor)) {app.run()}
}

func inputLoop(diagnostic:Bool=false) throws {
  let target = diagnostic ? try InputWindow() : nil
  func deliver(_ event:CGEvent?) {
    guard let event else { return }
    event.setIntegerValueField(.eventSourceUserData, value: inputMark)
    if let target { target.post(event) } else { event.post(tap: .cghidEventTap) }
  }
  guard AXIsProcessTrusted() && CGPreflightPostEventAccess() else {
    throw Failure.unavailable("Accessibility permission required")
  }
  let source = CGEventSource(stateID: .privateState)
  var keys = Set<Int>()
  var buttons = Set<String>(), suppressedButtons = Set<String>()
  let mouse: [String: (CGMouseButton, CGEventType, CGEventType)] = [
    "left": (.left, .leftMouseDown, .leftMouseUp),
    "right": (.right, .rightMouseDown, .rightMouseUp),
    "middle": (.center, .otherMouseDown, .otherMouseUp),
    "back": (CGMouseButton(rawValue: 3)!, .otherMouseDown, .otherMouseUp),
    "forward": (CGMouseButton(rawValue: 4)!, .otherMouseDown, .otherMouseUp),
  ]
  func modifiers() -> CGEventFlags {
    var flags = CGEventFlags()
    for (ks, f) in [
      ([224, 228], CGEventFlags.maskControl), ([225, 229], .maskShift),
      ([226, 230], .maskAlternate), ([227, 231], .maskCommand),
    ] where ks.contains(where: keys.contains) { flags.insert(f) }
    return flags
  }
  func key(_ usage: Int, _ down: Bool) {
    guard let code = keyCodes[usage] else { return }
    if down { keys.insert(usage) } else { keys.remove(usage) }
    let e = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(code), keyDown: down)
    if (224...231).contains(usage) { e?.type = .flagsChanged }
    e?.flags = modifiers()
    deliver(e)
  }
  var lastPoint: CGPoint?
  var inPicture = true
  var clicks: [String: (CGPoint, TimeInterval, Int64)] = [:]
  func button(_ name: String, _ down: Bool) {
    guard let (b, d, u) = mouse[name], let point = lastPoint ?? CGEvent(source: nil)?.location
    else { return }
    if down && !inPicture { suppressedButtons.insert(name); return }
    if down {
      let now = ProcessInfo.processInfo.systemUptime
      let prev = clicks[name]
      let repeatClick =
        prev.map {
          now - $0.1 <= NSEvent.doubleClickInterval && hypot(point.x - $0.0.x, point.y - $0.0.y) < 4
        } ?? false
      clicks[name] = (point, now, repeatClick ? (prev?.2 ?? 0) + 1 : 1)
    }
    if down { buttons.insert(name) } else { buttons.remove(name) }
    let event = CGEvent(
      mouseEventSource: source, mouseType: down ? d : u, mouseCursorPosition: point, mouseButton: b)
    event?.setIntegerValueField(.mouseEventClickState, value: clicks[name]?.2 ?? 1)
    event?.flags = modifiers()
    deliver(event)
  }
  var selectedID: String?
  var display = CGMainDisplayID()
  func move(_ target: CGPoint, from at: CGPoint) {
    lastPoint = target
    let name = ["left", "right", "middle", "back", "forward"].first(where: buttons.contains)
    let b = name.flatMap { mouse[$0]?.0 } ?? .left
    let type: CGEventType =
      name == nil
      ? .mouseMoved
      : (b == .left ? .leftMouseDragged : (b == .right ? .rightMouseDragged : .otherMouseDragged))
    let e = CGEvent(
      mouseEventSource: source, mouseType: type, mouseCursorPosition: target, mouseButton: b)
    e?.flags = modifiers()
    e?.setIntegerValueField(.mouseEventDeltaX, value: Int64((target.x - at.x).rounded()))
    e?.setIntegerValueField(.mouseEventDeltaY, value: Int64((target.y - at.y).rounded()))
    deliver(e)
  }
  defer {
    for k in Array(keys) { key(k, false) }
    for b in Array(buttons) { button(b, false) }
  }
  if let target {
    try emit(["ready":true,"input_target":["mode":"postToPid","pid":target.pid,"window":target.id,"helper_pid":getpid()] as [String:Any]])
  } else {try emit(["ready":true])}
  while let line = readLine() {
    guard let p = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else {
      break
    }
    guard AXIsProcessTrusted() && CGPreflightPostEventAccess() else {
      throw Failure.unavailable("Accessibility permission revoked")
    }
    if let usages = p["keys"] as? [Int], let names = p["buttons"] as? [String] {
      let next = Set(usages)
      let b = Set(names)
      suppressedButtons.formIntersection(b)
      for u in keys.subtracting(next).sorted() { key(u, false) }
      for u in next.subtracting(keys).sorted(by: >) { key(u, true) }
      for n in buttons.subtracting(b) { button(n, false) }
      for n in b.subtracting(buttons).subtracting(suppressedButtons) { button(n, true) }
    } else if let dx = p["dx"] as? Int, let dy = p["dy"] as? Int,
      let at = CGEvent(source: nil)?.location
    {
      inPicture = true
      move(CGPoint(x: at.x + CGFloat(dx), y: at.y + CGFloat(dy)), from: at)
    } else if let point = p["absolute"] as? [String: Double], let x = point["x"],
      let y = point["y"], (0...1).contains(x), (0...1).contains(y),
      let at = CGEvent(source: nil)?.location
    {
      let requested = p["display_id"] as? String
      if requested == nil {
        display = CGMainDisplayID()
      } else if requested != selectedID || CGDisplayIsActive(display) == 0 {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else {
          try emit(["error": "selected display unavailable"]); continue
        }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &ids, &count) == .success,
          let match = ids.prefix(Int(count)).first(where: { stableID($0) == requested })
        else {
          try emit(["error": "selected display disconnected"]); continue
        }
        display = match
      }
      selectedID = requested
      let r = CGDisplayBounds(display)
      guard let fw = (p["frame_width"] as? NSNumber)?.doubleValue,
        let fh = (p["frame_height"] as? NSNumber)?.doubleValue,
        fw > 0, fh > 0, r.width > 0, r.height > 0
      else { try emit(["error": "invalid capture bounds"]); continue }
      let scale = min(fw / r.width, fh / r.height)
      let w = r.width * scale, h = r.height * scale
      let u = (x * fw - (fw - w) / 2) / w, v = (y * fh - (fh - h) / 2) / h
      inPicture = (0...1).contains(u) && (0...1).contains(v)
      if inPicture || !buttons.isEmpty {
        move(
          CGPoint(
            x: r.minX + min(1, max(0, u)) * max(0, r.width - 1),
            y: r.minY + min(1, max(0, v)) * max(0, r.height - 1)), from: at)
      }
    } else if let wheel = p["wheel"] as? [String: Int],
      let dx = wheel["dx"], let dy = wheel["dy"], (-120...120).contains(dx),
      (-120...120).contains(dy)
    {
      guard inPicture else { try emit(["ok": true]); continue }
      let e = CGEvent(
        scrollWheelEvent2Source: source, units: .line, wheelCount: 2,
        wheel1: Int32(-dy), wheel2: Int32(-dx), wheel3: 0)
      e?.flags = modifiers()
      deliver(e)
    } else {
      try emit(["error": "unsupported input operation"])
      continue
    }
    try emit(["ok": true])
  }
}

let width = Int32(option("--width") ?? "320") ?? 0
let height = Int32(option("--height") ?? "180") ?? 0
let bitrate = Int(option("--bitrate") ?? "800000") ?? 0
let frameRate = Int32(option("--fps") ?? "60") ?? 0

let validProfile = width >= 16 && height >= 16 && width <= 3840 && height <= 2160
  && profileRates(width, height).contains(frameRate) && (100_000...120_000_000).contains(bitrate)
let hevc = option("--codec") == "hevc"
let codecType = hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264
let timedOutput = CommandLine.arguments.contains("--timed-output")
let encoderStats = timedOutput && CommandLine.arguments.contains("--encoder-stats")
let overlayTitle = "remoteDesktop Privacy Mask"
let stdout = FileHandle.standardOutput

// The encoder callback runs in presentation order because frame reordering is disabled.
func writeSample(_ sample: CMSampleBuffer, sourceNumber: UInt64, encodeNanos: UInt64) throws {
  guard let desc = CMSampleBufferGetFormatDescription(sample),
    let block = CMSampleBufferGetDataBuffer(sample)
  else { return }
  var access = Data()
  let prefix: [UInt8] = [0, 0, 0, 1]
  let attachments =
    CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[String: Any]]
  if (attachments?.first?[kCMSampleAttachmentKey_NotSync as String] as? Bool) != true {
    let getParameter = hevc ? CMVideoFormatDescriptionGetHEVCParameterSetAtIndex : CMVideoFormatDescriptionGetH264ParameterSetAtIndex
    var count = 0
    try checked(
      getParameter(
        desc, 0, nil, nil,
        &count, nil))
    for i in 0..<count {
      var ptr: UnsafePointer<UInt8>?
      var size = 0
      try checked(
        getParameter(
          desc, i, &ptr, &size,
          nil, nil))
      if let ptr {
        access.append(contentsOf: prefix)
        access.append(ptr, count: size)
      }
    }
  }
  var avcc = Data(count: CMBlockBufferGetDataLength(block))
  let status = avcc.withUnsafeMutableBytes { raw in
    CMBlockBufferCopyDataBytes(
      block, atOffset: 0, dataLength: raw.count, destination: raw.baseAddress!)
  }
  try checked(status)
  var pos = 0
  while pos + 4 <= avcc.count {
    let length = avcc[pos..<pos + 4].reduce(0) { ($0 << 8) | Int($1) }
    pos += 4
    guard length > 0 && length <= avcc.count - pos else {
      throw Failure.unavailable("invalid AVCC")
    }
    access.append(contentsOf: prefix)
    access.append(avcc[pos..<pos + length])
    pos += length
  }
  guard !access.isEmpty else { return }
  var length = UInt32(access.count).bigEndian
  var framed = Data()
  if timedOutput {
    var sequence = sourceNumber.bigEndian
    let time = CMTimeConvertScale(CMSampleBufferGetPresentationTimeStamp(sample), timescale: 1_000_000_000, method: .default)
    var pts = UInt64(max(time.value,0)).bigEndian
    withUnsafeBytes(of: &sequence) { framed.append(contentsOf: $0) }
    withUnsafeBytes(of: &pts) { framed.append(contentsOf: $0) }
  }
  if encoderStats {
    let size = CMVideoFormatDescriptionGetDimensions(desc)
    var nanos = encodeNanos.bigEndian
    var w = UInt32(size.width).bigEndian
    var h = UInt32(size.height).bigEndian
    withUnsafeBytes(of: &nanos) { framed.append(contentsOf: $0) }
    withUnsafeBytes(of: &w) { framed.append(contentsOf: $0) }
    withUnsafeBytes(of: &h) { framed.append(contentsOf: $0) }
  }
  withUnsafeBytes(of: &length) { framed.append(contentsOf: $0) }
  framed.append(access)
  try stdout.write(contentsOf: framed)
}

// Score actual content timestamps on a fixed-rate timeline. Small early samples
// survive compositor jitter. A missed interval cannot accumulate frame credit.
struct CaptureCadence {
  private let interval: Int64
  private var last: Int64?
  private var next: Int64?

  init(fps: Int32) {
    interval = (1_000_000_000 + Int64(fps) / 2) / Int64(fps)
  }

  mutating func accepts(_ pts: CMTime) -> Bool {
    guard pts.isNumeric else { return false }
    let now = CMTimeConvertScale(pts, timescale: 1_000_000_000, method: .default).value
    guard last.map({ now > $0 }) ?? true else { return false }
    if let deadline = next {
      guard now >= deadline - interval / 8 else { return false }
      next = (now >= deadline + interval ? now : deadline) + interval
    } else {
      next = now + interval
    }
    last = now
    return true
  }
}

func isSourceFrame(_ status: SCFrameStatus?, first: Bool) -> Bool {
  status == .complete || (first && status == .started)
}

final class Capture: NSObject, SCStreamOutput, SCStreamDelegate {
  var encoder: VTCompressionSession?
  private var sequence: UInt64 = 0
  private var sourceUnavailable = false
  private var cadence = CaptureCadence(fps: frameRate)
  func initialize() throws {
    let spec =
      [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder as String: true]
      as CFDictionary
    try checked(
      VTCompressionSessionCreate(
        allocator: nil, width: width, height: height, codecType: codecType,
        encoderSpecification: spec, imageBufferAttributes: nil, compressedDataAllocator: nil,
        outputCallback: nil, refcon: nil, compressionSessionOut: &encoder))
    guard let encoder else { throw Failure.unavailable("hardware encoder unavailable") }
    try checked(VTSessionSetProperties(encoder, propertyDictionary: videoProperties(codecType, frameRate, bitrate)))
    try checked(VTCompressionSessionPrepareToEncodeFrames(encoder))
  }
  func stream(_ stream: SCStream, didStopWithError error: Error) {
    let detail = error as NSError
    FileHandle.standardError.write(Data("capture stopped: \(detail.domain)/\(detail.code)\n".utf8))
    exit(4)
  }
  func stream(
    _ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType
  ) {
    if type == .audio {
      guard let description = CMSampleBufferGetFormatDescription(sample),
        let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee,
        asbd.mFormatID == kAudioFormatLinearPCM, asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0,
        asbd.mBitsPerChannel == 32, asbd.mChannelsPerFrame == 1, asbd.mSampleRate == 48000,
        let buffer = CMSampleBufferGetDataBuffer(sample)
      else { exit(6) }
      var floats = [Float](repeating: 0, count: CMBlockBufferGetDataLength(buffer) / 4)
      let status = floats.withUnsafeMutableBytes { raw in
        CMBlockBufferCopyDataBytes(
          buffer, atOffset: 0, dataLength: raw.count, destination: raw.baseAddress!)
      }
      guard status == noErr else { exit(6) }
      let pcm = floats.map { Int16(max(-1, min(1, $0)) * 32767).littleEndian }
      do { try stdout.write(contentsOf: pcm.withUnsafeBytes { Data($0) }) } catch { exit(3) }
      return
    }
    guard type == .screen else { return }
    if let attachments = CMSampleBufferGetSampleAttachmentsArray(
      sample, createIfNecessary: false) as? [[SCStreamFrameInfo:Any]],
      let raw = attachments.first?[.status] as? Int {
      let status = SCFrameStatus(rawValue: raw)
      if status == .blank || status == .suspended || status == .stopped {
        sourceUnavailable = true
        return
      }
      guard isSourceFrame(status, first: sequence == 0) else { return }
    }
    sourceUnavailable = false
    encodeVideoSample(sample)
  }

  // A static surface may have no damage during a stream handoff. Obtain one
  // real sample from the identical approved filter. Live samples win races.
  @available(macOS 14.0, *)
  func primeVideo(filter: SCContentFilter, config: SCStreamConfiguration, queue: DispatchQueue) {
    queue.asyncAfter(deadline: .now() + .milliseconds(850)) { [weak self] in
      guard let self, self.sequence == 0, !self.sourceUnavailable else { return }
      SCScreenshotManager.captureSampleBuffer(contentFilter: filter, configuration: config) { [weak self] sample, _ in
        guard let sample else { return }
        queue.async { [weak self] in
          guard let self, self.sequence == 0, !self.sourceUnavailable else { return }
          self.encodeVideoSample(sample)
        }
      }
    }
  }

  func stopVideo() {
    sourceUnavailable = true
    if let encoder { VTCompressionSessionInvalidate(encoder) }
    encoder = nil
  }

  private func encodeVideoSample(_ sample: CMSampleBuffer) {
    guard let image = CMSampleBufferGetImageBuffer(sample), let encoder else { return }
    let pts = CMSampleBufferGetPresentationTimeStamp(sample)
    guard cadence.accepts(pts) else { return }
    sequence += 1
    var flags = VTEncodeInfoFlags()
    let number = sequence
    let submitted = DispatchTime.now().uptimeNanoseconds
    let status = VTCompressionSessionEncodeFrame(
      encoder, imageBuffer: image,
      presentationTimeStamp: pts,
      duration: CMTime(value: 1, timescale: frameRate), frameProperties: nil,
      infoFlagsOut: &flags,
      outputHandler: { status, _, encoded in
        let elapsed = DispatchTime.now().uptimeNanoseconds - submitted
        guard status == noErr else {
          FileHandle.standardError.write(Data("VideoToolbox encode callback \(status)\n".utf8))
          exit(5)
        }
        guard let encoded else { return }
        do { try writeSample(encoded, sourceNumber: number, encodeNanos: elapsed) } catch { exit(3) }
      })
    if status != noErr { FileHandle.standardError.write(Data("VTCompressionSessionEncodeFrame \(status)\n".utf8)); exit(5) }
    // Startup must not depend on a second content change to release the IDR.
    if sequence == 1 {
      let flushed = VTCompressionSessionCompleteFrames(encoder, untilPresentationTimeStamp: pts)
      if flushed != noErr { FileHandle.standardError.write(Data("VideoToolbox initial frame flush failed\n".utf8)); exit(5) }
    }
  }
}

// Keep the test source changing even when WindowServer reduces the refresh rate
// of an autonomous Core Animation animation after a capture pipeline is replaced.
@MainActor final class MotionFixtureView: NSView {
  private var clock: DispatchSourceTimer?
  var wallpaper: NSImage?
  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    clock?.cancel()
    clock = nil
    guard window != nil else { return }
    let timer = DispatchSource.makeTimerSource(queue: .main)
    timer.schedule(deadline: .now(), repeating: .nanoseconds(16_666_667), leeway: .microseconds(500))
    timer.setEventHandler { [weak self] in self?.needsDisplay = true }
    timer.resume()
    clock = timer
  }
  override func draw(_ dirtyRect: NSRect) {
    if let image = wallpaper {
      let scale = max(bounds.width / image.size.width, bounds.height / image.size.height)
      let size = NSSize(width: image.size.width * scale, height: image.size.height * scale)
      image.draw(in: NSRect(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2,
                            width: size.width, height: size.height), from: .zero,
                 operation: .copy, fraction: 1)
      let track = NSRect(x: 24, y: 20, width: 98, height: 3)
      NSColor.black.withAlphaComponent(0.36).setFill()
      NSBezierPath(roundedRect: track, xRadius: 1.5, yRadius: 1.5).fill()
      let phase = ProcessInfo.processInfo.systemUptime.truncatingRemainder(dividingBy: 8) / 8
      NSColor.white.withAlphaComponent(0.85).setFill()
      NSRect(x: track.minX, y: track.minY, width: max(2, track.width * phase), height: track.height).fill()
      return
    }
    NSColor.systemBlue.setFill()
    bounds.fill()
    let phase = ProcessInfo.processInfo.systemUptime.truncatingRemainder(dividingBy: 2.6) / 1.3
    let x = (1 - abs(phase - 1)) * (bounds.width - 48)
    NSColor.systemYellow.setFill()
    NSRect(x:x,y:0,width:48,height:bounds.height).fill()
  }
}
// The photo fixture reads one product asset from this helper's own application bundle.
@MainActor func fixtureWallpaper() -> NSImage? {
  guard let helper = Bundle.main.executableURL?.resolvingSymlinksInPath() else { return nil }
  let folder = helper.deletingLastPathComponent()
  let contents = folder.deletingLastPathComponent()
  guard folder.lastPathComponent == "Helpers", contents.lastPathComponent == "Contents",
        contents.deletingLastPathComponent().pathExtension == "app" else { return nil }
  let resource = "Frameworks/App.framework/Resources/flutter_assets/assets/images/device_wallpaper.jpg"
  guard let image = NSImage(contentsOf: contents.appendingPathComponent(resource)),
        image.isValid, image.size.width > 0, image.size.height > 0 else { return nil }
  return image
}
@MainActor func makeFixtureWindow(wallpaper: NSImage? = nil) -> NSWindow {
  let app = NSApplication.shared
  app.setActivationPolicy(.accessory)
  app.finishLaunching()
  let rect = NSRect(x: 48, y: 48, width: wallpaper == nil ? 320 : 960,
                    height: wallpaper == nil ? 180 : 540)
  let w = NSWindow(contentRect: rect, styleMask: [.titled], backing: .buffered, defer: false)
  w.title = "remoteDesktop capture fixture"
  w.backgroundColor = .systemBlue
  w.makeKeyAndOrderFront(nil)
  w.orderFrontRegardless()
  w.displayIfNeeded()
  let view = MotionFixtureView(frame: NSRect(origin: .zero, size: rect.size))
  view.wallpaper = wallpaper
  w.contentView = view
  return w
}

@main
struct Main {
  @MainActor static func main() async {
    // A broken RPC pipe must unwind through input/mute restoration.
    signal(SIGPIPE, SIG_IGN)
    do {
      if CommandLine.arguments.contains("--input-diagnostic-window") {try openInputTestWindow();return}
      if CommandLine.arguments.contains("--input-diagnostic") {try inputLoop(diagnostic:true);return}
      if let kind=option("--request-permission") {
        if kind=="screen" && !CGPreflightScreenCaptureAccess() {_ = CGRequestScreenCaptureAccess()}
        if kind=="input" && !AXIsProcessTrusted() {_ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String:true] as CFDictionary)}
        if kind=="input" && AXIsProcessTrusted() && !CGPreflightPostEventAccess() {_ = CGRequestPostEventAccess()}
      }
      if CommandLine.arguments.contains("--permissions") || option("--request-permission") != nil {
        try emit([
          "scoped_input":true, "pid":getpid(), "screen": CGPreflightScreenCaptureAccess(),
          "mute": (try? muteControl()) != nil, "privacy": !NSScreen.screens.isEmpty,
          "input": AXIsProcessTrusted() && CGPreflightPostEventAccess(),
        ]); return
      }
      if CommandLine.arguments.contains("--input") {
        guard ProcessInfo.processInfo.environment["RD_DIAGNOSTIC_OWNER_PID"] == nil else {throw Failure.unavailable("diagnostic requires PID-directed mode")}
        try inputLoop()
        return
      }
      if CommandLine.arguments.contains("--mute") {
        try muteLease()
        return
      }
    } catch {
      FileHandle.standardError.write(Data("\(error)\n".utf8))
      exit(2)
    }
    let parent = getppid()
    guard parent != 1 else { exit(0) }
    let owner = DispatchSource.makeProcessSource(
      identifier: parent, eventMask: .exit, queue: .global())
    owner.setEventHandler { exit(0) }
    owner.resume()
    defer { owner.cancel() }
    do {
      if CommandLine.arguments.contains("--preflight") {
        let list = displays()
        let found = list.contains { d in
          option("--display").map { $0 == d["display_id"] as? String }
            ?? (d["primary"] as? Bool == true)
        }
        let screen = CGPreflightScreenCaptureAccess() && found
        var result: [String: Any] = ["screen": screen]
        if option("--width") != nil || option("--height") != nil {
          result["codec"] = hevc ? "hevc" : "h264"
          result["supported"] =
            screen && validProfile && hardware(codecType, width, height, frameRate, bitrate)
        }
        try emit(result)
        return
      }
      if CommandLine.arguments.contains("--displays") {
        try emit(["displays": displays()])
        return
      }
      if CommandLine.arguments.contains("--probe") {
        var caps: [[String: Any]] = []
        for (w, h) in probeModes {
          for (name, codec) in [("h264", kCMVideoCodecType_H264), ("hevc", kCMVideoCodecType_HEVC)]
          {
            for rate in profileRates(w, h) {
              caps.append([
                "width": w, "height": h, "fps": rate, "codec": name,
                "hardware": hardware(codec, w, h, rate, probeBitrate(w, rate)), "throughput_measured": false,
              ])
            }
          }
        }
        try emit([
          "backend": "VideoToolbox", "screen": CGPreflightScreenCaptureAccess(),
          "input": AXIsProcessTrusted() && CGPreflightPostEventAccess(), "formats": caps,
        ])
        return
      }
      guard validProfile
      else { throw Failure.unavailable("invalid profile") }
      if CommandLine.arguments.contains("--privacy") {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        func masks() -> [NSWindow] {
          NSScreen.screens.map { screen -> NSWindow in
            let window = NSWindow(
              contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
            window.title = overlayTitle
            window.level = .screenSaver
            window.backgroundColor = .black
            window.isOpaque = true
            window.sharingType = .none
            window.ignoresMouseEvents = true
            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            window.orderFrontRegardless()
            return window
          }
        }
        var windows = masks()
        let subscription = NotificationCenter.default.addObserver(
          forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { _ in
          MainActor.assumeIsolated {
            windows.forEach { $0.orderOut(nil) }
            windows = masks()
          }
        }
        defer { NotificationCenter.default.removeObserver(subscription) }
        guard !windows.isEmpty else { throw Failure.unavailable("no displays") }
        DispatchQueue.global().async {
          _ = readLine()
          exit(0)
        }
        try emit(["ready": true])
        withExtendedLifetime(windows) { app.run() }
        return
      }
      guard CGPreflightScreenCaptureAccess() else {
        throw Failure.unavailable("Screen Recording permission required")
      }
      let activity = ProcessInfo.processInfo.beginActivity(
        options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
        reason: "Streaming an approved desktop session")
      defer { ProcessInfo.processInfo.endActivity(activity) }
      let audio = CommandLine.arguments.contains("--audio")
      let fixture = CommandLine.arguments.contains("--fixture-window")
      if CommandLine.arguments.contains("--fixture-owner") {
        let wantsPhoto = CommandLine.arguments.contains("--fixture-wallpaper")
        let photo = wantsPhoto ? fixtureWallpaper() : nil
        let window = makeFixtureWindow(wallpaper: photo)
        var result: [String: Any] = ["window_id": window.windowNumber]
        if wantsPhoto { result["fixture_source"] = photo == nil ? "pattern" : "wallpaper" }
        try emit(result)
        DispatchQueue.global().async {
          _ = readLine()
          exit(0)
        }
        withExtendedLifetime(window) { NSApp.run() }
        return
      }
      let fixtureOwner = ProcessInfo.processInfo.environment["RD_SCREEN_FIXTURE_PID"]
      let fixtureID = ProcessInfo.processInfo.environment["RD_SCREEN_FIXTURE_ID"]
      let window = fixture && fixtureOwner == nil && fixtureID == nil ? makeFixtureWindow() : nil
      var targetID: CGWindowID?
      var targetPID: pid_t?
      if fixture {
        if let window {
          targetID = CGWindowID(window.windowNumber)
          targetPID = getpid()
        } else {
          guard let owner = fixtureOwner.flatMap(pid_t.init),
            let id = fixtureID.flatMap(CGWindowID.init),
            let exe = NSRunningApplication(processIdentifier: owner)?.executableURL,
            exe.resolvingSymlinksInPath() == Bundle.main.executableURL?.resolvingSymlinksInPath()
          else { throw Failure.unavailable("invalid test fixture owner") }
          targetID = id
          targetPID = owner
        }
      }
      func isTarget(_ window: SCWindow) -> Bool {
        window.windowID == targetID && window.owningApplication?.processID == targetPID
          && window.title == "remoteDesktop capture fixture"
      }
      var content = try await SCShareableContent.excludingDesktopWindows(
        false, onScreenWindowsOnly: !fixture)
      if fixture {
        for _ in 0..<12 where !content.windows.contains(where: isTarget) {
          try await Task.sleep(nanoseconds: 100_000_000)
          content = try await SCShareableContent.excludingDesktopWindows(
            false, onScreenWindowsOnly: false)
        }
      }
      guard
        let display = content.displays.first(where: { display in
          option("--display").map { stableID(display.displayID) == $0 }
            ?? (display.displayID == CGMainDisplayID())
        })
      else { throw Failure.unavailable("selected display unavailable") }
      func desktopFilter(_ content: SCShareableContent) throws -> SCContentFilter {
        guard let current = content.displays.first(where: { $0.displayID == display.displayID })
        else { throw Failure.unavailable("selected display disconnected") }
        let helper = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
        let allowed = content.applications.filter { app in
          guard let exe = NSRunningApplication(processIdentifier: app.processID)?.executableURL
          else { return false }
          return exe.resolvingSymlinksInPath() != helper
        }
        return SCContentFilter(display: current, including: allowed, exceptingWindows: [])
      }
      let filter: SCContentFilter
      if fixture {
        guard let target = content.windows.first(where: isTarget)
        else { throw Failure.unavailable("test window unavailable") }
        filter = SCContentFilter(desktopIndependentWindow: target)
      } else {
        filter = try desktopFilter(content)
      }
      let config = SCStreamConfiguration()
      config.width = Int(width)
      config.height = Int(height)
      // Leave 3.3% scheduling headroom so small compositor timing variations
      // do not skip an entire display refresh. CaptureCadence caps actual input.
      config.minimumFrameInterval = CMTime(value: 1, timescale: frameRate + frameRate / 30)
      config.scalesToFit = true
      if !fixture && !audio {
        let bounds = CGDisplayBounds(display.displayID)
        guard bounds.width > 0, bounds.height > 0 else { throw Failure.unavailable("invalid display bounds") }
        let scale = min(CGFloat(width)/bounds.width, CGFloat(height)/bounds.height)
        let w = bounds.width * scale, h = bounds.height * scale
        config.destinationRect = CGRect(x:(CGFloat(width)-w)/2,y:(CGFloat(height)-h)/2,width:w,height:h)
      }
      if #available(macOS 14.0, *) { config.preservesAspectRatio = true }
      config.queueDepth = 3
      config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
      config.capturesAudio = audio
      config.sampleRate = 48000
      config.channelCount = 1
      let capture = Capture()
      if !audio { try capture.initialize() }
      let stream = SCStream(filter: filter, configuration: config, delegate: capture)
      let sampleQueue = DispatchQueue(label: "rd.screen", qos: .userInitiated)
      try stream.addStreamOutput(
        capture, type: audio ? .audio : .screen, sampleHandlerQueue: sampleQueue)
      // The header precedes all media callbacks, including synchronous startup callbacks.
      try stdout.write(contentsOf: Data((audio ? "RDA1" : (encoderStats ? "RDS3" : (timedOutput ? "RDS2":"RDS1"))).utf8))
      try await stream.startCapture()
      if #available(macOS 14.0, *), !audio {
        capture.primeVideo(filter: filter, config: config, queue: sampleQueue)
      }
      if CommandLine.arguments.contains("--watch-stdin") {
        Task { @MainActor in
          await withCheckedContinuation { ended in
            DispatchQueue.global().async { _ = readLine(); ended.resume() }
          }
          try? await stream.stopCapture()
          sampleQueue.sync { capture.stopVideo() }
          exit(0)
        }
      }
      var pids = Set(NSWorkspace.shared.runningApplications.map(\.processIdentifier))
      while !Task.isCancelled {
        if !fixture {
          let running = Set(NSWorkspace.shared.runningApplications.map(\.processIdentifier))
          if pids != running {
            let latest = try await SCShareableContent.excludingDesktopWindows(
              false, onScreenWindowsOnly: true)
            try await stream.updateContentFilter(desktopFilter(latest))
            pids = running
          }
        }
        withExtendedLifetime((window, stream, capture)) {}
        try await Task.sleep(nanoseconds: 1_000_000_000)
      }
    } catch {
      FileHandle.standardError.write(Data("CAPABILITY_UNAVAILABLE \(error)\n".utf8))
      exit(2)
    }
  }
}
