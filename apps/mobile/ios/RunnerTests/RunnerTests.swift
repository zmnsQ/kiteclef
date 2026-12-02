import CoreVideo
import Flutter
import Security
import XCTest
@testable import Runner

private final class TestTextureRegistry: NSObject, FlutterTextureRegistry {
  var frame: (() -> Void)?
  var released = false
  func register(_ texture: FlutterTexture) -> Int64 { 17 }
  func textureFrameAvailable(_ textureId: Int64) { frame?() }
  func unregisterTexture(_ textureId: Int64) { released = true }
}

final class RunnerTests: XCTestCase {
  func testKeychainScopePersistenceAndDeviceOnlyPolicy() throws {
    let key = "test/identity/" + UUID().uuidString
    defer { _ = try? NativeBridge.secret("deleteSecret", key, nil) }
    XCTAssertNil(try NativeBridge.secret("readSecret", key, nil))
    _ = try NativeBridge.secret("writeSecret", key, "fixture")
    XCTAssertEqual(try NativeBridge.secret("readSecret", key, nil) as? String, "fixture")
    _ = try NativeBridge.secret("writeSecret", key, "rotated")
    XCTAssertEqual(try NativeBridge.secret("readSecret", key, nil) as? String, "rotated")
    let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: "rd.mobile.identity.v1", kSecAttrAccount as String: key,
      kSecMatchLimit as String: kSecMatchLimitOne, kSecReturnAttributes as String: true]
    var item: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &item)
    #if targetEnvironment(simulator)
    if status == errSecMissingEntitlement || status == errSecItemNotFound {
      let blob = try Data(contentsOf: SimulatorVault.record(key))
      XCTAssertNil(blob.range(of: Data("rotated".utf8)))
      let attributes = try FileManager.default.attributesOfItem(atPath: SimulatorVault.record(key).path)
      XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o600)
    } else {
      XCTAssertEqual(status, errSecSuccess)
      XCTAssertEqual((item as? NSDictionary)?[kSecAttrAccessible] as? String, kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String)
    }
    #else
    XCTAssertEqual(status, errSecSuccess)
    XCTAssertEqual((item as? NSDictionary)?[kSecAttrAccessible] as? String, kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String)
    #endif
    _ = try NativeBridge.secret("deleteSecret", key, nil)
    XCTAssertNil(try NativeBridge.secret("readSecret", key, nil))
  }

  #if targetEnvironment(simulator)
  func testUnsignedSimulatorStoreRejectsModifiedCiphertext() throws {
    let name = "test/sim/" + UUID().uuidString
    defer { _ = try? SimulatorVault.access("deleteSecret", key: name, value: nil) }
    _ = try SimulatorVault.access("writeSecret", key: name, value: "development fixture")
    XCTAssertEqual(try SimulatorVault.access("readSecret", key: name, value: nil), "development fixture")
    let file = SimulatorVault.record(name)
    var sealed = try Data(contentsOf: file)
    sealed[sealed.count-1] ^= 1
    try sealed.write(to: file)
    XCTAssertThrowsError(try SimulatorVault.access("readSecret", key: name, value: nil))
  }
  #endif

  /// A single 16×16 green IDR plus SPS/PPS generated with libx264.
  @MainActor func testDecodeAnnexBToFlutterTexture() async throws {
    let bytes = try XCTUnwrap(Data(base64Encoded:
      "AAAAAWdCwAraewEQAAADABAAAAMAKPEiagAAAAFozg/IAAABZYiEOhGKAAIY8cAAQOY4AAgp4A=="))
    let delivered = expectation(description: "VideoToolbox produced a frame")
    let accepted = expectation(description: "Annex B sample decoded")
    let registry = TestTextureRegistry()
    registry.frame = { delivered.fulfill() }
    let decoder = MobileVideo(registry: registry)
    defer { decoder.close(); XCTAssertTrue(registry.released) }
    decoder.push(bytes, pts: 0) { result in
      XCTAssertEqual(result as? Bool, true)
      accepted.fulfill()
    }
    await fulfillment(of: [accepted, delivered], timeout: 10)
    let pixel = try XCTUnwrap(decoder.copyPixelBuffer()?.takeRetainedValue())
    XCTAssertEqual(CVPixelBufferGetWidth(pixel), 16)
    XCTAssertEqual(CVPixelBufferGetHeight(pixel), 16)
  }
}

import WebKit

