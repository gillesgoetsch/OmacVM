// The features a new OmacVM.app VM starts with (OmacVMFeatures), the
// hidden keyboard sharing switch and the ISO keyboard (ShareKeyboardTests.swift) and whether this
// Mac is set up for a VM (MacSetupTests.swift), without a VM:
//   cd app/app && swift run features-tests
// Exit 0 when all pass. CI runs it on every pull request.
import Foundation
import OmacVMFeatures

var failures = 0
func expect(_ ok: Bool, _ what: String, line: Int = #line) {
    if ok { print("ok   \(what)") } else { print("FAIL \(what) (line \(line))"); failures += 1 }
}
func parse(_ s: String) -> [String: String] {
    Dictionary(uniqueKeysWithValues: s.split(separator: " ").map { kv in
        let p = kv.split(separator: "=", maxSplits: 1)
        return (String(p[0]), p.count > 1 ? String(p[1]) : "")
    })
}

// Omanotch: on with a notch, off without one (a Mac mini, an M1 Air).
let notch = parse(NewVMFeatures.string(hasBattery: true, hasNotch: true))
let noNotch = parse(NewVMFeatures.string(hasBattery: false, hasNotch: false))
expect(notch["omanotch"] == "on", "a Mac with a notch: omanotch=on")
expect(noNotch["omanotch"] == "off", "a Mac without a notch: omanotch=off")
expect(notch["battery"] == "on" && noNotch["battery"] == "off", "battery follows the Mac")

// Nothing else changes with the notch.
var a = notch, b = parse(NewVMFeatures.string(hasBattery: true, hasNotch: false))
a["omanotch"] = nil; b["omanotch"] = nil
expect(a == b, "the notch changes only omanotch")

// The same string as before 3.0.0 apart from omanotch (vm.env, apply), and
// idle-lock=on now no-idle-lock=off (3.0.1: the same screensaver and lock).
expect(NewVMFeatures.string(hasBattery: false, hasNotch: false)
       == "bridge=on wallpaper=on gestures=on scroll-momentum=on omanotch=off mac-clock=on camera=on battery=off external-brightness=on chromium-video=on no-idle-lock=off autologin=off thp-kernel=off",
       "the rest as before")
expect(noNotch["no-idle-lock"] == "off" && noNotch["idle-lock"] == nil,
       "Omarchy's screensaver and lock as it comes, under the new name only")

// The setup screen's switches.
let off = parse(NewVMFeatures.string(bridge: false, gestures: false, autologin: true, hasBattery: true, hasNotch: true))
expect(off["bridge"] == "off" && off["wallpaper"] == "off" && off["external-brightness"] == "off", "Bridge off: wallpaper and brightness off too")
expect(off["gestures"] == "off" && off["scroll-momentum"] == "off", "Gestures off: scroll momentum off too")
expect(off["autologin"] == "on" && off["omanotch"] == "on", "autologin on; omanotch still follows the notch")

// Every key is a feature `omacvm apply` knows (src/features.tsv).
let tsv = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .appendingPathComponent("../../../../src/features.tsv").standardizedFileURL
if let text = try? String(contentsOf: tsv, encoding: .utf8) {
    let known = Set(text.split(separator: "\n").filter { !$0.hasPrefix("#") }
        .compactMap { $0.split(separator: "\t").first.map(String.init) })
    let unknown = notch.keys.filter { !known.contains($0) }.sorted()
    expect(unknown.isEmpty, "every key is in src/features.tsv\(unknown.isEmpty ? "" : ": not \(unknown)")")
} else {
    expect(false, "src/features.tsv readable at \(tsv.path)")
}

// The Mac's input methods (mac-ime): off unless the record says on; a new VM
// never starts with it; its port is the one QEMU's window code serves.
expect(!MacIME.isOn(features: nil) && !MacIME.isOn(features: "") &&
       !MacIME.isOn(features: "bridge=on mac-ime=off") && !MacIME.isOn(features: "mac-ime=onn") &&
       !MacIME.isOn(features: "xmac-ime=on"), "mac-ime: off without the record's mac-ime=on")
expect(MacIME.isOn(features: "bridge=on mac-ime=on vulkan=off\n") && MacIME.isOn(features: "mac-ime=on"),
       "mac-ime: on with the record's mac-ime=on")
expect(MacIME.isOn(features: "mac-ime=on mac-ime=off") == false, "mac-ime: the last word counts")
expect(notch["mac-ime"] == nil && noNotch["mac-ime"] == nil, "a new VM starts without mac-ime (off by default)")
let imeArgs = MacIME.arguments(socket: "/tmp/x.ime")
expect(imeArgs == ["-chardev", "socket,id=ime0,path=/tmp/x.ime,server=on,wait=off",
                   "-device", "virtserialport,bus=vser0.0,nr=8,chardev=ime0,name=org.omacvm.ime"],
       "mac-ime: port nr 8 on vser0, after Touch ID's 7")
if let text = try? String(contentsOf: tsv, encoding: .utf8),
   let row = text.split(separator: "\n").first(where: { $0.hasPrefix("mac-ime\t") }) {
    let f = row.split(separator: "\t", omittingEmptySubsequences: false)
    expect(f.count >= 4 && f[1] == "off" && f[2] == "vm" && f[3] == "experimental,app-only",
           "mac-ime in src/features.tsv: off, vm, experimental, app-only")
} else {
    expect(false, "mac-ime in src/features.tsv")
}

// #316: the row switches while the VM is stopped: the record and a pending
// file for the next start, which runs apply for the VM's part.
let rec = "bridge=on mac-ime=off vulkan=off\n"
let s1 = MacIME.switchStopped(record: rec, pending: nil, on: true)
expect(s1.record == "bridge=on mac-ime=on vulkan=off\n" && s1.pending == "on\n", "stopped, on: record mac-ime=on, pending on")
expect(MacIME.isOn(features: s1.record), "stopped, on: the next start reads on (its port)")
let s2 = MacIME.switchStopped(record: s1.record, pending: s1.pending, on: false)
expect(s2.record == rec && s2.pending == nil, "stopped, on then off: back to the record, nothing pending")
let s3 = MacIME.switchStopped(record: "bridge=on\n", pending: nil, on: true)
expect(s3.record == "bridge=on mac-ime=on\n" && s3.pending == "on\n", "stopped, a record without mac-ime: added")
let s4 = MacIME.switchStopped(record: nil, pending: nil, on: false)
expect(s4.record == "mac-ime=off\n" && s4.pending == "off\n", "stopped, no record: one with mac-ime")
expect(MacIME.pending(nil) == nil && MacIME.pending("") == nil && MacIME.pending("onn") == nil &&
       MacIME.pending("on\n") == true && MacIME.pending("off") == false, "pending: on, off or none")
