// omacvm-bridge (Mac side): exposes this Mac's Wi-Fi and audio state to the
// Omarchy VM in OmacVM.app, which only sees a virtual Ethernet NIC and a virtual
// sound card. Wi-Fi is read-only (stage 1); audio can be controlled (stage 1b);
// media keys go to the VM's own popup while it is full screen (stage 1c).
//
// HTTP/1.1 on port 47831 of 127.0.0.1 (an OmacVM.app VM's 10.0.2.2) and
// 192.168.77.1 (its fast network); never 0.0.0.0. Every request needs "Authorization: Bearer <token>",
// except the one the VM makes first, to check it talks to the Bridge before it sends the token:
//   GET  /proof?nonce=N    {"proof": HMAC-SHA256(token, "omacvm-bridge mac <addr> N")}, N 32 hex digits,
//                          <addr> the Mac address the request came in on
//   GET  /state            Wi-Fi state
//   GET  /scan[?cached=1]  nearby networks, one entry per SSID; cached=1 = the
//                          system's scan cache (instant, no radio scan)
//   GET  /audio            default output/input (volume, mute) + all devices
//   POST /audio/volume     {"volume": 0..1} or {"delta": -1..1}  [+ "scope": "input"]
//                          (output: 0 mutes, up from 0 or a raise unmutes)
//   POST /audio/mute       {"muted": true|false|"toggle"}        [+ "scope": "input"]
//   POST /audio/output     {"uid": "<device UID>"}
//   POST /audio/input      {"uid": "<device UID>"}
//   GET  /display          built-in display brightness, Night Shift, True Tone
//   POST /display/brightness   {"brightness": 0..1} or {"delta": -1..1}
//   POST /display/night-shift  {"enabled": true|false|"toggle", "strength": 0..1}
//   POST /display/true-tone    {"enabled": true|false|"toggle"}
//   GET  /display/external     every external display: how its brightness is set (ddc, apple or none + reason)
//   GET  /display/external-brightness[?x=&y=&width=&height=]   the brightness (0-100) of the external
//                          display the VM is on; the box: an OmacVM.app output from its layout
//   POST /display/external-brightness[?box]  {"brightness": 0-100} or {"delta": -100..100}
//   GET  /wifi/password[?ssid=]  saved password + QR string (macOS asks first)
//   GET  /bluetooth        Bluetooth power and paired devices (kind, connected, battery)
//   POST /bluetooth/power      {"enabled": true|false|"toggle"}
//   POST /bluetooth/connect    {"address": "AA:BB:CC:DD:EE:FF"}   (also /disconnect, /forget)
//   POST /bluetooth/settings   opens the Mac's Bluetooth settings (pairing)
//   POST /wallpaper        image body: the Mac's wallpaper (and lock-screen background)
//   GET  /timezone         {"zone": "Europe/Zurich"}: the Mac's time zone, which the VM follows (omacvm-timezone)
//   GET  /sensors          the load of the Mac's processors and GPU, its power, memory, GPU temperature and fans
//                          (sensors.swift)
//   POST /notifications/dismiss  the Mac's banners and alerts on screen close, while an OmacVM.app
//                          VM is in front: {"closed": N} (notifications.swift)
//   GET  /logo             the mode the lit Apple logo on the lid plays: {"mode": "auto"|"off"},
//                          {"mode": "on", "percent": 1-100} or {"mode": "breathe", "rate": 6-30}
//   POST /logo             one of those from a VM; auto again once no VM runs (logo.swift)
//   /omacvm/...            the control centre's requests (control.swift, docs/adr/0031): hello, status,
//                          updates, updates/check, settings/update-checks, jobs, jobs/<id>; OmacVM.app
//                          relays its VMs' ones on the Unix socket omacvm-bridge/relay.sock (owner only)
//   GET  /events           Server-Sent Events: "wifi", "audio", "display", "bluetooth" and "timezone" on every change
//                          (RSSI is re-read every 5 s), "scan" when new scan
//                          results exist, "osd" on volume/mute/brightness/keyboard
//                          light changes (keys.swift), ": ping" every 15 s
// The Mac's address on the retired Parallels, UTM and VMware Fusion networks
// answers only that the route is retired (retired.swift).
// Token: ~/Library/Application Support/omacvm-bridge/token (created on first run).
// SSIDs/BSSIDs are only readable once Location Services is granted to the app.
import AppKit
import Foundation
import Security

