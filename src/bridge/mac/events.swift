// The Bridge's event sockets. Feed reads can wait for macOS (for example,
// system_profiler for Bluetooth). Keep the heartbeat and all writes in order
// on their own queue, independent of those reads.
import Foundation

func writeAll(_ fd: Int32, _ data: Data) -> Bool {
  data.withUnsafeBytes { (buf: UnsafeRawBufferPointer) -> Bool in
    var off = 0
    while off < buf.count {
      let n = send(fd, buf.baseAddress! + off, buf.count - off, 0)
      if n <= 0 { return false }
      off += n
    }
    return true
  }
}

final class EventStreams {
  private let q = DispatchQueue(label: "omacvm-bridge.events")
  private var timer: DispatchSourceTimer?
  // Clients send nothing after the request. Watch for EOF so a disconnect
  // stops external brightness polling without waiting for the next write.
  private var clients: [Int32: (peer: String, watcher: DispatchSourceRead)] = [:]
  private var external = Set<Int32>()

  private func drop(_ fd: Int32) {
    guard let client = clients.removeValue(forKey: fd) else { return }
    if clients.isEmpty { timer?.cancel(); timer = nil }
    if external.remove(fd) != nil && external.isEmpty { onExternalOSD?(false) }
    client.watcher.cancel()   // the cancel handler closes it
    log("events: \(client.peer) disconnected (\(clients.count) left)")
  }

  /// Called (on the stream queue) when the first client asks for external OSD
  /// events, and when the last one is gone.
  var onExternalOSD: ((Bool) -> Void)?

  var count: Int { q.sync { clients.count } }

  func write(_ msg: String) { q.sync { broadcast(msg) } }

  private func broadcast(_ msg: String) {
    let data = Data(msg.utf8)
    for fd in clients.keys where !writeAll(fd, data) { drop(fd) }
  }

  func add(_ fd: Int32, peer: String, externalOSD: Bool, first: Data) {
    q.sync {
      guard writeAll(fd, first) else { close(fd); return }
      let w = DispatchSource.makeReadSource(fileDescriptor: fd, queue: q)
      w.setEventHandler { [self] in
        var b = [UInt8](repeating: 0, count: 256)
        let n = recv(fd, &b, b.count, MSG_DONTWAIT)
        if n == 0 || (n < 0 && errno != EAGAIN && errno != EWOULDBLOCK) {
          drop(fd)
        }
      }
      w.setCancelHandler { close(fd) }
      clients[fd] = (peer, w)
      w.resume()
      if externalOSD {
        external.insert(fd)
        if external.count == 1 { onExternalOSD?(true) }
      }
      log("events: \(peer) connected (\(clients.count) client\(clients.count == 1 ? "" : "s"))")
      if timer == nil {
        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now() + pingSeconds, repeating: pingSeconds, leeway: .milliseconds(500))
        t.setEventHandler { [weak self] in self?.broadcast(": ping\n\n") }
        t.resume()
        timer = t
      }
    }
  }
}