expect(MacIME.applyArguments(vm: "My VM", on: true) ==
       ["apply", "--vm", "My VM", "--vm-type", "app", "--feature", "mac-ime=on", "--yes", "--transaction"],
       "start: apply switches only mac-ime for the VM")
let stopped = MacIME.row(record: "mac-ime=off", pending: nil, running: false, busy: false, cli: true)
expect(stopped == MacIME.Row(on: false, enabled: true, note: nil), "row stopped: switchable (was greyed out, #316)")
expect(MacIME.row(record: "mac-ime=on", pending: "on", running: false, busy: false, cli: false) ==
       MacIME.Row(on: true, enabled: true, note: nil), "row stopped, pending: on, no note (the window is for the next start)")
expect(MacIME.row(record: "mac-ime=off", pending: "off", running: false, busy: false, cli: true).on == false,
       "row stopped, pending off: off")
expect(MacIME.row(record: "mac-ime=on", pending: nil, running: true, busy: false, cli: true) ==
       MacIME.Row(on: true, enabled: true, note: nil), "row running: switchable through omacvm, as before")
expect(!MacIME.row(record: nil, pending: nil, running: true, busy: false, cli: false).enabled, "row running: needs the app's omacvm")
expect(!MacIME.row(record: nil, pending: nil, running: false, busy: true, cli: true).enabled, "row busy: not switchable")

// FullPanel (#339): the VM folder's notch-mode file and what a start does.
expect(NotchArea.mode(nil) == .native && NotchArea.mode("") == .native && NotchArea.mode("native\n") == .native,
       "notch-mode: none or native is native")
expect(NotchArea.mode("fullpanel\n") == .fullpanel && NotchArea.mode(" fullpanel ") == .fullpanel,
       "notch-mode: fullpanel")
expect(NotchArea.mode("FullPanel") == .native && NotchArea.mode("on") == .native, "notch-mode: anything else is native")
let fpDir = FileManager.default.temporaryDirectory.appendingPathComponent("notch-\(getpid())")
try? FileManager.default.createDirectory(at: fpDir, withIntermediateDirectories: true)
try? NotchArea.write(.fullpanel, folder: fpDir)
expect(NotchArea.read(folder: fpDir) == .fullpanel, "write fullpanel, read fullpanel")
try? NotchArea.write(.native, folder: fpDir)
expect(NotchArea.read(folder: fpDir) == .native &&
       !FileManager.default.fileExists(atPath: fpDir.appendingPathComponent(NotchArea.fileName).path),
       "native removes the file")
try? FileManager.default.removeItem(at: fpDir)
// Made-up notches with the sizes macOS reports (points): Air 13", Pro 16".
let air = NotchGeometry(left: 640.5, right: 829.5, strip: 37, width: 1470, height: 956)
let pro16 = NotchGeometry(left: 765, right: 963, strip: 43, width: 1728, height: 1117)
expect(air.valid && pro16.valid, "notch geometry: an Air and a 16-inch Pro are valid")
expect(!NotchGeometry(left: 0, right: 100, strip: 37, width: 1470, height: 956).valid, "geometry: housing at the edge: invalid")
expect(!NotchGeometry(left: 700, right: 600, strip: 37, width: 1470, height: 956).valid, "geometry: right before left: invalid")
expect(!NotchGeometry(left: 100, right: 1400, strip: 37, width: 1470, height: 956).valid, "geometry: housing a third of the width: invalid")
expect(!NotchGeometry(left: 640, right: 830, strip: 4, width: 1470, height: 956).valid, "geometry: no strip: invalid")
expect(!NotchGeometry(left: 640, right: 830, strip: .nan, width: 1470, height: 956).valid, "geometry: NaN: invalid")
expect(NotchGeometry.strip(menuBar: 37, safeTop: 32) == 37, "strip: the menu bar's height")
expect(NotchGeometry.strip(menuBar: 0, safeTop: 32) == 33.5, "strip: menu bar hidden: the housing and a little")
expect(air.smbios == "omacvm.fullpanel=640.5x829.5x37.0x1470.0x956.0", "SMBIOS string: digits, dots and x only")
let allowed = Set("0123456789.x")
expect(pro16.smbios.split(separator: "=")[1].allSatisfy { allowed.contains($0) }, "SMBIOS value passes omacvm-app-host's filter")
let fp = NotchArea.start(mode: .fullpanel, fullScreen: true, notch: .now(air), guestReady: true)
expect(fp.fullPanel && fp.record.hasPrefix("fullpanel (Omanotch off") && fp.geometry == air,
       "start: FullPanel, full screen, notch: FullPanel with that notch")
expect(NotchArea.start(mode: .native, fullScreen: true, notch: .now(air), guestReady: true) == NotchStart(fullPanel: false, record: "native"),
       "start: native: native")
let windowed = NotchArea.start(mode: .fullpanel, fullScreen: false, notch: .now(air), guestReady: true)
expect(!windowed.fullPanel && windowed.record.hasPrefix("native (") && windowed.record.contains("in a window") && windowed.geometry == nil,
       "start: FullPanel windowed: native, says why")
let fpNoNotch = NotchArea.start(mode: .fullpanel, fullScreen: true, notch: .none, guestReady: true)
expect(!fpNoNotch.fullPanel && fpNoNotch.record.contains("no notch") && fpNoNotch.geometry == nil,
       "start: FullPanel without a notch (none now, nothing remembered): native")
let bad = NotchArea.start(mode: .fullpanel, fullScreen: true,
                          notch: .now(NotchGeometry(left: 640, right: 830, strip: 4, width: 1470, height: 956)), guestReady: true)
expect(!bad.fullPanel, "start: FullPanel with odd numbers: native")
// #716: the lid closed (the built-in display off), the notch remembered for this Mac: FullPanel with it.
let lidClosed = NotchArea.start(mode: .fullpanel, fullScreen: true, notch: .remembered(pro16), guestReady: true)
expect(lidClosed.fullPanel && lidClosed.record.hasPrefix("fullpanel (Omanotch off for this start; the built-in display is off") &&
       lidClosed.geometry == pro16 && lidClosed.record.contains("notch 765.0-963.0, strip 43.0 of 1728x1117 points"),
       "start: FullPanel, the lid closed, the notch remembered: FullPanel with it (#716)")