setvbuf(stdout, nil, _IOLBF, 0)

let env = ProcessInfo.processInfo.environment

// Started by macOS itself (System Settings' "Quit & Reopen" after a grant, or
// Finder) instead of its LaunchAgent, its output goes to /dev/null, and
// omacvm check read the log of the process before it (#331). Then it writes
// to its log itself. Only the installed Bridge (its bundle id, no test folder).
func logToFile() {
  guard env["OMACVM_BRIDGE_SUPPORT_DIR"] == nil,
        let id = Bundle.main.bundleIdentifier, id == "org.omacvm.bridge" || id == "org.omacvm.test.bridge" else { return }
  var out = stat(), devNull = stat()
  guard stat("/dev/null", &devNull) == 0 else { return }
  if fstat(1, &out) == 0, (out.st_mode & S_IFMT) != S_IFCHR || out.st_rdev != devNull.st_rdev { return }
  let name = id == "org.omacvm.test.bridge" ? "omacvm-test-bridge" : "omacvm-bridge"
  let path = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/\(name).log").path
  let fd = open(path, O_WRONLY | O_APPEND | O_CREAT, 0o644)
  guard fd >= 0 else { return }
  dup2(fd, 1); dup2(fd, 2)
  if fd > 2 { close(fd) }
}
logToFile()
// The Mac's address for OmacVM.app's VMs: 127.0.0.1 (they reach it as
// 10.0.2.2) and 192.168.77.1 (the fast network, src/net/mac). One listener
// per address; never 0.0.0.0. OMACVM_BRIDGE_ADDRS: a test Bridge's own.
let listenAddrs = (env["OMACVM_BRIDGE_ADDRS"] ?? "127.0.0.1,192.168.77.1").split(separator: ",").map(String.init)
/// The retired routes' addresses (retired.swift): the move text only.
let retiredListenAddrs = (env["OMACVM_BRIDGE_RETIRED_ADDRS"]
  ?? retiredAddrsOnThisMac().joined(separator: ",")).split(separator: ",").map(String.init).filter { !listenAddrs.contains($0) }
let listenPort = UInt16(env["OMACVM_BRIDGE_PORT"] ?? "") ?? (testIdentity ? 47931 : 47831)
let tickSeconds = 5.0        // RSSI refresh + listener check
let pingSeconds = 15.0       // SSE keepalive, independent of feed changes
let minorSeconds = 30.0      // Wi-Fi signal jitter alone: sent at most this often
let recentScanSeconds = 10.0 // GET /scan reuses an active scan this young; scan-cache push throttle
let maxClients = 64