extension RunnerTests {
  private static func testInterfaceAddresses() -> [String] {
    var first: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&first) == 0, let first else { return ["127.0.0.1"] }
    defer { freeifaddrs(first) }
    var addresses = Set(["127.0.0.1"])
    for node in sequence(first: first, next: { $0.pointee.ifa_next }) {
      guard let addr = node.pointee.ifa_addr, addr.pointee.sa_family == AF_INET else { continue }
      var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
      if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
        addresses.insert(String(cString: host))
      }
    }
    return addresses.sorted()
  }
  @MainActor func testWebKitPeersVerifyCertificatesAndExchangeData() async throws {
    let asset = Bundle.main.bundleURL.appendingPathComponent("Frameworks/App.framework/flutter_assets/assets/rtc.html")
    let audio = try String(contentsOf: asset.deletingLastPathComponent().appendingPathComponent("mobile_audio.js"), encoding: .utf8)
    let html = try String(contentsOf: asset, encoding: .utf8).replacingOccurrences(of: "/* MOBILE_AUDIO_LIBRARY */", with: audio)
    let parent = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first)
    func makeView(_ x: CGFloat) -> WKWebView {
      let config = WKWebViewConfiguration()
      config.allowsInlineMediaPlayback = true
      config.mediaTypesRequiringUserActionForPlayback = []
      // Mirrors the plugin's JS channel. Each browser keeps an independent list
      // of callback messages so ICE and SCTP readiness can be observed.
      let bridge = "window.events=[];window.MobileRTC={postMessage:m=>events.push(JSON.parse(m))};"
      config.userContentController.addUserScript(WKUserScript(source: bridge, injectionTime: .atDocumentStart,
                                                                forMainFrameOnly: true))
      let view = WKWebView(frame: CGRect(x: x, y: 0, width: 120, height: 96), configuration: config)
      parent.addSubview(view)
      view.loadHTMLString(html, baseURL: URL(string: "https://mobile.invalid/"))
      return view
    }
    let viewer = makeView(0), host = makeView(120)
    defer { viewer.removeFromSuperview(); host.removeFromSuperview() }
    func js(_ view: WKWebView, _ source: String, _ args: [String: Any] = [:]) async throws -> Any? {
      do { return try await view.callAsyncJavaScript(source, arguments: args, in: nil, contentWorld: .page) }
      catch {
        let details = (error as NSError).userInfo["WKJavaScriptExceptionMessage"] as? String
        XCTFail("WKWebView 调用失败 \(source.prefix(80)): \(details ?? error.localizedDescription)")
        throw NativeFailure(details ?? error.localizedDescription)
      }
    }
    func wait(_ view: WKWebView, _ condition: String, _ stage: String) async throws {
      for _ in 0..<75 {
        if try await js(view, "return Boolean(\(condition))") as? Bool == true { return }
        try await Task.sleep(nanoseconds: 100_000_000)
      }
      let state = try? await js(view, "return [pc?.iceConnectionState,pc?.connectionState].join('/');")
      XCTFail("WebRTC 等待超时（\(stage)），连接状态 \(String(describing: state))")
      throw NativeFailure("WebRTC 等待超时（\(stage)）")
    }
    for view in [viewer, host] { try await wait(view, "window.events?.some(e=>e.type==='loaded')", "页面") }
    let initCmd = "return await commands.init({host:isHost,terminal:!isHost,audio:false,iceServers:[],width:640,height:360}) ?? null"
    _ = try await js(viewer, initCmd, ["isHost": false])
    _ = try await js(host, initCmd, ["isHost": true])
    defer {
      viewer.evaluateJavaScript("commands.close()", completionHandler: nil)
      host.evaluateJavaScript("commands.close()", completionHandler: nil)
    }
    func local(_ view: WKWebView, _ isHost: Bool) async throws -> String {
      _ = try await js(view, "return await commands.local({host:isHost})", ["isHost": isHost])
      try await wait(view, "pc.iceGatheringState==='complete'", "ICE")
      let raw = try await js(view, "return pc.localDescription.sdp")
      return try XCTUnwrap(raw as? String)
    }
    func install(_ view: WKWebView, _ type: String, _ sdp: String) async throws {
      _ = try await js(view, "return await commands.remote({type,sdp}) ?? null", ["type": type, "sdp": sdp])
      // Both peers run on this simulator. It can publish opaque .local
      // candidates even when its multicast DNS registration is denied.
      // Add the same UDP ports at the local interfaces for this loopback test.
      let ips = Self.testInterfaceAddresses()
      let inject = """
        for (const section of sdp.split(/\\r?\\n(?=m=)/)) {
          const lines = section.split(/\\r?\\n/);
          const mid = lines.find(l=>l.startsWith('a=mid:'))?.slice(6);
          if (!mid) continue;
          for (const line of lines.filter(l=>l.startsWith('a=candidate:'))) {
            const words = line.slice(2).split(' ');
            if (words[2]?.toLowerCase() !== 'udp' || !words[4]?.endsWith('.local')) continue;
            for (const ip of ips) {
              const copy=words.slice(); copy[4]=ip;
              await pc.addIceCandidate({candidate:copy.join(' '),sdpMid:mid});
            }
          }
        }
        return true;
      """
      _ = try await js(view, inject, ["sdp": sdp, "ips": ips])
    }
    let offer = try await local(viewer, false)
    try await install(host, "offer", offer)
    let answer = try await local(host, true)
    try await install(viewer, "answer", answer)
    for view in [viewer, host] { try await wait(view, "events.some(e=>e.type==='channels')", "三条数据通道") }
    func verify(_ view: WKWebView, _ remote: String) async throws {
      let prefix = "a=fingerprint:sha-256 "
      let line = try XCTUnwrap(remote.components(separatedBy: "\r\n").first { $0.lowercased().hasPrefix(prefix) })
      let fp = String(line.dropFirst(prefix.count)).replacingOccurrences(of: ":", with: "").lowercased()
      _ = try await js(view, "return await commands.verify({fingerprint}) ?? null", ["fingerprint": fp])
      let rejected = try await js(view, "try{await commands.verify({fingerprint:'00'});return false}catch{return true}")
      XCTAssertEqual(rejected as? Bool, true)
    }
    try await verify(host, offer)
    try await verify(viewer, answer)
    _ = try await js(host, "return await commands.play() ?? null")
    let testImage = UIGraphicsImageRenderer(size: CGSize(width: 32, height: 32)).image { ctx in
      UIColor.green.setFill(); ctx.fill(CGRect(x: 0, y: 0, width: 32, height: 32))
    }
    let jpeg = try XCTUnwrap(testImage.jpegData(compressionQuality: 0.8)).base64EncodedString()
    _ = try await js(viewer, "void commands.play(); return true;")
    for _ in 0..<35 {
      _ = try await js(host, "return await commands.draw({data:jpeg}) ?? null", ["jpeg": jpeg])
      if try await js(viewer, "return video.videoWidth>0") as? Bool == true { break }
      try await Task.sleep(nanoseconds: 170_000_000)
    }
    let status = """
      const reports=Array.from((await pc.getStats()).values());
      return JSON.stringify({streams:reports.filter(s=>['inbound-rtp','outbound-rtp','media-source'].includes(s.type))
        .map(s=>[s.type,s.kind,s.framesEncoded,s.framesSent,s.framesReceived,s.framesDecoded,s.bytesSent,s.bytesReceived]),
        tx:pc.getTransceivers().map(t=>[t.currentDirection,t.sender.track?.readyState,t.receiver.track?.muted]),
        video:[video.videoWidth,video.readyState,video.paused],
        events:events.filter(e=>e.type==='playbackBlocked').length, media:media.getTracks().length});
    """
    let hostStatus = try await js(host, status), viewerStatus = try await js(viewer, status)
    let hasFrame = try await js(viewer, "return video.videoWidth>0") as? Bool
    XCTAssertEqual(hasFrame, true, "H264 playout: host=\(String(describing: hostStatus)), viewer=\(String(describing: viewerStatus))")
    let deniedMic = try await js(viewer, "try{await commands.microphone({enabled:true});return false}catch{return true}")
    XCTAssertEqual(deniedMic as? Bool, true)
    _ = try await js(viewer, "return await commands.send({label:'rd.ctrl.v1',frame:{test:'consented'}}) ?? null")
    try await wait(host, "events.some(e=>e.type==='message' && e.frame?.test==='consented')", "SCTP 回环")
    // The fixture peer implements one read-only request across a real SCTP
    // stream. Dart session tests cover the signed grant and ready transcript.
    _ = try await js(host, """
      const standard = pc.ondatachannel;
      pc.ondatachannel = event => {
        const dc = event.channel;
        if (dc.label !== 'rd.term.v1') { standard.call(pc,event); return; }
        window.fixtureTerminal = dc;
        dc.onmessage = ({data}) => {
          const request = JSON.parse(data);
          if (dc.ordered && dc.maxRetransmits === null && dc.maxPacketLifeTime === null &&
              request.v === 'rd.term.v1' && request.op === 'term.list' && request.id === 1) {
            dc.send(JSON.stringify({v:request.v,id:request.id,op:'term.list',tabs:[]}));
          }
        };
      };
      return true;
    """)
    _ = try await js(viewer, "return await commands.terminalOpen() ?? null")
    try await wait(viewer, "channels.get('rd.term.v1')?.readyState==='open'", "有序终端通道")
    _ = try await js(viewer, """
      return await commands.terminalSend({wire:JSON.stringify({v:'rd.term.v1',id:1,op:'term.list'})}) ?? null;
    """)
    try await wait(viewer, "events.some(e=>e.type==='terminal' && JSON.parse(e.wire).op==='term.list')", "终端列表往返")
  }
}