expect(!NotchArea.start(mode: .fullpanel, fullScreen: true, notch: .remembered(NotchGeometry(left: 640, right: 830, strip: 4, width: 1470, height: 956)),
                        guestReady: true).fullPanel, "start: a remembered notch with odd numbers: native")
expect(!NotchArea.start(mode: .native, fullScreen: true, notch: .remembered(pro16), guestReady: true).fullPanel &&
       !NotchArea.start(mode: .fullpanel, fullScreen: false, notch: .remembered(pro16), guestReady: true).fullPanel &&
       !NotchArea.start(mode: .fullpanel, fullScreen: true, notch: .remembered(pro16), guestReady: false).fullPanel,
       "start: remembered, but native, windowed or the VM not ready: native")
// Which notch a start may use (Mac.notch): the live one; the remembered one only with the built-in display off.
expect(MacNotch.of(live: air, builtinOff: false, remembered: pro16) == .now(air), "Mac notch: measured now wins")
expect(MacNotch.of(live: nil, builtinOff: true, remembered: pro16) == .remembered(pro16), "Mac notch: lid closed: remembered")
expect(MacNotch.of(live: nil, builtinOff: false, remembered: pro16) == .none,
       "Mac notch: built-in on below the notch or mirrored: none, the remembered notch not used")
expect(MacNotch.of(live: nil, builtinOff: true, remembered: nil) == .none, "Mac notch: lid closed, nothing remembered: none")
expect(MacNotch.of(live: NotchGeometry(left: 640, right: 830, strip: 4, width: 1470, height: 956), builtinOff: true, remembered: pro16) == .remembered(pro16),
       "Mac notch: odd live numbers are none")
expect(MacNotch.now(air).word == "notch" && MacNotch.remembered(air).word == "remembered" && MacNotch.none.word == "none",
       "Mac notch: the command line's words")
expect(air.panel == "1470.0x956.0" && pro16.text == "765.0x963.0x43.0x1728.0x1117.0", "notch: panel and text")
// The remembered notch: this Mac's only (a hash of its hardware UUID), one a MacBook can have.
let macA = NotchHousing.macKey(hardwareID: "00000000-0000-0000-0000-000000000716")
let macB = NotchHousing.macKey(hardwareID: "00000000-0000-0000-0000-000000000717")
expect(macA.count == 16 && macA.allSatisfy { "0123456789abcdef".contains($0) } && macA != macB && !macA.contains("0716"),
       "remembered: the Mac's key is 16 hex digits of a hash, not the UUID")
expect(NotchHousing.remembered(NotchHousing.entry(pro16, mac: macA), mac: macA) == pro16, "remembered: written and read back")
expect(NotchHousing.remembered(NotchHousing.entry(pro16, mac: macA), mac: macB) == nil, "remembered: another Mac's: none")
expect(NotchHousing.remembered(nil, mac: macA) == nil && NotchHousing.remembered("", mac: macA) == nil &&
       NotchHousing.remembered(macA, mac: macA) == nil && NotchHousing.remembered("\(macA) 765x963x43x1728", mac: macA) == nil &&
       NotchHousing.remembered("\(macA)  765x963x43x1728x1117", mac: macA) == nil &&
       NotchHousing.remembered("\(macA) 765x963x43x1728x1117 x", mac: macA) == nil &&
       NotchHousing.remembered("\(macA) 765x963x4x1728x1117", mac: macA) == nil &&
       NotchHousing.remembered(" 765x963x43x1728x1117", mac: "") == nil,
       "remembered: malformed, impossible or no key: none")
let notReady = NotchArea.start(mode: .fullpanel, fullScreen: true, notch: .now(air), guestReady: false)
expect(!notReady.fullPanel && notReady.record.contains("not ready"), "start: FullPanel, VM not ready (older VM or Omanotch off): native")
let readyDir = FileManager.default.temporaryDirectory.appendingPathComponent("notch-ready-\(getpid())")
try? FileManager.default.createDirectory(at: readyDir, withIntermediateDirectories: true)
expect(!NotchArea.guestReady(folder: readyDir, features: "omanotch=on"), "ready: no file: not ready")
FileManager.default.createFile(atPath: readyDir.appendingPathComponent(NotchArea.readyFileName).path, contents: Data())
expect(NotchArea.guestReady(folder: readyDir, features: "bridge=on omanotch=on") && NotchArea.guestReady(folder: readyDir, features: nil),
       "ready: file and Omanotch on (or not named): ready")
expect(!NotchArea.guestReady(folder: readyDir, features: "bridge=on omanotch=off\n"), "ready: Omanotch off: not ready")
try? FileManager.default.removeItem(at: readyDir)
expect(NotchArea.geometry(text: "640.5x829.5x37x1470x956") == NotchGeometry(left: 640.5, right: 829.5, strip: 37, width: 1470, height: 956),
       "geometry text: parsed")
expect(NotchArea.geometry(text: nil) == nil && NotchArea.geometry(text: "1") == nil &&
       NotchArea.geometry(text: "640x830x4x1470x956") == nil && NotchArea.geometry(text: "axbxcxdxe") == nil &&
       NotchArea.geometry(text: "640.5x829.5xx37x1470x956") == nil,
       "geometry text: malformed or impossible: none")
expect(NotchArea.geometry(text: air.text) == air, "geometry text: the text reads back")
// "Start in": one picker onto startFullScreen + the VM's notch-mode.
expect(StartIn.choices(hasNotch: true) == [.window, .fullScreen, .fullScreenNotch], "Start in: three choices with a notch")
expect(StartIn.choices(hasNotch: false) == [.window, .fullScreen], "Start in: no notch, no including-notch choice")
expect(StartIn.fullScreen.title(hasNotch: true) == "Full screen, notch via Omanotch" &&
       StartIn.fullScreen.title(hasNotch: false) == "Full screen" &&
       StartIn.fullScreenNotch.title(hasNotch: true) == "Full screen including notch, no Omanotch needed (experimental)" &&
       StartIn.window.title(hasNotch: true) == "Window", "Start in: the titles")
expect(StartIn.current(fullScreen: false, mode: .fullpanel, hasNotch: true) == .window &&
       StartIn.current(fullScreen: false, mode: .native, hasNotch: false) == .window, "Start in: window whatever the notch")