let logFormat: DateFormatter = { let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm:ss"; return f }()
let isoFormat = ISO8601DateFormatter()

func log(_ s: String) { print("\(logFormat.string(from: Date())) omacvm-bridge: \(s)") }

// ---- token ----
// OMACVM_BRIDGE_SUPPORT_DIR: a test Bridge's own token and config (never the installed one's).
let supportDir = ProcessInfo.processInfo.environment["OMACVM_BRIDGE_SUPPORT_DIR"] ?? FileManager.default.homeDirectoryForCurrentUser
  .appendingPathComponent(testIdentity ? "Library/Application Support/omacvm-test-bridge" : "Library/Application Support/omacvm-bridge").path
let tokenPath = supportDir + "/token"

func loadSecret(_ path: String) -> String {
  if let s = try? String(contentsOfFile: path, encoding: .utf8) {
    let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
    if t.count >= 32 { return t }
  }
  var bytes = [UInt8](repeating: 0, count: 32)
  guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { fatalError("no randomness") }
  let t = bytes.map { String(format: "%02x", $0) }.joined()
  try? FileManager.default.createDirectory(atPath: supportDir, withIntermediateDirectories: true,
                                           attributes: [.posixPermissions: 0o700])
  guard FileManager.default.createFile(atPath: path, contents: Data((t + "\n").utf8),
                                       attributes: [.posixPermissions: 0o600]) else { fatalError("cannot write \(path)") }
  log("created \(path)")
  return t
}
let token = Array(loadSecret(tokenPath).utf8)
// OmacVM.app relays requests from its VMs' control port (virtio-serial
// org.omacvm.control) with this key; unlike the token, no VM ever gets it
// (control.swift: the app names the VM, a guest cannot).
let relayKeyPath = supportDir + "/relay-key"
let relayKey = Array(loadSecret(relayKeyPath).utf8)

// ---- JSON helpers ----
func nn(_ v: Any?) -> Any { v ?? NSNull() }

func jsonData(_ obj: Any) -> Data {
  (try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data("{}".utf8)
}

func jsonString(_ obj: Any) -> String { String(decoding: jsonData(obj), as: UTF8.self) }

func same(_ a: Any?, _ b: Any?) -> Bool { jsonData([nn(a)]) == jsonData([nn(b)]) }

/// The Mac's time zone as its IANA name (what /etc/localtime names), read
/// fresh each time: Foundation keeps the zone it read first.
func timeZoneState() -> [String: Any] {
  NSTimeZone.resetSystemTimeZone()
  return ["zone": NSTimeZone.system.identifier]
}

func describeTimeZone(_ old: [String: Any], _ new: [String: Any]) -> String? {
  "\(old["zone"] as? String ?? "none") -> \(new["zone"] as? String ?? "none")"
}

// ---- main ----
let app = NSApplication.shared
app.setActivationPolicy(.accessory)

let config = Config()

let location = Location()
let wifi = WiFi()
let audio = Audio()
let bluetooth = BluetoothBridge()
let hub = Hub([
  Feed(event: "wifi", delay: 0.3, read: { wifi.state(locationOK: location.authorized) }, describe: describeWiFi,
       coarse: coarseWiFi),
  Feed(event: "audio", delay: 0.05, read: { audio.state() }, describe: describeAudio),
  Feed(event: "display", delay: 0.1, read: { displayState() }, describe: describeDisplay),
  Feed(event: "bluetooth", delay: 0.3, read: { bluetooth.state() }, describe: describeBluetooth),
  // Also re-read every tick while a VM listens: a change macOS did not tell about.
  Feed(event: "timezone", delay: 0.1, read: { timeZoneState() }, describe: describeTimeZone),
])
let scanner = Scanner(wifi: wifi, hub: hub, location: location)
let servers = listenAddrs.map { addr in Server(addr: addr) { fd, peer in handle(fd, peer: peer) } }
let retiredStreams = RetiredStreams()
let retiredServers = retiredListenAddrs.map { addr in
  Server(addr: addr, retired: true) { fd, _ in serveRetired(fd, at: localAddress(fd), token: token, streams: retiredStreams) }
}
// OmacVM.app's relay (server.swift). A second Bridge on this Mac (tests) sets
// OMACVM_BRIDGE_RELAY_SOCKET: two Bridges on one path remove each other's socket.
let relaySocket = RelaySocket(path: env["OMACVM_BRIDGE_RELAY_SOCKET"] ?? supportDir + "/relay.sock")
let osdEvents = OSDEvents()
let mediaKeys = MediaKeys()
let externalBrightness = ExternalBrightness(unsafeFile: supportDir + "/ddc-unsafe.json") { config.externalBrightness }
let macSensors = MacSensors()   // opens nothing before the first GET /sensors
let menuBar = MenuBar()

log("starting (pid \(getpid()), token \(tokenPath))")
// The lit Apple logo on the lid of a MacBook Pro that has one (logo.swift); nil
// elsewhere. Its private CoreBrightness is loaded only once logo_light is on.
let logoLight: LogoLight? = {
  guard PWMLogo.present() else { log("logo light: none on this Mac"); return nil }
  log("logo light: this Mac has one (logo_light=\(config.logoLight))")
  return LogoLight(enabled: config.logoLight) {
    PWMLogo.find().map { hw in
      hw.onNote = { event, _ in if event == "blank" || event == "unblank" { log("logo light: \(event)") } }
      log("logo light: found (\(hw.keyboardCount) keyboard\(hw.keyboardCount == 1 ? "" : "s") follow its blank state)")
      return hw as LogoHardware
    }
  }
}()
location.onChange = { hub.changed("wifi", why: "location") }
wifi.onEvent = { why in why == "scan-cache" ? scanner.cacheUpdated() : hub.changed("wifi", why: why) }
audio.onChange = { why in hub.changed("audio", why: why); osdEvents.audioChanged() }
NightShift.onChange { hub.changed("display", why: "night-shift") }
bluetooth.onChange = { why in hub.changed("bluetooth", why: why) }
NotificationCenter.default.addObserver(forName: .NSSystemTimeZoneDidChange, object: nil, queue: .main) { _ in
  hub.changed("timezone", why: "zone")
}
wifi.start()
audio.start()
location.start()
bluetooth.start()
hub.start()
control.start()
osdEvents.start()   // before the listeners: it hooks into the hub
(servers + retiredServers).forEach { $0.check() }
relaySocket.check()
mediaKeys.start()
externalBrightness.onKey = { value, name in osdEvents.externalBrightnessSet(value, display: name, source: "keys") }
externalBrightness.start()
config.onExternalBrightness = { externalBrightness.displaysChanged() }   // off: forget the displays; on: look at them
if config.menuBarIcon { menuBar.show() }
log("config \(config.path): capture_keys=\(config.captureKeys) menu_bar_icon=\(config.menuBarIcon) keyboard_low_steps=\(config.keyboardLowSteps) external_brightness=\(config.externalBrightness) brightness_steps=\(config.brightnessSteps)")
// A Mac mini, iMac or Studio has no keyboard light: Shift + brightness stays macOS's.
log("keyboard light: \(KeyboardLight.get() != nil ? "found" : "none on this Mac")")
config.onLogoLight = { logoLight?.setEnabled(config.logoLight) }
// The logo goes back to macOS when the Bridge stops: launchd's SIGTERM, Quit, or AppKit's quit (a logout).
logoLight?.stopOnSIGTERM()
NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: nil) { _ in logoLight?.stop() }
// And when no VM of ours runs any more. KVO, as a test VM (Accessory) posts no didTerminate.
let logoVMWatch = logoLight.map { logo in
  NSWorkspace.shared.observe(\.runningApplications) { ws, _ in
    if !ws.runningApplications.contains(where: { VMApp.of($0) != nil }) { logo.vmsGone() }
  }
}
let listenerTimer = DispatchSource.makeTimerSource(queue: .main)
listenerTimer.schedule(deadline: .now() + tickSeconds, repeating: tickSeconds, leeway: .seconds(1))
listenerTimer.setEventHandler { (servers + retiredServers).forEach { $0.check() }; relaySocket.check() }
listenerTimer.resume()

let ws = NSWorkspace.shared.notificationCenter
ws.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { _ in log("system going to sleep") }
ws.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in
  log("system woke up: re-subscribing to CoreWLAN, re-binding listener")
  wifi.subscribe()
  (servers + retiredServers).forEach { $0.check(rebind: true) }
  for delay in [2.0, 10.0] {
    DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
      hub.changed("wifi", why: "wake"); hub.changed("audio", why: "wake"); hub.changed("bluetooth", why: "wake")
    }
  }
}

app.run()
