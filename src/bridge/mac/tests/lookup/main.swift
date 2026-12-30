// The Bridge's control centre code (control.swift, control_policy.swift,
// cli_run.swift: which VM asks, from its own run of `omacvm vms --json`)
// behind a relay socket of its own, for src/tests/bridge-lookup.sh: the
// check asks it as omacvm check asks the installed Bridge. No app, no
// window, no permissions, no port: only what control.swift needs from the
// Bridge's other files is stood in for here.
//   lookup-bridge SUPPORT_DIR    HOME: a test folder, OMACVM_CONTROL_CLI: the stand-in omacvm
import Foundation

setvbuf(stdout, nil, _IOLBF, 0)
guard CommandLine.arguments.count == 2, ProcessInfo.processInfo.environment["OMACVM_CONTROL_CLI"] != nil else {
  print("usage: OMACVM_CONTROL_CLI=FILE lookup-bridge SUPPORT_DIR"); exit(2)
}
let supportDir = CommandLine.arguments[1]
let isoFormat = ISO8601DateFormatter()
let logFormat: DateFormatter = { let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm:ss"; return f }()
func log(_ s: String) { print("\(logFormat.string(from: Date())) omacvm-bridge: \(s)") }
func jsonData(_ o: Any) -> Data { (try? JSONSerialization.data(withJSONObject: o, options: [.sortedKeys])) ?? Data("{}".utf8) }
func secret(_ name: String) -> String {
  ((try? String(contentsOfFile: supportDir + "/" + name, encoding: .utf8)) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
}

// ---- stand-ins for the Bridge's other files ----
enum VMOwner { static let testBridge = "org.omacvm.test.bridge", testApp = "org.omacvm.app.test" }
enum KeyboardLight { static func autoAdjust() -> Bool? { nil } }
let relayPeer = "relay"
let touchIDThemes = TouchIDThemeStore(dir: supportDir + "/touchid-theme")
func fromThisMac(_ fd: Int32, peer: String) -> Bool { false }
func relayAuthorized(_ h: String?) -> Bool { h != nil && h == secret("relay-key") }
private let refusalLock = NSLock()
private var refusals = LogLimiter()
func logRefusal(_ key: String, _ line: String) {
  refusalLock.lock(); defer { refusalLock.unlock() }
  if refusals.admit(key, now: Date()) != nil { log(line) }
}
func writeAll(_ fd: Int32, _ d: Data) -> Bool { d.withUnsafeBytes { write(fd, $0.baseAddress, d.count) } == d.count }
func httpHead(_ code: Int, _ type: String, length: Int?, extra: String = "") -> Data {
  Data("HTTP/1.1 \(code) X\r\nContent-Type: \(type)\r\nContent-Length: \(length ?? 0)\r\nConnection: close\r\n\(extra)\r\n".utf8)
}
func respond(_ fd: Int32, _ code: Int, _ obj: Any, extra: String = "") {
  let b = jsonData(obj) + Data("\n".utf8)
  _ = writeAll(fd, httpHead(code, "application/json", length: b.count, extra: extra) + b)
  close(fd)
}

// ---- one request per connection, as the Bridge's relay socket takes it ----
let path = supportDir + "/relay.sock"
guard relaySocketPathOK(path) else { print("\(path): too long for a Unix socket"); exit(2) }
unlink(path)
let l = socket(AF_UNIX, SOCK_STREAM, 0)
var addr = sockaddr_un()
addr.sun_family = sa_family_t(AF_UNIX)
addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: Array(path.utf8)) }
let bound = withUnsafePointer(to: &addr) {
  $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(l, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
}
guard bound == 0, listen(l, 16) == 0 else { print("cannot listen on \(path)"); exit(2) }
log("starting (pid \(getpid()))")
while true {
  let fd = accept(l, nil, nil)
  guard fd >= 0 else { continue }
  DispatchQueue.global().async {
    var one: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    var buf = Data(), chunk = [UInt8](repeating: 0, count: 4096)
    while buf.count < 16384, buf.range(of: Data("\r\n\r\n".utf8)) == nil {
      let n = read(fd, &chunk, chunk.count)
      guard n > 0 else { break }
      buf.append(contentsOf: chunk[0..<n])
    }
    let lines = String(decoding: buf, as: UTF8.self).components(separatedBy: "\r\n")
    let first = lines[0].split(separator: " ").map(String.init)
    guard first.count == 3 else { close(fd); return }
    var headers: [String: String] = [:]
    for h in lines.dropFirst() {
      if let c = h.firstIndex(of: ":") { headers[h[..<c].lowercased()] = h[h.index(after: c)...].trimmingCharacters(in: .whitespaces) }
    }
    guard headers["authorization"] == "Bearer " + secret("token") else { return respond(fd, 401, ["error": "missing or wrong bearer token"]) }
    control.handle(fd: fd, peer: relayPeer, method: first[0], path: first[1], headers: headers, body: Data())
  }
}