expect(StartIn.current(fullScreen: true, mode: .native, hasNotch: true) == .fullScreen, "Start in: full screen + native")
expect(StartIn.current(fullScreen: true, mode: .fullpanel, hasNotch: true) == .fullScreenNotch, "Start in: full screen + fullpanel")
expect(StartIn.current(fullScreen: true, mode: .fullpanel, hasNotch: false) == .fullScreen,
       "Start in: fullpanel on a Mac without a notch shows Full screen")
expect(!StartIn.window.fullScreen && StartIn.window.mode == nil, "Start in: Window = startFullScreen off, notch-mode kept")
expect(StartIn.fullScreen.fullScreen && StartIn.fullScreen.mode == .native, "Start in: Full screen = on + native")
expect(StartIn.fullScreenNotch.fullScreen && StartIn.fullScreenNotch.mode == .fullpanel, "Start in: including notch = on + fullpanel")
expect(StartIn.allCases.map(\.caption) == ["Window", "Full screen", "Full screen including notch"] &&
       StartIn.fullScreen.detail(hasNotch: true) == "Notch via Omanotch" && StartIn.fullScreen.detail(hasNotch: false) == nil &&
       StartIn.fullScreenNotch.detail(hasNotch: true) == "Experimental" && StartIn.window.detail(hasNotch: true) == nil &&
       StartIn.notchNote.contains("No Omanotch needed") && StartIn.notchNote.contains("Experimental"),
       "Start in: the pictures' names and lines, the rest in the note")
for c in StartIn.allCases {
    let m = c.mode ?? .fullpanel
    expect(StartIn.current(fullScreen: c.fullScreen, mode: m, hasNotch: true) == c, "Start in: \(c) round trip")
}

// Skip the notch (NotchSkip): its file, the SMBIOS string, the command for a
// running VM, and when that VM is told again (NotchSkipLive).
let skipDir = FileManager.default.temporaryDirectory.appendingPathComponent("notch-skip-\(getpid())")
try? FileManager.default.createDirectory(at: skipDir, withIntermediateDirectories: true)
expect(!NotchSkip.read(folder: skipDir), "skip: no file: off (the default)")
expect(NotchSkip.on("on\n") && !NotchSkip.on("On") && !NotchSkip.on("1") && !NotchSkip.on(nil), "skip: only \"on\" is on")
try? NotchSkip.write(true, folder: skipDir)
expect(NotchSkip.read(folder: skipDir) &&
       (try? String(contentsOf: skipDir.appendingPathComponent("notch-skip"), encoding: .utf8)) == "on\n",
       "skip: on writes notch-skip, as omacvm notch --skip does")
try? NotchSkip.write(false, folder: skipDir)
expect(!FileManager.default.fileExists(atPath: skipDir.appendingPathComponent("notch-skip").path), "skip: off removes the file")
expect((try? NotchSkip.write(false, folder: skipDir)) != nil, "skip: off twice is fine")
expect(!NotchSkip.guestReady(folder: skipDir, features: nil), "skip: not ready without apply's marker")
FileManager.default.createFile(atPath: skipDir.appendingPathComponent(NotchSkip.readyFileName).path, contents: Data())
expect(NotchSkip.guestReady(folder: skipDir, features: "omanotch=on") && !NotchSkip.guestReady(folder: skipDir, features: "omanotch=off"),
       "skip: ready with the marker and Omanotch on")
try? FileManager.default.removeItem(at: skipDir)
let smbiosValue = NotchSkip.smbios.split(separator: "=")
expect(smbiosValue.count == 2 && smbiosValue[0] == "omacvm.notchskip" && smbiosValue[1] == "1",
       "skip: SMBIOS omacvm.notchskip=1 (omacvm-app-host: OMACVM_NOTCHSKIP=1)")
let cmdOn = NotchSkip.guestCommand(true), cmdOff = NotchSkip.guestCommand(false)
expect(cmdOn.path == "/bin/sh" && cmdOn.args.count == 2 && cmdOn.args[1].contains("printf 1 > /run/omacvm/notch-skip.new") &&
       cmdOff.args[1].contains("printf 0 > ") && cmdOn.args[1].hasSuffix("mv -f /run/omacvm/notch-skip.new /run/omacvm/notch-skip"),
       "skip: the running VM gets 1 or 0 in /run/omacvm/notch-skip, in one step")
// Full-screen apps use the notch strip (NotchApps, #890): its own file, off
// by default, the same paths as Skip the notch.
let appsDir = FileManager.default.temporaryDirectory.appendingPathComponent("notch-apps-\(getpid())")
try? FileManager.default.createDirectory(at: appsDir, withIntermediateDirectories: true)
expect(!NotchApps.read(folder: appsDir), "apps: no file: off (the default)")
try? NotchApps.write(true, folder: appsDir)
expect(NotchApps.read(folder: appsDir) && !NotchSkip.read(folder: appsDir) &&
       (try? String(contentsOf: appsDir.appendingPathComponent("notch-apps"), encoding: .utf8)) == "on\n",
       "apps: on writes notch-apps (not notch-skip), as omacvm notch --apps does")
expect(!NotchApps.guestReady(folder: appsDir, features: nil), "apps: not ready without apply's marker")
FileManager.default.createFile(atPath: appsDir.appendingPathComponent(NotchApps.readyFileName).path, contents: Data())
expect(NotchApps.guestReady(folder: appsDir, features: "omanotch=on") && !NotchApps.guestReady(folder: appsDir, features: "omanotch=off"),
       "apps: ready with its marker and Omanotch on")
try? NotchApps.write(false, folder: appsDir)
expect(!NotchApps.read(folder: appsDir), "apps: off removes the file")
try? FileManager.default.removeItem(at: appsDir)
expect(NotchApps.smbios == "omacvm.notchapps=1", "apps: SMBIOS omacvm.notchapps=1 (omacvm-app-host: OMACVM_NOTCHAPPS=1)")
let appsOn = NotchApps.guestCommand(true)
expect(appsOn.args.count == 2 && appsOn.args[1].contains("printf 1 > /run/omacvm/notch-apps.new") &&
       appsOn.args[1].hasSuffix("mv -f /run/omacvm/notch-apps.new /run/omacvm/notch-apps"),
       "apps: the running VM gets 1 or 0 in /run/omacvm/notch-apps, in one step")
