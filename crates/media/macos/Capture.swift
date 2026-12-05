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
    // Use the oriented WindowServer backing surface; scaled desktops may differ
    // from both the panel's manufactured resolution and its layout in points.
    let pixels = screen.convertRectToBacking(NSRect(origin: .zero, size: screen.frame.size)).size
    let pixelWidth = Int(pixels.width.rounded()), pixelHeight = Int(pixels.height.rounded())
    let rotated = Int(CGDisplayRotation(id).rounded()) % 180 != 0
    let modes = CGDisplayCopyAllDisplayModes(id, [kCGDisplayShowDuplicateLowResolutionModes:true] as CFDictionary) as? [CGDisplayMode] ?? []
    var captureSizes = [["width": pixelWidth, "height": pixelHeight]]
    for mode in modes {
      let w = rotated ? mode.pixelHeight : mode.pixelWidth
      let h = rotated ? mode.pixelWidth : mode.pixelHeight
      let size = ["width": w, "height": h]
      // Keep the desktop aspect ratio and never advertise compositor upscaling.
      guard w <= pixelWidth, h <= pixelHeight, nativeRaster(Int32(w), Int32(h)),
            abs(Double(w * pixelHeight) / Double(h * pixelWidth) - 1) < 0.005,
            !captureSizes.contains(size) else { continue }
      captureSizes.append(size)
    }
    captureSizes.sort { ($0["width"] ?? 0) > ($1["width"] ?? 0) }
    let name = screen.localizedName
    let hint = ["virtual", "dummy", "airplay", "虚拟"].contains { name.lowercased().contains($0) }
    return [
      "display_id": uuid, "name": name, "primary": id == CGMainDisplayID(),
      "width": pixelWidth, "height": pixelHeight,
      "pixel_width": pixelWidth, "pixel_height": pixelHeight, "hidpi": screen.backingScaleFactor > 1,
      "capture_sizes": captureSizes,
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
func nativeRaster(_ w: Int32, _ h: Int32) -> Bool {
  (180...4096).contains(w) && (180...4096).contains(h) && w.isMultiple(of: 2)
    && h.isMultiple(of: 2) && Int64(w) * Int64(h) <= 3840 * 2160
}
func nativeRate(_ w: Int32, _ h: Int32, _ fps: Int32) -> Bool {
  nativeRaster(w,h) && (24...240).contains(fps)
    && Int64(w) * Int64(h) * Int64(fps) <= 3840 * 2160 * 144
}
func retinaRate(_ w: Int32, _ h: Int32, _ fps: Int32) -> Bool {
  hevc && !nativeRaster(w,h) && (180...5120).contains(w) && (180...5120).contains(h)
    && w.isMultiple(of: 2) && h.isMultiple(of: 2)
    && Int64(w) * Int64(h) <= 5120 * 2880 && (24...60).contains(fps)
}
func displayRates(_ w: Int32, _ h: Int32, _ hz: Double) -> [Int32] {
  var rates = Set(profileRates(w,h) + [30,60])
  if (24...240).contains(hz.rounded()) { rates.insert(Int32(hz.rounded())) }
  return rates.filter {
    (nativeRate(w,h,$0) || retinaRate(w,h,$0)) && (hz == 0 || hz + max(0.1, Double($0) / 1000) >= Double($0))
  }.sorted(by: >)
}
func profileRates(_ w: Int32, _ h: Int32) -> [Int32] {
  switch (w, h) {
  case (1920, 1080), (2560, 1440): return [60, 30, 90, 120, 144, 240]
  case (3840, 2160): return [60, 30, 90, 120, 144]
  case (2560, 1600), (2880, 1800), (3440, 1440): return [60, 120, 144]
  default: return [60, 30] // Standalone callers can also use custom raster sizes.
  }
}
func probeBitrate(_ w: Int32, _ h: Int32, _ fps: Int32) -> Int {
  let base: Int
  switch w {
  case 3840: base = 45_000_000
  case 3440: base = 34_000_000
  case 2880: base = 32_000_000
  case 2560: base = 28_000_000
  case 1920: base = 18_000_000
  case 320: base = 800_000
  default: base = max(100_000, Int(w) * Int(h) * 45_000_000 / (3840 * 2160))
  }
  return min(150_000_000, base * Int(max(60, fps)) / 60)
}
func videoProperties(_ codec: CMVideoCodecType, _ fps: Int32, _ bps: Int) -> CFDictionary {
  let properties: [CFString: Any] = [
    kVTCompressionPropertyKey_RealTime: true,
    kVTCompressionPropertyKey_AllowFrameReordering: false,
    kVTCompressionPropertyKey_ProfileLevel: codec == kCMVideoCodecType_HEVC ? kVTProfileLevel_HEVC_Main_AutoLevel : kVTProfileLevel_H264_Baseline_AutoLevel,
    kVTCompressionPropertyKey_ExpectedFrameRate: fps,
    kVTCompressionPropertyKey_MaxKeyFrameInterval: fps * 2,
    kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration: 2,
    kVTCompressionPropertyKey_AverageBitRate: bps,
  ]
  return properties as CFDictionary
}
// The C API writes a retained CF object through a raw pointer.
func copyVTProperty(_ session: VTCompressionSession, _ key: CFString) throws -> AnyObject? {
  var retained: Unmanaged<AnyObject>?
  try checked(VTSessionCopyProperty(session, key:key, allocator:nil, valueOut:&retained))
  return retained?.takeRetainedValue()
}
// Bound an individual refresh burst on encoders which expose the optional
// hard window limit. AverageBitRate alone allows a multi-second IDR burst.
func limitEncoderBurst(_ session: VTCompressionSession, _ bps: Int) {
  let window = 0.4
  let bytes = max(2048, Int(Double(bps) * 1.25 * window / 8))
  let bounds = [NSNumber(value: bytes), NSNumber(value: window)] as CFArray
  _ = VTSessionSetProperty(session, key: kVTCompressionPropertyKey_DataRateLimits, value: bounds)
}
func encoderSession(_ codec: CMVideoCodecType, _ w: Int32, _ h: Int32, _ fps: Int32,
                    _ bps: Int) throws -> VTCompressionSession {
  var session: VTCompressionSession?
  let result = VTCompressionSessionCreate(
    allocator: nil, width: w, height: h, codecType: codec,
    encoderSpecification: [
      kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true
    ] as CFDictionary,
    imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil, refcon: nil,
    compressionSessionOut: &session)
  try checked(result)
  guard let session else { throw Failure.unavailable("hardware encoder unavailable") }
  do {
    try checked(VTSessionSetProperties(session, propertyDictionary: videoProperties(codec, fps, bps)))
    // Prevent lookahead on hardware that supports this optional control.
    // LowLatencyRateControl forces a High profile, incompatible with our H264 Baseline SDP.
    _ = VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxFrameDelayCount, value: 0 as CFNumber)
    limitEncoderBurst(session, bps)
    try checked(VTCompressionSessionPrepareToEncodeFrames(session))
    let actual = try copyVTProperty(session, kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder)
    guard (actual as? Bool) == true else { throw Failure.unavailable("hardware encoder not active") }
    let configured = try copyVTProperty(session, kVTCompressionPropertyKey_AverageBitRate)
    guard (configured as? NSNumber)?.intValue == bps else { throw Failure.unavailable("hardware bitrate not applied") }
    return session
  } catch {
    VTCompressionSessionInvalidate(session)
    throw error
  }
}
// A codec missing from the system inventory cannot supply the required hardware
// encoder. A missing per-encoder hardware flag is inconclusive on older OSes;
// keep that codec for the exact session creation probe.
func hardwareEncoderCandidates() -> [String]? {
  var list: CFArray?
  guard VTCopyVideoEncoderList(nil, &list) == noErr,
        let encoders = list as? [[String:Any]] else { return nil }
  let codecs = [("hevc", kCMVideoCodecType_HEVC), ("h264", kCMVideoCodecType_H264)]
  return codecs.compactMap { (name, type) in
    let possible = encoders.contains { row in
      (row[kVTVideoEncoderList_CodecType as String] as? NSNumber)?.uint32Value == type &&
        (row[kVTVideoEncoderList_IsHardwareAccelerated as String] as? Bool) != false
    }
    return possible ? name : nil
  }
}
func hardwareEvidence(_ codec: CMVideoCodecType, _ w: Int32, _ h: Int32, _ fps: Int32,
                      _ bps: Int) -> [String:Any]? {
  guard let session = try? encoderSession(codec,w,h,fps,bps) else { return nil }
  defer {VTCompressionSessionInvalidate(session)}
  var evidence: [String:Any] = ["hardware":true]
  for (field,key) in [("target_bitrate",kVTCompressionPropertyKey_AverageBitRate),
                      ("max_frame_delay",kVTCompressionPropertyKey_MaxFrameDelayCount),
                      ("real_time",kVTCompressionPropertyKey_RealTime),
                      ("reordering",kVTCompressionPropertyKey_AllowFrameReordering)] {
    if let number = (try? copyVTProperty(session,key)) as? NSNumber {evidence[field] = number}
  }
  return evidence
}
func hardware(_ codec: CMVideoCodecType, _ w: Int32, _ h: Int32, _ fps: Int32, _ bps: Int) -> Bool {
  hardwareEvidence(codec,w,h,fps,bps) != nil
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
      if let point = lastPoint { e?.location = point }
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

let hevc = option("--codec") == "hevc"
let validProfile = (nativeRate(width,height,frameRate) || retinaRate(width,height,frameRate))
  && (100_000...150_000_000).contains(bitrate)
let codecType = hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264
let timedOutput = CommandLine.arguments.contains("--timed-output")
let encoderStats = timedOutput && CommandLine.arguments.contains("--encoder-stats")
let captureTiming = encoderStats && CommandLine.arguments.contains("--capture-timing")
let overlayTitle = "remoteDesktop Privacy Mask"
let stdout = FileHandle.standardOutput

// The encoder callback runs in presentation order because frame reordering is disabled.
func writeSample(_ sample: CMSampleBuffer, sourceNumber: UInt64, encodeNanos: UInt64,
                 captureDeliveryNanos: UInt64?) throws {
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
    if captureTiming {
      var delivery = (captureDeliveryNanos ?? UInt64.max).bigEndian
      withUnsafeBytes(of: &delivery) { framed.append(contentsOf: $0) }
    }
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

// After setup, mutable capture state and all encoder commands are confined to sampleQueue.
final class Capture: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
  var encoder: VTCompressionSession?
  private var sequence: UInt64 = 0
  private var sourceUnavailable = false
  private var cadence = CaptureCadence(fps: frameRate)
  private var limit = frameRate
  private var needsKeyframe = true
  private var recoveryFilter: SCContentFilter?
  private var recoveryConfig: SCStreamConfiguration?
  private var snapshotPending = false

  // Accessed only from the stream's sample queue.
  func setFilter(_ filter: SCContentFilter, config: SCStreamConfiguration) {
    recoveryFilter = filter
    recoveryConfig = config
  }

  func command(_ line: String, queue: DispatchQueue) {
    if line == "keyframe" {
      needsKeyframe = true
      if #available(macOS 14.0, *) {
        freshSample(queue: queue)
      }
      return
    }
    let parts = line.split(separator: " ")
    guard parts.count == 3, parts[0] == "rate", let rate = Int(parts[1]),
          let fps = Int32(parts[2]), (100_000...150_000_000).contains(rate),
          fps > 0 && fps <= frameRate, let encoder else { return }
    let status = VTSessionSetProperty(encoder, key: kVTCompressionPropertyKey_AverageBitRate, value: rate as CFNumber)
    let applied = (try? copyVTProperty(encoder, kVTCompressionPropertyKey_AverageBitRate)) as? NSNumber
    let ok = status == noErr && applied?.intValue == rate
    if ok { limitEncoderBurst(encoder, rate) }
    if ok && fps != limit {
      _ = VTSessionSetProperty(encoder, key:kVTCompressionPropertyKey_ExpectedFrameRate, value:fps as CFNumber)
      cadence = CaptureCadence(fps: fps)
      limit = fps
    }
    let result = ok ? "ok" : "error"
    FileHandle.standardError.write(Data("RDC1 rate \(rate) \(result)\n".utf8))
  }

  @available(macOS 14.0, *)
  private func freshSample(queue: DispatchQueue) {
    guard !snapshotPending, !sourceUnavailable, let filter = recoveryFilter,
          let config = recoveryConfig else { return }
    let previous = sequence
    snapshotPending = true
    SCScreenshotManager.captureSampleBuffer(contentFilter: filter, configuration: config) { [weak self] sample, _ in
      queue.async { [weak self] in
        guard let self else { return }
        self.snapshotPending = false
        guard let sample, self.recoveryFilter === filter, self.sequence == previous,
              !self.sourceUnavailable else { return }
        self.encodeVideoSample(sample)
      }
    }
  }
  func initialize() throws {
    encoder = try encoderSession(codecType, width, height, frameRate, bitrate)
  }
  func stream(_ stream: SCStream, didStopWithError error: Error) {
    let detail = error as NSError
    FileHandle.standardError.write(Data("capture stopped: \(detail.domain)/\(detail.code)\n".utf8))
    // The user or OS explicitly ended the share. The host must not reopen it.
    if detail.domain == SCStreamErrorDomain {
      let code = detail.code
      if code == SCStreamError.Code.userStopped.rawValue || code == SCStreamError.Code.userDeclined.rawValue {
        exit(77)
      }
      if #available(macOS 15.0, *), code == SCStreamError.Code.systemStoppedStream.rawValue {
        exit(77)
      }
    }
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
  func primeVideo(queue: DispatchQueue) {
    for delay in [650, 1600, 3400] {
      queue.asyncAfter(deadline: .now() + .milliseconds(delay)) { [weak self] in
        guard let self, self.sequence == 0 else { return }
        self.freshSample(queue: queue)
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
    guard CVPixelBufferGetWidth(image) == Int(width), CVPixelBufferGetHeight(image) == Int(height) else {
      FileHandle.standardError.write(Data("ScreenCaptureKit surface does not match negotiated pixel dimensions\n".utf8))
      exit(5)
    }
    let pts = CMSampleBufferGetPresentationTimeStamp(sample)
    guard cadence.accepts(pts) else { return }
    sequence += 1
    var flags = VTEncodeInfoFlags()
    let number = sequence
    var delivery: UInt64?
    if captureTiming,
       let metadata = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo:Any]],
       let ticks = (metadata.first?[.displayTime] as? NSNumber)?.uint64Value {
      let now = mach_absolute_time()
      if ticks > 0 && now >= ticks {
        let elapsed = CMClockMakeHostTimeFromSystemUnits(now - ticks)
        delivery = UInt64(max(0, CMTimeConvertScale(elapsed, timescale: 1_000_000_000, method: .default).value))
      }
    }
    let captureDelivery = delivery
    let submitted = DispatchTime.now().uptimeNanoseconds
    let force = needsKeyframe
    needsKeyframe = false
    let properties = force ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
    let status = VTCompressionSessionEncodeFrame(
      encoder, imageBuffer: image,
      presentationTimeStamp: pts,
      duration: CMTime(value: 1, timescale: limit), frameProperties: properties,
      infoFlagsOut: &flags,
      outputHandler: { status, _, encoded in
        let elapsed = DispatchTime.now().uptimeNanoseconds - submitted
        guard status == noErr else {
          FileHandle.standardError.write(Data("VideoToolbox encode callback \(status)\n".utf8))
          exit(5)
        }
        guard let encoded else { return }
        do { try writeSample(encoded, sourceNumber: number, encodeNanos: elapsed,
                             captureDeliveryNanos: captureDelivery) } catch { exit(3) }
      })
    if status != noErr { FileHandle.standardError.write(Data("VTCompressionSessionEncodeFrame \(status)\n".utf8)); exit(5) }
    // Startup must not depend on a second content change to release the IDR.
    if force {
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
  var pixelChart = false
  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    clock?.cancel()
    clock = nil
    guard window != nil, !CommandLine.arguments.contains("--fixture-still") else { return }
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
    if pixelChart, let backing = window?.backingScaleFactor {
      // A logical-point capture erases these alternating single-backing-pixel
      // columns. Sample the centre of the decoded frame to check native detail.
      let patch = NSRect(x: bounds.midX - 64, y: bounds.midY - 32, width: 128, height: 64)
      NSColor.black.setFill()
      patch.fill()
      NSColor.white.setFill()
      let stride = 1 / backing
      for column in 0..<Int(patch.width * backing / 2) {
        NSRect(x: patch.minX + 2 * CGFloat(column) * stride, y: patch.minY,
               width: stride, height: patch.height).fill()
      }
    }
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
@MainActor func makeFixtureWindow(wallpaper: NSImage? = nil, pixelScreen: NSScreen? = nil) -> NSWindow {
  let app = NSApplication.shared
  app.setActivationPolicy(.accessory)
  app.finishLaunching()
  let rect = pixelScreen?.frame ?? NSRect(x: 48, y: 48, width: wallpaper == nil ? 320 : 960,
                                         height: wallpaper == nil ? 180 : 540)
  let w = NSWindow(contentRect: rect, styleMask: pixelScreen == nil ? [.titled] : [.borderless],
                   backing: .buffered, defer: false)
  w.title = "remoteDesktop capture fixture"
  w.backgroundColor = .systemBlue
  if pixelScreen != nil {
    w.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)))
    w.ignoresMouseEvents = true
    w.orderBack(nil)
  } else {
    w.makeKeyAndOrderFront(nil)
    w.orderFrontRegardless()
  }
  w.displayIfNeeded()
  let view = MotionFixtureView(frame: NSRect(origin: .zero, size: rect.size))
  view.wallpaper = wallpaper
  view.pixelChart = pixelScreen != nil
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
        var result: [String: Any] = [
          "scoped_input":true, "pid":getpid(), "screen": CGPreflightScreenCaptureAccess(),
          "mute": (try? muteControl()) != nil, "privacy": !NSScreen.screens.isEmpty,
          "input": AXIsProcessTrusted() && CGPreflightPostEventAccess(),
        ]
        if CommandLine.arguments.contains("--encoder-inventory"), let codecs = hardwareEncoderCandidates() {
          result["encoder_candidates"] = codecs
        }
        try emit(result); return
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
          let evidence = screen && validProfile ? hardwareEvidence(codecType,width,height,frameRate,bitrate) : nil
          result["supported"] = evidence != nil
          result["hardware"] = evidence != nil
          result["encoder"] = evidence
        }
        try emit(result)
        return
      }
      if CommandLine.arguments.contains("--displays") {
        try emit(["displays": displays()])
        return
      }
      if CommandLine.arguments.contains("--native-formats") {
        var formats: [[String: Int]] = []
        func add(_ w:Int, _ h:Int, _ fps:Int) {
          let f = ["width":w,"height":h,"fps":fps]
          guard formats.count < 64, !formats.contains(f), nativeRate(Int32(w),Int32(h),Int32(fps)) || retinaRate(Int32(w),Int32(h),Int32(fps)),
                hardware(codecType,Int32(w),Int32(h),Int32(fps),probeBitrate(Int32(w),Int32(h),Int32(fps))) else {return}
          formats.append(f)
        }
        let screens = displays()
        // Reserve a place for every connected screen's active backing raster before alternates.
        for nativeOnly in [true,false] {
          if !nativeOnly {
            // These are codec capabilities for a prospective mirror. A live
            // capture still needs a real system surface at the selected mode.
            for raw in (option("--viewer-modes") ?? "").split(separator:",").prefix(8) {
              let parts = raw.split(whereSeparator: {$0 == "x" || $0 == "@"})
              guard parts.count == 3, let w=Int32(parts[0]), let h=Int32(parts[1]),
                    let rate=Int32(parts[2]), nativeRaster(w,h), (24...240).contains(rate) else {continue}
              for fps in Set([30,60,rate]).sorted(by: >) where fps<=rate {add(Int(w),Int(h),Int(fps))}
            }
            for (w,h) in [(1280,720),(1600,900),(1920,1080),(1920,1200),(2560,1440),
                          (2560,1600),(2880,1800),(3440,1440),(3840,2160)] {
              for fps in [60,30] {add(w,h,fps)}
            }
          }
          for d in screens {
            let hz = d["refresh_hz"] as? Double ?? 0
            for size in d["capture_sizes"] as? [[String:Int]] ?? [] {
              guard let w = size["width"], let h = size["height"], nativeRaster(Int32(w),Int32(h)) || retinaRate(Int32(w),Int32(h),30),
                    (w == d["width"] as? Int && h == d["height"] as? Int) == nativeOnly else { continue }
              for rate in displayRates(Int32(w),Int32(h),hz) {
                let fps = Int(rate)
                add(w,h,fps)
              }
            }
          }
        }
        try emit(["formats":formats])
        return
      }
      if CommandLine.arguments.contains("--probe") {
        var caps: [[String: Any]] = []
        var tested: [String:Bool] = [:]
        for d in displays() {
          let hz = d["refresh_hz"] as? Double ?? 0
          let sizes = (d["capture_sizes"] as? [[String:Int]] ?? []) + [["width":320,"height":180]]
          for size in sizes {
            guard let width = size["width"], let height = size["height"] else { continue }
            let w = Int32(width), h = Int32(height)
            guard nativeRaster(w,h) else { continue }
            for (name, codec) in [("h264", kCMVideoCodecType_H264), ("hevc", kCMVideoCodecType_HEVC)] {
              for rate in displayRates(w,h,hz) {
                let key = "\(name)/\(w)x\(h)@\(rate)"
                let supported = tested[key] ?? hardware(codec,w,h,rate,probeBitrate(w,h,rate))
                tested[key] = supported
                caps.append(["width":w,"height":h,"fps":rate,"codec":name,"display_id":d["display_id"]!,
                             "hardware":supported,"throughput_measured":false])
              }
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
        var pixelScreen: NSScreen?
        if CommandLine.arguments.contains("--fixture-pixel-chart") {
          pixelScreen = NSScreen.screens.first(where: { screen in
            guard let n = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
            else { return false }
            return stableID(n.uint32Value) == option("--display")
          })
          guard pixelScreen != nil else { throw Failure.unavailable("pixel chart needs a connected display") }
        }
        let window = makeFixtureWindow(wallpaper: photo, pixelScreen: pixelScreen)
        var result: [String: Any] = ["window_id": window.windowNumber,
                                    "fixture_still": CommandLine.arguments.contains("--fixture-still")]
        if pixelScreen != nil {
          result["scale"] = window.backingScaleFactor
          result["logical_width"] = Int(window.frame.width)
          result["logical_height"] = Int(window.frame.height)
        }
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
        let excluded = content.applications.filter { app in
          guard let exe = NSRunningApplication(processIdentifier: app.processID)?.executableURL
          else { return true }
          return exe.resolvingSymlinksInPath() == helper
        }
        return SCContentFilter(display: current, excludingApplications: excluded, exceptingWindows: [])
      }
      let filter: SCContentFilter
      if fixture {
        guard let target = content.windows.first(where: isTarget)
        else { throw Failure.unavailable("test window unavailable") }
        var captureDisplay = false
        if let testOutput = ProcessInfo.processInfo.environment["RD_SCREEN_FIXTURE_DISPLAY_ID"] {
          var ids = [CGDirectDisplayID](repeating: 0, count: 64)
          var count: UInt32 = 0
          if CGGetOnlineDisplayList(UInt32(ids.count), &ids, &count) == .success,
             let id = ids.prefix(Int(count)).first(where: { stableID($0) == testOutput }) {
            captureDisplay = display.displayID == id || CGDisplayMirrorsDisplay(id) == display.displayID
          }
        }
        // The mirror integration fixture may capture a real display filter,
        // whose allowlist contains exactly its executable/PID/window-verified test window.
        filter = captureDisplay ? SCContentFilter(display: display, including: [target])
                                : SCContentFilter(desktopIndependentWindow: target)
        if #available(macOS 14.2, *), captureDisplay { filter.includeMenuBar = false }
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
      if fixture { config.showsCursor = false }
      if !fixture && !audio {
        let bounds = CGDisplayBounds(display.displayID)
        guard bounds.width > 0, bounds.height > 0 else { throw Failure.unavailable("invalid display bounds") }
        config.sourceRect = CGRect(origin: .zero, size: bounds.size)
        let scale = min(CGFloat(width)/bounds.width, CGFloat(height)/bounds.height)
        let w = bounds.width * scale, h = bounds.height * scale
        config.destinationRect = CGRect(x:(CGFloat(width)-w)/2,y:(CGFloat(height)-h)/2,width:w,height:h)
      }
      if #available(macOS 14.0, *) {
        config.preservesAspectRatio = true
        if fixture {
          config.captureResolution = .best
          config.ignoreShadowsSingleWindow = true
        }
      }
      config.queueDepth = 3
      config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
      config.capturesAudio = audio
      config.sampleRate = 48000
      config.channelCount = 1
      let capture = Capture()
      if !audio { try capture.initialize() }
      let stream = SCStream(filter: filter, configuration: config, delegate: capture)
      let sampleQueue = DispatchQueue(label: "rd.screen", qos: .userInitiated)
      capture.setFilter(filter, config: config)
      try stream.addStreamOutput(
        capture, type: audio ? .audio : .screen, sampleHandlerQueue: sampleQueue)
      // The header precedes all media callbacks, including synchronous startup callbacks.
      let controlled = captureTiming && CommandLine.arguments.contains("--encoder-control")
      let videoHeader = controlled ? "RDS5" : captureTiming ? "RDS4" : (encoderStats ? "RDS3" : (timedOutput ? "RDS2":"RDS1"))
      try stdout.write(contentsOf: Data((audio ? "RDA1" : videoHeader).utf8))
      try await stream.startCapture()
      if #available(macOS 14.0, *), !audio {
        capture.primeVideo(queue: sampleQueue)
      }
      if CommandLine.arguments.contains("--watch-stdin") {
        Task { @MainActor in
          await withCheckedContinuation { ended in
            DispatchQueue.global().async {
              while let line = readLine() {
                if controlled {
                  sampleQueue.async { capture.command(line, queue: sampleQueue) }
                }
              }
              ended.resume()
            }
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
            let nextFilter = try desktopFilter(latest)
            sampleQueue.sync { capture.setFilter(nextFilter, config: config) }
            try await stream.updateContentFilter(nextFilter)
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
