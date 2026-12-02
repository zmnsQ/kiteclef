import Darwin
import Foundation
import Security

struct MediaError: LocalizedError {
  let errorDescription: String?
  init(_ message: String) { errorDescription = message }
}

enum WireKind: UInt8 {
  case h264 = 1
  case hevc, pcm
}

// Close the descriptor only on its reader thread. shutdown() wakes that reader
// and the lock prevents a late Flutter presentation from writing to a reused fd.
final class MediaPeer {
  private let lock = NSLock()
  private var fd: Int32
  init(_ fd: Int32) { self.fd = fd }
  func configureHandshake(_ on: Bool) {
    var timeout = timeval(tv_sec: on ? 2 : 0, tv_usec: 0)
    setsockopt(
      fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout)))
  }
  func read(_ count: Int) -> Data? {
    var data = Data(count: count)
    let ok = data.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) -> Bool in
      var offset = 0
      while offset < count {
        let n = Darwin.recv(fd, raw.baseAddress!.advanced(by: offset), count - offset, 0)
        if n < 0 && errno == EINTR { continue }
        if n <= 0 { return false }
        offset += n
      }
      return true
    }
    return ok ? data : nil
  }
  @discardableResult func send(_ data: [UInt8]) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    guard fd >= 0 else { return false }
    let written = data.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, $0.count, MSG_DONTWAIT) }
    if written == data.count { return true }
    // A saturated socket may drop an entire presentation receipt. A short
    // positive write would shift all subsequent records, so close that stream.
    if written > 0 || (errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) {
      Darwin.shutdown(fd, SHUT_RDWR)
    }
    return false
  }
  func interrupt() {
    lock.lock()
    defer { lock.unlock() }
    if fd >= 0 { Darwin.shutdown(fd, SHUT_RDWR) }
  }
  func close() {
    lock.lock()
    defer { lock.unlock() }
    if fd >= 0 {
      Darwin.close(fd)
      fd = -1
    }
  }
}

extension Data {
  func wireUInt32(at i: Int) -> UInt32 {
    (UInt32(self[i]) << 24) | (UInt32(self[i + 1]) << 16) | (UInt32(self[i + 2]) << 8)
      | UInt32(self[i + 3])
  }
}

final class MediaSocket {
  typealias Handler = (MediaPeer, WireKind) -> Void
  private let queue = DispatchQueue(label: "rd.media.listener")
  private var source: DispatchSourceRead?
  private var peers: [ObjectIdentifier: MediaPeer] = [:]
  private var active = true
  let directory: String
  let path: String
  let secret: [UInt8]
  let handler: Handler

  init(handler: @escaping Handler) throws {
    self.handler = handler
    var random = [UInt8](repeating: 0, count: 32)
    guard SecRandomCopyBytes(kSecRandomDefault, random.count, &random) == errSecSuccess else {
      throw MediaError("无法生成媒体通道密钥")
    }
    secret = random
    var template = Array("/tmp/rdmedia.XXXXXX".utf8CString)
    guard mkdtemp(&template) != nil else { throw MediaError("无法建立私有媒体目录") }
    directory = String(cString: template)
    path = directory + "/media.sock"
    let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    var succeeded = false
    defer {
      if !succeeded {
        if fd >= 0 { Darwin.close(fd) }
        unlink(path)
        rmdir(directory)
      }
    }
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let size = MemoryLayout<sockaddr_un>.size
    addr.sun_len = UInt8(size)
    let bytes = Array(path.utf8CString)
    guard fd >= 0, bytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else {
      throw MediaError("无法创建本地媒体套接字")
    }
    withUnsafeMutableBytes(of: &addr.sun_path) {
      $0.copyBytes(from: bytes.map { UInt8(bitPattern: $0) })
    }
    let bound = withUnsafePointer(to: &addr) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(size)) }
    }
    guard bound == 0, chmod(path, 0o600) == 0, Darwin.listen(fd, 8) == 0,
      fcntl(fd, F_SETFL, O_NONBLOCK) == 0, fcntl(fd, F_SETFD, FD_CLOEXEC) == 0
    else {
      throw MediaError("无法监听本地媒体套接字")
    }
    let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
    source = src
    src.setEventHandler { [weak self] in self?.accept(fd) }
    src.setCancelHandler { Darwin.close(fd) }
    src.resume()
    succeeded = true
  }

  private func accept(_ listener: Int32) {
    while active {
      let fd = Darwin.accept(listener, nil, nil)
      guard fd >= 0 else { return }
      guard peers.count < 8 else {
        Darwin.close(fd)
        continue
      }
      var yes: Int32 = 1
      guard fcntl(fd, F_SETFL, 0) == 0, fcntl(fd, F_SETFD, FD_CLOEXEC) == 0,
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size)) == 0
      else {
        Darwin.close(fd)
        continue
      }
      let peer = MediaPeer(fd)
      peers[ObjectIdentifier(peer)] = peer
      DispatchQueue.global(qos: .userInitiated).async {
        defer {
          peer.close()
          self.queue.async { self.peers.removeValue(forKey: ObjectIdentifier(peer)) }
        }
        peer.configureHandshake(true)
        guard let hello = peer.read(37), hello.prefix(4) == Data("RDM1".utf8),
          let kind = WireKind(rawValue: hello[36])
        else { return }
        var difference: UInt8 = 0
        for i in 0..<32 { difference |= self.secret[i] ^ hello[4 + i] }
        guard difference == 0 else { return }
        peer.configureHandshake(false)
        self.handler(peer, kind)
      }
    }
  }

  func stop() {
    queue.sync {
      guard active else { return }
      active = false
      source?.cancel()
      source = nil
      for peer in peers.values { peer.interrupt() }
      unlink(path)
      rmdir(directory)
    }
  }
}