let t0 = Date(timeIntervalSince1970: 1_000_000)
var live = NotchSkipLive(atStart: false)
expect(!live.due(false, at: t0), "skip live: unchanged since the start: nothing to tell")
expect(live.due(true, at: t0), "skip live: switched on: tell the VM")
live.noAnswer()
expect(live.due(true, at: t0), "skip live: no answer: tell it again")
expect(live.due(false, at: t0), "skip live: no answer, then switched back: tell the VM, it may have the first switch")
live.sent(true, at: t0)
expect(!live.due(true, at: t0.addingTimeInterval(2)), "skip live: told: not again at once")
expect(live.due(true, at: t0.addingTimeInterval(NotchSkipLive.again)), "skip live: told again now and then while it differs from the start")
expect(live.due(false, at: t0.addingTimeInterval(4)), "skip live: switched back: tell the VM")
live.sent(false, at: t0.addingTimeInterval(4))
expect(!live.due(false, at: t0.addingTimeInterval(400)), "skip live: back to the start's value: no more repeats")
var liveOn = NotchSkipLive(atStart: true)
expect(!liveOn.due(true, at: t0) && liveOn.due(false, at: t0), "skip live: on at the start, switched off: tell the VM")
liveOn.sent(false, at: t0)
expect(liveOn.due(false, at: t0.addingTimeInterval(31)) && !liveOn.due(false, at: t0.addingTimeInterval(29)),
       "skip live: off while the start said on: again after 30 s (a reboot inside the VM)")

// The menu bar in full screen (#356): macOS's global preference.
if let d = UserDefaults(suiteName: "org.omacvm.test.features-menubar.\(getpid())") {
    // (Not set, the Mac's own global setting counts: not checked here.)
    d.set(false, forKey: "AppleMenuBarVisibleInFullscreen")
    expect(!NotchArea.menuBarAlwaysShown(d), "menu bar: hidden in full screen when macOS is set so")
    d.set(true, forKey: "AppleMenuBarVisibleInFullscreen")
    expect(NotchArea.menuBarAlwaysShown(d), "menu bar: always shown when macOS is set so")
    d.removePersistentDomain(forName: "org.omacvm.test.features-menubar.\(getpid())")
}

shareKeyboardTests()
isoKeyboardTests()

// #784: the Mac key layout row's two ways.
typealias MK = MacKeyLayout
expect(MK.hasChoice("de") && MK.hasChoice("de mac") && MK.hasChoice("ch de_mac") && MK.hasChoice(" ch  fr "),
       "mac key layout: a choice for the layouts with a Mac variant, either way")
expect(!MK.hasChoice("us") && !MK.hasChoice("es") && !MK.hasChoice("no") && !MK.hasChoice("ch") && !MK.hasChoice(""),
       "mac key layout: none for us, es, no (no usable Mac variant) or a bare ch")
expect(MK.keyboard("de", mac: true) == "de mac" && MK.keyboard("de mac", mac: false) == "de",
       "mac key layout: de <-> de mac")
expect(MK.keyboard("ch de", mac: true) == "ch de_mac" && MK.keyboard("ch fr_mac", mac: false) == "ch fr",
       "mac key layout: Swiss German and French")
expect(MK.keyboard("de mac", mac: true) == "de mac" && MK.keyboard("us", mac: true) == nil,
       "mac key layout: already on stays; no choice: nil")
expect(MK.isMac("se mac") && !MK.isMac("se"), "mac key layout: on for a Mac variant only")
expect(MK.envValue("ch de_mac") == "'ch de_mac'", "mac key layout: vm.env's KEYBOARD quoted as VMConfig writes it")
expect(MK.pairs.count == 12 && Set(MK.pairs.map(\.pc)).count == 12, "mac key layout: twelve layouts, each once")
expect(MK.info.contains("left Option key stays Alt") && MK.info.contains("Update VM"),
       "mac key layout: the (i) says the left Option stays Alt and when it counts")
macSetupTests()

// WebGPU and GPU compute (gpu-compute): on by default, also for a record without the word.
expect(GPUCompute.isOn(features: nil) && GPUCompute.isOn(features: "bridge=on vulkan=off\n"), "gpu-compute: on without the word")
expect(!GPUCompute.isOn(features: "bridge=on gpu-compute=off vulkan=off") && GPUCompute.isOn(features: "gpu-compute=on"),
       "gpu-compute: the record's word")
expect(GPUCompute.isOn(features: "gpu-compute=off gpu-compute=on") && GPUCompute.isOn(features: "xgpu-compute=off"),
       "gpu-compute: the last word counts, only its own")
let gcStopped = GPUCompute.row(record: "gpu-compute=on", pending: nil, running: false, vulkan: true, busy: false, cli: true)
expect(gcStopped == GPUCompute.Row(on: true, enabled: true, note: nil), "gpu-compute row: stopped VM: switched for the next start")
let gcOn = GPUCompute.row(record: nil, pending: nil, running: true, vulkan: true, busy: false, cli: true)
expect(gcOn == GPUCompute.Row(on: true, enabled: true, note: nil), "gpu-compute row: running with Vulkan: on, switchable")
let gcGL = GPUCompute.row(record: "gpu-compute=off", pending: nil, running: true, vulkan: false, busy: false, cli: true)
expect(!gcGL.on && gcGL.enabled && gcGL.note?.contains("OpenGL") == true, "gpu-compute row: OpenGL says it needs Vulkan")
expect(!GPUCompute.row(record: nil, pending: nil, running: true, vulkan: true, busy: true, cli: true).enabled &&
       !GPUCompute.row(record: nil, pending: nil, running: true, vulkan: true, busy: false, cli: false).enabled, "gpu-compute row: busy or no CLI: not switchable")
// Switched while stopped (the window hides while a VM it started runs): record + pending, set up at the next start.
let gs1 = GPUCompute.switchState.switchStopped(record: "bridge=on vulkan=off\n", pending: nil, on: false)
expect(!GPUCompute.isOn(features: gs1.record) && gs1.pending == "off\n", "gpu-compute stopped, off: the record says off, pending off")
let gs2 = GPUCompute.switchState.switchStopped(record: gs1.record, pending: gs1.pending, on: true)
expect(GPUCompute.isOn(features: gs2.record) && gs2.pending == nil, "gpu-compute switched back before a start: no pending left")
expect(GPUCompute.row(record: gs1.record, pending: gs1.pending, running: true, vulkan: true, busy: false, cli: true).note == "Being set up in the VM for this start.",
       "gpu-compute row: a pending choice while the start sets it up")
expect(GPUCompute.pendingFile == "gpu-compute-pending" && MacIME.pendingFile == "mac-ime-pending", "pending files keep their names")
expect(GPUCompute.switchState.applyArguments(vm: "V", on: false) == ["apply", "--vm", "V", "--vm-type", "app", "--feature", "gpu-compute=off", "--yes", "--transaction"],
       "gpu-compute at the start: apply's switch of it alone")
let gdir = FileManager.default.temporaryDirectory.appendingPathComponent("gc-\(getpid())")
try? FileManager.default.createDirectory(at: gdir, withIntermediateDirectories: true)
try? "bridge=on gpu-compute=on\n".write(to: gdir.appendingPathComponent("features"), atomically: true, encoding: .utf8)
try? "off\n".write(to: gdir.appendingPathComponent(GPUCompute.pendingFile), atomically: true, encoding: .utf8)
expect(GPUCompute.switchState.prepareStart(folder: gdir) == false &&
       !GPUCompute.isOn(features: try? String(contentsOf: gdir.appendingPathComponent("features"), encoding: .utf8)),
       "gpu-compute prepareStart: the pending off, the record follows")
try? FileManager.default.removeItem(at: gdir)

// Mission Control (mission-control): off unless the record says on; Omarchy 4.5 and Trackpad gestures.
expect(!MissionControl.isOn(features: nil) && !MissionControl.isOn(features: "bridge=on") &&
       MissionControl.isOn(features: "gestures=on mission-control=on"), "mission-control: off without the record's word")
expect(notch["mission-control"] == nil && noNotch["mission-control"] == nil, "a new VM starts without mission-control (off by default)")
if let text = try? String(contentsOf: tsv, encoding: .utf8),
   let row = text.split(separator: "\n").first(where: { $0.hasPrefix("mission-control\t") }) {
    let f = row.split(separator: "\t", omittingEmptySubsequences: false)
    expect(f.count >= 5 && f[1] == "off" && f[2] == "vm" && f[3] == "omarchy-45" && f[4] == "gestures",
           "mission-control in src/features.tsv: off, vm, omarchy-45 (not experimental), needs gestures")
} else {
    expect(false, "mission-control in src/features.tsv")
}
// The 4.5 rule: the same answers as src/lib/features.sh and the control centre (test_state.py).
for (rec, below) in [("4.5.0 aarch64 stable\n", false), ("5.0", false), ("4.10.1", false), ("4.0.3 omarchy-mac stable", true),
                     ("4", true), ("x", true), ("none\n", false), ("", false), ("4.5;rm", false)] {
    expect(MissionControl.omarchyBelow45(record: rec) == below, "mission-control: omarchy record '\(rec.trimmingCharacters(in: .whitespacesAndNewlines))' below 4.5: \(below)")
}
expect(!MissionControl.omarchyBelow45(record: nil), "mission-control: no omarchy record yet: the VM decides")
let mc40 = MissionControl.row(record: nil, pending: nil, omarchy: "4.0.3 omarchy-mac stable", gesturesOff: false, running: true, busy: false, cli: true)
expect(mc40 == MacIME.Row(on: false, enabled: false, note: MissionControl.needs45), "mission-control row on 4.0: off, greyed out, says Move to 4.5")
let mcNoG = MissionControl.row(record: "gestures=off", pending: nil, omarchy: "4.5.0", gesturesOff: true, running: false, busy: false, cli: true)
expect(mcNoG == MacIME.Row(on: false, enabled: false, note: MissionControl.needsGestures), "mission-control row, gestures off: greyed out, says so")
let mcOn = MissionControl.row(record: "mission-control=on", pending: nil, omarchy: "4.5.0", gesturesOff: false, running: true, busy: false, cli: true)
expect(mcOn == MacIME.Row(on: true, enabled: true, note: MissionControl.onNote), "mission-control row on, running: switchable, says how")
expect(MissionControl.row(record: "mission-control=on", pending: nil, omarchy: "4.0.3", gesturesOff: true, running: true, busy: false, cli: true).enabled,
       "mission-control row: one that is on can always go off")
expect(MissionControl.row(record: nil, pending: nil, omarchy: nil, gesturesOff: false, running: false, busy: false, cli: false)
       == MacIME.Row(on: false, enabled: true, note: nil), "mission-control row stopped: switched for the next start")
expect(!MissionControl.row(record: nil, pending: nil, omarchy: nil, gesturesOff: false, running: true, busy: true, cli: true).enabled &&
       !MissionControl.row(record: nil, pending: nil, omarchy: nil, gesturesOff: false, running: true, busy: false, cli: false).enabled,
       "mission-control row: busy or no CLI: not switchable")
let ms1 = MissionControl.switchState.switchStopped(record: "bridge=on\n", pending: nil, on: true)
expect(MissionControl.isOn(features: ms1.record) && ms1.pending == "on\n" && MissionControl.switchState.pendingFile == "mission-control-pending",
       "mission-control stopped, on: the record says on, pending on")
expect(MissionControl.switchState.applyArguments(vm: "V", on: true) == ["apply", "--vm", "V", "--vm-type", "app", "--feature", "mission-control=on", "--yes", "--transaction"],
       "mission-control at the start: apply's switch of it alone")
expect(!MissionControl.info.lowercased().contains("experimental") && MissionControl.info.contains("Gilles Goetsch (MIT)") &&
       !MissionControl.info.contains("Mission Control key") && !MissionControl.info.contains("F3"),
       "mission-control (i): not experimental, credits the plugin, never the Mission Control key")
expect(!MissionControl.subtitle.lowercased().contains("xperimental") && MissionControl.subtitle.count <= 80 &&
       ![MissionControl.needs45, MissionControl.needsGestures, MissionControl.onNote].contains(MissionControl.subtitle),
       "mission-control row text beside the picture: short, not experimental, none of the notes")

// The Apple logo's light (logo-light, #844 #845): opt-in, off by default, shown
// only on a Mac with a lit logo, or while it is on (to switch it off).
expect(!LogoLight.isOn(features: nil) && !LogoLight.isOn(features: "bridge=on") &&
       LogoLight.isOn(features: "bridge=on logo-light=on"), "logo-light: off without the record's word")
expect(!LogoLight.shown(hasLogo: false, record: nil, pending: nil) &&
       !LogoLight.shown(hasLogo: false, record: "logo-light=off", pending: "off\n"), "logo-light row: hidden on a Mac without a lit logo")
expect(LogoLight.shown(hasLogo: true, record: nil, pending: nil), "logo-light row: shown on a Mac with a lit logo, off")
expect(LogoLight.shown(hasLogo: false, record: "logo-light=on", pending: nil) &&
       LogoLight.shown(hasLogo: false, record: nil, pending: "on\n"), "logo-light row: shown while on, so it can go off")
expect(LogoLight.row(record: nil, pending: nil, running: false, busy: false, cli: false) == MacIME.Row(on: false, enabled: true, note: nil),
       "logo-light row stopped: off, switched for the next start")
expect(LogoLight.switchState.applyArguments(vm: "V", on: true).contains("logo-light=on") &&
       !LogoLight.switchState.applyArguments(vm: "V", on: true).contains("--no-mac"), "logo-light at the start: apply with the Mac side (the Bridge's logo_light)")

// Prefer VP9 on YouTube (youtube-vp9): experimental, off by default, shown
// only on a Mac without AV1 decoding, or while it is on (to switch it off).
expect(!YouTubeVP9.isOn(features: nil) && !YouTubeVP9.isOn(features: "bridge=on") &&
       YouTubeVP9.isOn(features: "bridge=on youtube-vp9=on"), "youtube-vp9: off without the record's word")
expect(YouTubeVP9.shown(decodesAV1: false, record: nil, pending: nil), "youtube-vp9 row: shown on a Mac without AV1 decoding")
expect(!YouTubeVP9.shown(decodesAV1: true, record: "youtube-vp9=off", pending: nil), "youtube-vp9 row: hidden on a Mac that decodes AV1")
expect(YouTubeVP9.shown(decodesAV1: true, record: "youtube-vp9=on", pending: nil) &&
       YouTubeVP9.shown(decodesAV1: true, record: nil, pending: "on\n"), "youtube-vp9 row: shown while on, also on an AV1 Mac, so it can go off")
expect(YouTubeVP9.row(record: nil, pending: nil, running: false, busy: false, cli: false) == MacIME.Row(on: false, enabled: true, note: nil),
       "youtube-vp9 row stopped: switched for the next start")
expect(YouTubeVP9.row(record: "youtube-vp9=off", pending: "on\n", running: true, busy: false, cli: true)
       == MacIME.Row(on: true, enabled: true, note: "Being set up in the VM for this start."), "youtube-vp9 row: a pending choice wins and says so")
expect(!YouTubeVP9.row(record: nil, pending: nil, running: true, busy: true, cli: true).enabled &&
       !YouTubeVP9.row(record: nil, pending: nil, running: true, busy: false, cli: false).enabled, "youtube-vp9 row: busy or no CLI: not switchable")
expect(YouTubeVP9.switchState.pendingFile == "youtube-vp9-pending" &&
       YouTubeVP9.switchState.applyArguments(vm: "V", on: false) == ["apply", "--vm", "V", "--vm-type", "app", "--feature", "youtube-vp9=off", "--yes", "--transaction"],
       "youtube-vp9 at the start: apply's switch of it alone")
expect(YouTubeVP9.info.hasPrefix("Experimental.") && YouTubeVP9.info.contains("1.2 W") && YouTubeVP9.info.contains("VP9 instead") &&
       YouTubeVP9.info.contains("frames") && YouTubeVP9.info.contains("chrome://extensions"),
       "youtube-vp9 (i): experimental, the watts, VP9 instead of AV1, the dropped frames, how to remove it")

// Fewer animations (fewer-animations): experimental, off by default, OmacVM's
// own border setting: Omarchy 4.0 and 4.5 alike, so no Omarchy rule in the row.
expect(!FewerAnimations.isOn(features: nil) && FewerAnimations.isOn(features: "bridge=on fewer-animations=on"),
       "fewer-animations: off without the record's word")
expect(FewerAnimations.row(record: nil, pending: nil, running: true, busy: false, cli: true)
       == MacIME.Row(on: false, enabled: true, note: nil), "fewer-animations row, running: switchable on any Omarchy")
expect(FewerAnimations.row(record: nil, pending: nil, running: false, busy: false, cli: false)
       == MacIME.Row(on: false, enabled: true, note: nil), "fewer-animations row, stopped: switched for the next start")
expect(FewerAnimations.row(record: "fewer-animations=off", pending: "on\n", running: true, busy: false, cli: true)
       == MacIME.Row(on: true, enabled: true, note: "Being set up in the VM for this start."), "fewer-animations row: a pending choice wins and says so")
expect(!FewerAnimations.row(record: nil, pending: nil, running: true, busy: true, cli: true).enabled &&
       !FewerAnimations.row(record: nil, pending: nil, running: true, busy: false, cli: false).enabled,
       "fewer-animations row: busy or no CLI: not switchable")
expect(FewerAnimations.switchState.pendingFile == "fewer-animations-pending" &&
       FewerAnimations.switchState.applyArguments(vm: "V", on: true) == ["apply", "--vm", "V", "--vm-type", "app", "--feature", "fewer-animations=on", "--yes", "--transaction"],
       "fewer-animations at the start: apply's switch of it alone")
expect(FewerAnimations.info.hasPrefix("Experimental.") && FewerAnimations.info.contains("0.43 W") &&
       FewerAnimations.info.contains("border") && FewerAnimations.info.contains("Every other animation, blur and shadows stay") &&
       FewerAnimations.info.contains("stays Omarchy's") && !FewerAnimations.info.contains("Needs Omarchy 4.5"),
       "fewer-animations (i): experimental, the Air's border figure, only the border, Omarchy's toggle stays Omarchy's")

expect(PresentDirectInfo.text.hasPrefix("Experimental.") && PresentDirectInfo.text.contains("No saving measured yet") &&
       PresentDirectInfo.text.contains("Off: every frame is copied as before.") && PresentDirectInfo.text.contains("GPU safe mode turns it off") &&
       !PresentDirectInfo.text.contains("NO_SAVING"),
       "show frames directly (i): experimental, says plainly that no saving was measured here, what off does")

// Battery saver: the top switch of the battery-saving switches.
typealias BS = BatterySaver
let allOff: [BS.Item] = BS.Child.allCases.map { BS.Item($0, on: false) }
expect(BS.Child.allCases.map(\.title) == ["VM CPU clock saver", "Pause drawing while hidden", "Fewer animations", "HDR only in full screen",
                                          "Prefer VP9 on YouTube", "Pointer on its own layer", "Draw only what changed",
                                          "Show frames directly"],
       "battery saver: the eight switches, the ones that work at once first")
expect(!BS.isOn(allOff) && BS.subtitle(allOff) == BS.offText && BS.accessibilityHint(allOff) == "0 of 8 on",
       "battery saver: all off: off, the plain line")
expect(BS.changes(allOff, to: true) == BS.Child.allCases, "battery saver on from all off: all eight")
// The M1 Max of the design: HDR display, no AV1 decoder, HDR off (HDR only in full screen greyed), three on.
let m1: [BS.Item] = [BS.Item(.vcpuClockSaver, on: true), BS.Item(.pauseWhileHidden, on: true), BS.Item(.fewerAnimations, on: true),
                     BS.Item(.hdrFullScreenOnly, enabled: false, on: false), BS.Item(.youtubeVP9, on: false),
                     BS.Item(.pointerPlane, on: false), BS.Item(.presentTiles, on: false),
                     BS.Item(.presentDirect, on: false)]
expect(BS.isOn(m1) && BS.subtitle(m1) == "3 of 8 on." && BS.accessibilityHint(m1) == "3 of 8 on",
       "battery saver, some on: on, the count over the shown switches, and VoiceOver says it")
expect(BS.changes(m1, to: true) == [.youtubeVP9, .pointerPlane, .presentTiles, .presentDirect],
       "battery saver on: only the shown, switchable ones that are off; never HDR only in full screen while HDR is off")
expect(BS.changes(m1, to: false) == [.vcpuClockSaver, .pauseWhileHidden, .fewerAnimations], "battery saver off: every one that is on")
// After the top switch on the M1 Max: 7 of 8 (the greyed one stays off): never a false "all on".
let m1on = m1.map { BS.Item($0.child, shown: $0.shown, enabled: $0.enabled, on: $0.on || $0.enabled) }
expect(BS.subtitle(m1on) == "7 of 8 on." && BS.accessibilityHint(m1on) == "7 of 8 on", "battery saver: a greyed switch keeps all on from showing")
// A greyed switch that is on (clock saver, then GPU safe mode): off still writes its key; it counts.
let safe: [BS.Item] = [BS.Item(.vcpuClockSaver, enabled: false, on: true)] + allOff.dropFirst()
expect(BS.changes(safe, to: false) == [.vcpuClockSaver] && BS.changes(safe, to: true) == Array(BS.Child.allCases.dropFirst()),
       "battery saver: a greyed switch that is on goes off with the top switch, and is never turned on by it")
// A Mac mini M4: AV1 decoder (no VP9 row), no HDR display: six shown, hidden ones out of every count and change.
let mini: [BS.Item] = BS.Child.allCases.map { c in
    BS.Item(c, shown: c != .youtubeVP9 && c != .hdrFullScreenOnly, on: c == .pointerPlane) }
expect(BS.subtitle(mini) == "1 of 6 on." && !BS.changes(mini, to: true).contains(.youtubeVP9) &&
       !BS.changes(mini, to: true).contains(.hdrFullScreenOnly) && BS.changes(mini, to: true).count == 5,
       "battery saver on a Mac mini: n of 6, the hidden ones never switched")
let hiddenOn: [BS.Item] = [BS.Item(.youtubeVP9, shown: false, on: true)] + allOff.filter { $0.child != .youtubeVP9 }
expect(!BS.isOn(hiddenOn) && BS.changes(hiddenOn, to: false).isEmpty, "battery saver: a hidden switch neither counts nor goes off")
let allOn: [BS.Item] = BS.Child.allCases.map { BS.Item($0, on: true) }
expect(BS.subtitle(allOn) == BS.allOnText && BS.accessibilityHint(allOn) == "8 of 8 on" && BS.changes(allOn, to: true).isEmpty,
       "battery saver: all on: the next-start line, nothing to switch on")
expect(BS.Child.allCases.filter(\.isVMFeature) == [.fewerAnimations, .youtubeVP9], "battery saver: the VM's own two switches")
expect(BS.info.hasPrefix("Experimental.") && BS.info.contains("never turns those needs on") && BS.info.contains("next start of the VM"),
       "battery saver (i): experimental, needs never turned on, what counts when")

// A USB security key (security-key): off unless the record says on; its port
// after drag and drop's; switched while the VM is stopped as Mac input.
expect(!SecurityKey.isOn(features: nil) && !SecurityKey.isOn(features: "bridge=on security-key=off") &&
       !SecurityKey.isOn(features: "xsecurity-key=on") && SecurityKey.isOn(features: "bridge=on security-key=on\n"),
       "security-key: on only with the record's security-key=on")
expect(notch["security-key"] == nil && noNotch["security-key"] == nil, "a new VM starts without security-key (off by default)")
expect(SecurityKey.arguments(socket: "/tmp/x.fido") ==
       ["-chardev", "socket,id=fido0,path=/tmp/x.fido,server=on,wait=off",
        "-device", "virtserialport,bus=vser0.0,nr=11,chardev=fido0,name=org.omacvm.fido"],
       "security-key: port nr 11 on vser0, after drag and drop's 10")
expect(![MacIME.portNumber, 9, 10].contains(SecurityKey.portNumber), "security-key: its own port number")
if let text = try? String(contentsOf: tsv, encoding: .utf8),
   let row = text.split(separator: "\n").first(where: { $0.hasPrefix("security-key\t") }) {
    let f = row.split(separator: "\t", omittingEmptySubsequences: false)
    expect(f.count >= 5 && f[1] == "off" && f[2] == "vm" && f[3] == "experimental,app-only" && f[4] == "-",
           "security-key in src/features.tsv: off, vm, experimental, app-only, needs nothing")
} else {
    expect(false, "security-key in src/features.tsv")
}
expect(SecurityKey.row(record: "security-key=off", pending: "on\n", running: false, busy: false, cli: false) ==
       MacIME.Row(on: true, enabled: true, note: nil), "security-key row stopped: the pending choice, switchable without omacvm")
expect(SecurityKey.row(record: "security-key=on", pending: "on\n", running: true, busy: false, cli: true).note != nil &&
       !SecurityKey.row(record: nil, pending: nil, running: true, busy: false, cli: false).enabled &&
       !SecurityKey.row(record: nil, pending: nil, running: false, busy: true, cli: true).enabled,
       "security-key row running: through omacvm, a note while it is set up; busy: not switchable")
expect(SecurityKey.info.hasPrefix("Experimental.") && SecurityKey.info.contains("restart"), "security-key (i): experimental, needs a restart")

print(failures == 0 ? "all passed" : "\(failures) failed")
exit(failures == 0 ? 0 : 1)
