import AppKit
import AVFoundation
import Foundation
import OmacVMFeatures
import OmacVMFIDO
import OmacVMAudio
import OmacVMAuth
import OmacVMDrop
import OmacVMMedia
import OmacVMNet
import OmacVMUpdate
import OmacVMUSB
import OmacVMDesktop
import OmacVMWindow

/// Runs one VM: QEMU with its own Cocoa window (VirGL), a QMP socket for
/// power and pause, and the Mac's sleep and wake.
@MainActor
final class Runner {
    let config: VMConfig
    private(set) var process: Process?
    private let sleep = VMHostSleepCoordinator()
    private var gpuMemory: GPUMemoryWatch?
    private var featuresRoute: ControlCentreRoute?
    private var observers: [NSObjectProtocol] = []
    var onExit: ((Int32) -> Void)?

    init(config: VMConfig) { self.config = config }

    var isRunning: Bool { process?.isRunning ?? false }

    /// The sound path of this start (Settings.audioThread), fixed when it
    /// starts so QEMU's options, its environment and the delay the VM is
    /// told all agree.
    private var startAudioThread: Bool?
    var audioThread: Bool { startAudioThread ?? Settings.audioThread }
    /// The Mac's output was wireless (AirPods) when this start began (#548):
    /// the own thread then gives CoreAudio the main loop path's queue.
    var audioWireless: Bool { audioFramesStart > 0 }

    /// virtio-gpu outputs: the window and up to four more Mac displays.
    static let maxOutputs = 5

    func arguments() -> [String] {
        let c = config
        // QEMU option values split at commas; a comma in a value is written twice.
        func q(_ s: String) -> String { s.replacingOccurrences(of: ",", with: ",,") }
        // Omarchy draws its own pointer once omacvm apply has written guest-pointer;
        // older VMs keep the Mac's pointer.
        let guestPointer = FileManager.default.fileExists(
            atPath: c.folder.appendingPathComponent("guest-pointer").path)
        let g = Runner.graphicsPlan(c, fallbackOnce: openGLOnce)
        graphics = g
        // Ghostty on the Mac's GPU: one answer for the guest and qemu.log (start()).
        ghosttyGPU = Settings.ghosttyGPUStart(venus: g.venus, driver: Runner.vulkanDriverKind)
        var a: [String] = [
            "-name", q(c.name),
            // M1/M2 with Vulkan: a high PCI window that fits their address
            // space, for Venus's host memory window (Graphics.highWindowGB;
            // only with a QEMU that takes it: runtimeHasSmallHighWindow).
            "-machine", "virt,gic-version=3" + (g.highWindowGB.map { ",highmem-mmio-size=\($0)G" } ?? ""),
            "-accel", "hvf",
            // HVF has no usable guest PMU on Apple Silicon.
            "-cpu", "host,pmu=off",
            "-smp", "\(c.cpus),sockets=1,cores=\(c.cpus),threads=1",
            "-m", "\(c.memoryMB)M",
            "-nodefaults",
            "-action", "reboot=reset,shutdown=poweroff",
            // The firmware boots at once instead of waiting 5 s for a key
            // (Settings.firmwareWait; it sets the VM's Timeout variable each start).
            "-boot", "menu=on,splash-time=\(Settings.firmwareWait * 1000)",
            // UEFI firmware (read-only) and this VM's own boot variables.
            "-drive", "if=pflash,format=raw,readonly=on,file=\(q(Paths.firmware.path))",
            "-drive", "if=pflash,format=raw,file=\(q(c.efiVars.path))",
            "-drive", "if=none,id=disk,file=\(q(c.disk.path)),format=raw,cache=writeback,discard=unmap",
            "-device", "nvme,serial=omacvm,drive=disk,bootindex=0",
        ] + networkArguments() + [
            // One output per Mac display in full screen (Virtual-1 is the window;
            // QEMU's window code opens the others): the built-in and four more.
            // Venus (Vulkan: the VM's Graphics setting, see Graphics.swift)
            // needs blobs and a host memory window for them.
            "-device", "virtio-gpu-gl-pci,max_outputs=\(Runner.maxOutputs),xres=1920,yres=1080,romfile=\(g.venus ? ",blob=true,venus=true,hostmem=\(g.hostmemMB)M" : "")",
            "-display", "cocoa,gl=on,show-cursor=\(guestPointer ? "off" : "on"),zoom-to-fit=on,full-screen=\(Settings.startFullScreen ? "on" : "off"),full-grab=on,immersive=\(Settings.keepDockAway ? "on" : "off"),swap-opt-cmd=off",
            "-device", "virtio-keyboard-pci,romfile=",
            "-device", "virtio-tablet-pci,romfile=",
            "-object", "rng-random,id=rng0,filename=/dev/urandom",
            "-device", "virtio-rng-pci,rng=rng0",
            // Linux reports free memory; QEMU's reclaim fix gives those pages
            // back to macOS (ADR 0062; OMACVM_RECLAIM_REUSABLE=0, or macOS
            // keeping them, leaves them held until QEMU quits).
            "-device", "virtio-balloon-pci,free-page-reporting=on",
            // No recording without the microphone permission: QEMU's recording
            // would wait minutes for an answer (silence, and a sound that
            // starts meanwhile waits too).
            "-audiodev", Runner.audiodev(thread: audioThread, wireless: audioWireless, mic: Runner.micAllowed),
            "-device", "intel-hda,id=hda0,romfile=",
            // The codec paces the guest's sound (no catch-up after a stalled
            // main loop); audioClassic keeps QEMU's own timing.
            "-device", "hda-micro,bus=hda0.0,audiodev=snd0\(Settings.audioClassic ? ",pace=off" : "")",
            "-serial", "none",
            "-monitor", "none",
            "-qmp", "unix:\(q(c.qmpSocket.path)),server=on,wait=off",
        ]
        // This runtime shows a Vulkan window Hyprland imports (virgl-set-type-without-egl.patch),
        // with MoltenVK and with KosmicKrisp: the guest then keeps Mesa's normal Vulkan present,
        // not the software copy (omacvm-vulkan-present); the Mac copies each frame into GL.
        a += ["-smbios", "type=11,value=omacvm.vkwindows=1"]
        // Chrome, Chromium and Brave on Vulkan (virgl-venus-classic-import.patch, ADR 0084):
        // KosmicKrisp takes the OpenGL buffers these browsers show, the same way Vulkan windows
        // go without a copy, so the guest switches them over (venus/browser.sh). Not in an HDR
        // start (10-bit and half-float buffers) or with Show frames directly (scanout
        // buffers in IOSurfaces of their own): those are not shared.
        if g.venus, Runner.vulkanDriverKind == .kosmicKrisp, Settings.vkWindowsNoCopy, !hdr.on, !direct.on {
            a += ["-smbios", "type=11,value=omacvm.vkbrowser=1"]
        }
        // This runtime moves the guest's pointer up into Omanotch's hidden NOTCH
        // output when the Mac's pointer leaves for the strip (omacvm-cocoa-notch-park):
        // notchcast then never hides the guest's cursor (that lagged by Hyprland's tick).
        a += ["-smbios", "type=11,value=omacvm.notchpointer=1"]
        // This runtime draws the frames VA-API converts to RGB (virgl-shader-sampler-swizzle.patch):
        // the guest's VA driver shim then gives Chromium surfaces it can hand back to VA-API
        // (omacvm_drv_video.c), so Chrome decodes on the media engine.
        a += ["-smbios", "type=11,value=omacvm.vaexport=1"]
        // This runtime decodes video beside its GPU thread (virgl-videotoolbox-decode-async.patch):
        // the shim then lets Chromium's decoder wait for each picture, not the Mac's GPU thread,
        // and lifts its 1080p limit. OMACVM_VIDEO_DECODE_SYNC=1 (QEMU waits for each picture, as
        // in 3.2.0) leaves the marker out, so the guest is as in 3.2.0 too.
        if ProcessInfo.processInfo.environment["OMACVM_VIDEO_DECODE_SYNC"] != "1" {
            a += ["-smbios", "type=11,value=omacvm.vadecasync=1"]
        }
        // This runtime samples a texture at the size the guest says (virgl-resource-logical-size.patch):
        // the shim then tells it each video surface's own size (Mesa rounds the planes up to 16), so
        // apps that show the surface draw exactly the picture. OMACVM_VIDEO_LOGICAL=0 (the runtime
        // ignores those sizes) leaves the marker out, so the guest is as in 3.2.10 too.
        if ProcessInfo.processInfo.environment["OMACVM_VIDEO_LOGICAL"] != "0" {
            a += ["-smbios", "type=11,value=omacvm.valogical=1"]
        }
        // FullPanel (NotchArea): the camera housing for the guest's bar, which
        // then sits in the strip beside the notch (omacvm-app-host -> host.env;
        // the bar and notchcast read it). Native starts send nothing.
        if notchStart.fullPanel, let g = notchStart.geometry {
            a += ["-smbios", "type=11,value=\(g.smbios)"]
        }
        // Skip the notch (NotchSkip): the bar beside the notch, either full screen.
        if notchSkip {
            a += ["-smbios", "type=11,value=\(NotchSkip.smbios)"]
        }
        // Full-screen apps use the notch strip (NotchApps, #890): FullPanel's bar.
        if notchApps {
            a += ["-smbios", "type=11,value=\(NotchApps.smbios)"]
        }
        // HDR and 10-bit colour (Settings.hdrStart): the guest loads its 10-bit
        // virtio-gpu driver and runs Virtual-1 at 10 bits (omacvm-app-host).
        // Not omacvm.hdr: an older guest takes that as PQ output.
        if hdr.on {
            a += ["-smbios", "type=11,value=omacvm.deepcolor=1"]
        }
        // Experimental: the guest's pointer on the cursor plane, shown by the
        // Mac's cursor (omacvm_app.lua reads it from host.env; QEMU: OMACVM_HW_CURSOR).
        if Settings.macPointer {
            a += ["-smbios", "type=11,value=omacvm.hwcursor=1"]
        }
        // Pointer on its own layer (experimental): the guest loads its virtio-gpu
        // driver with the cursor plane shown and Hyprland puts the pointer there
        // (omacvm-virtio-gpu-load, omacvm_app.lua). QEMU's pointer layers show it
        // over every display's window. 2: this QEMU does (3.2.4 and older sent 1
        // and showed it over the main window only; a guest from then would leave
        // the other displays without a pointer, #554, so it gets 2 and draws its
        // own).
        if Settings.pointerPlane {
            a += ["-smbios", "type=11,value=omacvm.pointerplane=2"]
        }
        // Ghostty on the Mac's GPU (Settings.ghosttyGPUStart, experimental): the
        // guest's EGL vendor library starts Ghostty on Zink over Venus with
        // OpenGL 4.3 (omacvm_egl.c reads host.env). Only with Vulkan on
        // KosmicKrisp; otherwise nothing is sent and Ghostty stays on the CPU.
        if ghosttyGPU.on {
            a += ["-smbios", "type=11,value=\(GhosttyGPU.smbios)"]
        }
        // Copy only what changed (Settings.partialPresentStart, on by default
        // for SDR starts) and Draw only what changed (Settings.presentTilesStart,
        // experimental): the guest loads OmacVM's virtio-gpu driver for its
        // Linux 7.4 damage fix, so QEMU gets what changed in each frame
        // (omacvm-virtio-gpu-load; a 7.4 kernel keeps its stock driver, which
        // has the fix). Both off, or GPU safe mode: nothing sent, the stock
        // driver as before (ADR 0049's amendment of 2026-11-16).
        if tiles.on || partial.on {
            a += ["-smbios", "type=11,value=omacvm.damage=1"]
        }
        let console = c.folder.appendingPathComponent("logs/console.log").path
        a += ["-device", "virtio-serial-pci,id=vser0",
              "-chardev", "file,id=hvc0,path=\(q(console))",
              "-device", "virtconsole,bus=vser0.0,nr=0,chardev=hvc0",
              // QEMU guest agent: a clean shutdown even when the power key is ignored.
              "-chardev", "socket,id=qga0,path=\(q(c.agentSocket.path)),server=on,wait=off",
              "-device", "virtserialport,bus=vser0.0,nr=1,chardev=qga0,name=org.qemu.guest_agent.0",
              // The clipboard, both ways (omacvm-clipboard in the VM).
              "-chardev", "socket,id=clip0,path=\(q(c.clipboardSocket.path)),server=on,wait=off",
              "-device", "virtserialport,bus=vser0.0,nr=2,chardev=clip0,name=org.omacvm.clipboard",
              // The Mac's battery (omacvm-battery in the VM, from try-omarchy).
              "-chardev", "socket,id=batt0,path=\(q(c.batterySocket.path)),server=on,wait=off",
              "-device", "virtserialport,bus=vser0.0,nr=3,chardev=batt0,name=org.omacvm.battery",
              // The Mac's camera, while a Linux app reads it (omacvm-camera in the VM).
              "-chardev", "socket,id=cam0,path=\(q(c.cameraSocket.path)),server=on,wait=off",
              "-device", "virtserialport,bus=vser0.0,nr=4,chardev=cam0,name=org.omacvm.camera",
              // The displays: QEMU's window code tells the VM the Mac's arrangement,
              // the VM says where its outputs are and whether it wants the
              // external displays (omacvm-displays in the VM).
              "-chardev", "socket,id=disp0,path=\(q(c.displaySocket.path)),server=on,wait=off",
              "-device", "virtserialport,bus=vser0.0,nr=5,chardev=disp0,name=org.omacvm.display",
              // The control centre's requests (omacvm in the VM), passed on to OmacVM Bridge.
              "-chardev", "socket,id=ctl0,path=\(q(c.controlSocket.path)),server=on,wait=off",
              "-device", "virtserialport,bus=vser0.0,nr=6,chardev=ctl0,name=org.omacvm.control"]
        // Touch ID (docs/adr/0041): the VM's PAM client asks through it, the
        // app passes it on to OmacVM Bridge (AuthRelay). Every VM has it from
        // its start, whatever the setting, so turning Touch ID on later works
        // at once (3.0.3: only with touch-id on at the start, so one more
        // restart). While Touch ID is off nothing in the VM opens it (no PAM
        // line, no client; root's alone by udev rule) and the Bridge has no
        // key for the VM: it answers "off". A port on vser0 moves no PCI
        // device; the VM finds it by its name.
        a += ["-chardev", "socket,id=auth0,path=\(q(c.authSocket.path)),server=on,wait=off",
              "-device", "virtserialport,bus=vser0.0,nr=7,chardev=auth0,name=org.omacvm.auth"]
        // AirPods and media controls (docs/adr/0058): the VM's player as the
        // Mac's Now Playing (omacvm-media in the VM, MediaSession here). Every
        // VM has it, whatever the switch, so the switch works at once; nothing
        // is written to it before the VM's agent says hello.
        a += MediaPort.arguments(socket: q(c.mediaSocket.path))
        // The Mac's input methods (mac-ime, experimental; docs/adr/0043): only
        // for a VM whose record says on, so every other VM starts as before.
        // QEMU's window code serves it (OMACVM_IME_SOCKET below).
        if links.macIME {
            a += MacIME.arguments(socket: q(c.imeSocket.path))
        }
        // A USB security key (security-key, experimental; docs/security-key.md):
        // only for a VM whose record says on; this app serves the port once
        // QEMU runs (startSecurityKey).
        if links.securityKey {
            a += SecurityKey.arguments(socket: q(c.fidoSocket.path))
        }
        // The fast network: an empty PCIe slot for the user network's NIC
        // should vmnet fail while the VM runs (useUserNetwork). Last,
        // so no other device moves.
        if network.vmnet { a += ["-device", "pcie-root-port,id=netfb"] }
        // The VM's USB devices (off by default; docs/usb.md): with the switch
        // on, an empty xHCI controller; the app adds a device only when the
        // user says so (USBRun). After everything else, so no other device moves.
        let usbMemory = USBMemory.load(folder: c.folder)
        usbOn = USBSwitch.isOn(folder: c.folder)
        usbRecord = usbOn ? "on (asks" + (usbMemory.devices.isEmpty ? ")" : "; remembered: \(usbMemory.record))") : "off"
        a += USBSwitch.arguments(on: usbOn)
        // The Mac folder (off by default): last, so turning it on or off
        // moves no other device (the VM finds it by its tag, wherever it is).
        let share = MacFolder.plan(c)
        macFolder = share.record
        a += share.arguments
        // The home disk (HOME_GB in vm.env only; docs/adr/0077): after the
        // devices above, so a VM that gets one later keeps them where they
        // were (the VM finds its home by the file system's label).
        a += HomeDisk.arguments(path: c.homeDisk.map { q($0.path) })
        // Drag and drop (drag-drop on only; docs/drag-and-drop.md): its port
        // and the read-only drop share after everything, the Mac folder too,
        // so turning it on or off moves no other device (DropPlan.finish).
        a = DropPlan.finish(arguments: a, on: links.dragDrop, folder: c.dropFolder.path, portSocket: q(c.dropPortSocket.path))
        // A touch screen for the VM, only with the Touch display switch
        // (experimental, off by default) on a Mac with one (#843): QEMU's
        // window sends a pinch's two fingers to it (TouchDisplay). Last of
        // all, so no other device moves with or without it; the VM finds it
        // by what it is.
        touchSetting = Settings.touchDisplay
        touchScreen = TouchDisplay.wanted(setting: touchSetting)
        return a + TouchDisplay.arguments(on: touchScreen)
    }

    /// The VM's touch screen at this start (TouchDisplay).
    private(set) var touchScreen = false
    private var touchSetting = false

    /// The USB switch at this start (USBSwitch), and its qemu.log record.
    private(set) var usbOn = false
    private var usbRecord = "off"
    /// The devices while the VM runs (switch on only).
    private var usb: USBRun?

    /// What the last start did with the Mac folder (MacFolderPlan's record).
    private(set) var macFolder = "off"

    /// Drag and drop while the VM runs (drag-drop on only), and this start's qemu.log record.
    private var drop: DropServer?
    private var dropPeer: DropPeer?
    private var dropRecord = "off"

    /// The display for the VM's window: under the pointer, else the one with
    /// the active menu bar; nil with one display.
    static func placement() -> UInt32? {
        let screens = NSScreen.screens.compactMap { s -> WindowPlacement.Screen? in
            guard let id = s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID else { return nil }
            return WindowPlacement.Screen(id: id, frame: s.frame)
        }
        let menuBar = NSScreen.main?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
        return WindowPlacement.display(pointer: NSEvent.mouseLocation, screens: screens, menuBar: menuBar)
    }

    /// QEMU shows a window now (on any display).
    nonisolated static func hasWindow(_ pid: pid_t) -> Bool {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return list.contains { $0[kCGWindowOwnerPID as String] as? Int32 == pid && $0[kCGWindowLayer as String] as? Int == 0 }
    }

    /// The graphics this start got (Graphics.swift).
    private(set) var graphics: GraphicsPlan?

    /// The Vulkan driver a start on this Mac gets (Graphics.vulkanDriverKind).
    static var vulkanDriverKind: VulkanDriverKind {
        Graphics.vulkanDriverKind(macOSMajor: ProcessInfo.processInfo.operatingSystemVersion.majorVersion,
                                  kosmicKrisp: runtimeHasKosmicKrisp, environment: ProcessInfo.processInfo.environment)
    }

    /// The runtime has KosmicKrisp (release builds; Venus uses it on macOS 26+).
    static var runtimeHasKosmicKrisp: Bool {
        let lib = Paths.qemu.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("lib/libvulkan_kosmickrisp.dylib")
        return FileManager.default.fileExists(atPath: lib.path)
    }

    /// The runtime's QEMU takes a small high PCI window (our patch; an app
    /// with an older runtime keeps 256 MB on M1/M2).
    static var runtimeHasSmallHighWindow: Bool { RuntimeQEMU.takesSmallHighWindow }

    /// The VM's Graphics setting on this Mac now: the macOS version, whether
    /// the runtime has KosmicKrisp, whether the VM has its Venus driver.
    /// `fallbackOnce`: this start's Vulkan try just fell back (OpenGL once).
    static func graphicsPlan(_ c: VMConfig, fallbackOnce: String? = nil) -> GraphicsPlan {
        // QEMU's binary is read only where the window matters (M1/M2).
        let bits = Mac.vmAddressBits
        let small = (bits ?? Graphics.highPCIWindowBits) >= Graphics.highPCIWindowBits || runtimeHasSmallHighWindow
        let forced = FileManager.default.fileExists(atPath: c.folder.appendingPathComponent("vulkan").path)
        return Graphics.plan(choice: Graphics.read(folder: c.folder),
                             macOSMajor: ProcessInfo.processInfo.operatingSystemVersion.majorVersion,
                             kosmicKrisp: runtimeHasKosmicKrisp,
                             driverReady: Graphics.driverReady(folder: c.folder), forced: forced,
                             macMemoryGB: Mac.memoryGB, vmMemoryGB: c.memoryMB / 1024,
                             ipaBits: bits, smallHighWindow: small,
                             fallback: Graphics.fallback(folder: c.folder), fallbackOnce: fallbackOnce,
                             environment: ProcessInfo.processInfo.environment)
    }

    // MARK: A Vulkan start that shows nothing (VenusStartWatch)

    /// Set when this start with Vulkan showed nothing and QEMU is being
    /// stopped for it (or QEMU exited at once): the caller (main.swift
    /// onExit) starts the VM again on OpenGL. keep: record it in
    /// graphics-fallback (OpenGL until Vulkan is chosen again); else
    /// openGLOnce for that start only.
    private(set) var venusFallback: (why: String, keep: Bool)?
    /// Set by the caller before start: Vulkan just fell back for this start.
    var openGLOnce: String?
    /// QEMU stopped at once: another app or Mac has the VM's disk open (VMOpen.diskLocked).
    private(set) var diskLocked = false
    /// The user (or the app) asked QEMU to stop: an exit is no Vulkan failure.
    private var stopAsked = false
    private var startedAt = Date()
    private var venusWatch = VenusStartWatch()
    private var hostAsleep = false

    /// Polls QMP and the VM's logs every 3 s while VenusStartWatch says
    /// wait; QMP off the main thread (it blocks up to 2 s per call).
    private func watchVenusStart() {
        let c = config
        venusWatch = VenusStartWatch(smallAddressSpace:
            (Mac.vmAddressBits ?? Graphics.highPCIWindowBits) < Graphics.highPCIWindowBits)
        let qmpPath = c.qmpSocket.path
        let console = c.folder.appendingPathComponent("logs/console.log").path
        let qemuLog = c.folder.appendingPathComponent("logs/qemu.log").path
        let pid = process?.processIdentifier
        Task { [weak self] in
            var last = Date()
            while true {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                guard let self, self.isRun(pid) else { return }
                if self.hostAsleep { last = Date(); continue }
                let poll = await Task.detached(operation: {
                    Runner.venusPoll(qmpPath: qmpPath, console: console, qemuLog: qemuLog)
                }).value
                guard self.isRun(pid) else { return }
                if self.hostAsleep { last = Date(); continue }
                let now = Date()
                let verdict = self.venusWatch.poll(poll, seconds: now.timeIntervalSince(last))
                last = now
                switch verdict {
                case .wait: continue
                case .fine: return
                case .note(let line):
                    // Not "OmacVM: graphics:": omacvm check and the control
                    // centre read the last such line as this start's record.
                    self.appendLog("OmacVM: Vulkan start: \(line)")
                case .fallBack(let why, let graceful, let keep):
                    // The user stopped the VM already: no OpenGL start.
                    if self.stopAsked { return }
                    self.venusFallback = (why, keep)
                    self.appendLog("OmacVM: Vulkan start: \(Graphics.didNotStart): \(why); stopping this start and starting again on OpenGL")
                    if graceful {
                        self.powerDown(byApp: true)
                        try? await Task.sleep(nanoseconds: 60_000_000_000)
                        if self.isRun(pid) { self.forceStop(byApp: true) }
                    } else {
                        self.forceStop(byApp: true)
                    }
                    return
                }
            }
        }
    }

    nonisolated static func venusPoll(qmpPath: String, console: String, qemuLog: String) -> VenusStartWatch.Poll {
        var p = VenusStartWatch.Poll(answered: false)
        let size = (try? FileManager.default.attributesOfItem(atPath: console)[.size] as? Int) ?? 0
        p.consoleOutput = size > 0
        // qemu.log stays small while starting (a few KB).
        if let log = try? String(contentsOfFile: qemuLog, encoding: .utf8) {
            p.noPicture = log.contains("no picture from the guest")
        }
        guard let qmp = try? QMPConnection(socketPath: qmpPath, identifierPrefix: "omacvm-venus") else { return p }
        defer { qmp.close() }
        guard let status = try? qmp.execute("query-status") else { return p }
        p.answered = true
        p.paused = status["status"] as? String == "paused"
        if let r = try? qmp.execute("human-monitor-command", arguments: ["command-line": "info pci"]),
           let text = r["text"] as? String {
            p.pciMapped = VenusStartWatch.pciMapped(text)
        }
        return p
    }

    /// The path the network took at the last start (FastNetwork).
    private(set) var network = FastNetwork.Choice(vmnet: false, mac: FastNetwork.defaultMAC, record: "slirp off")
    /// This start on QEMU's user network although the fast network is on, and
    /// why (its service needs an update the person did not make now).
    var userNetwork: String?
    /// The VM asks for more than this Mac allows (VMConfig.startSizeNote): logged at the start.
    var sizeNote: String?
    /// Is this Mac set up for the VM, and what was asked before this start
    /// (AppDelegate.askMacHelpers): logged at the start. nil: not looked at
    /// (a restart of the same start).
    var helpersNote: String?

    private func networkArguments() -> [String] {
        let c = config
        let choice = FastNetwork.choose(for: c, userNetwork: userNetwork)
        network = choice
        if choice.vmnet {
            // vmnet (shared, its own 192.168.77.0/24: the Mac is .1) through omacvm-netd; QEMU
            // connects again within a second if the daemon restarts. The NIC
            // sits right on it: through a QEMU hub (to swap networks) VM -> Mac
            // lost a quarter of its speed. The fallback adds a NIC instead.
            return ["-netdev", "stream,id=fast,server=off,reconnect-ms=1000,addr.type=unix,addr.path=\(FastNetwork.socket)",
                    "-device", "virtio-net-pci,id=nic0,netdev=fast,mac=\(choice.mac),romfile="]
        }
        // QEMU's user network: the Mac is 10.0.2.2 for the VM; SSH from the Mac on 127.0.0.1.
        return ["-netdev", "user,id=net0,hostfwd=tcp:127.0.0.1:\(c.sshPort)-:22",
                "-device", "virtio-net-pci,netdev=net0,mac=\(choice.mac),romfile="]
    }

    func start() throws {
        let c = config
        startAudioThread = Settings.audioThread
        (audioDeviceStart, audioFramesStart) = AudioLatencyWatch.outputNow()
        try FileManager.default.createDirectory(at: c.folder.appendingPathComponent("logs"),
                                                withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: c.qmpSocket)
        try? FileManager.default.removeItem(at: c.displaySocket)
        try? FileManager.default.removeItem(at: c.mediaSocket)
        // QEMU empties the console log only when it opens it: the last
        // boot's text would tell the Vulkan start watch the firmware ran.
        try? FileManager.default.removeItem(at: c.folder.appendingPathComponent("logs/console.log"))
        try? FileManager.default.removeItem(at: c.touchIDPanelSocket)
        let p = Process()
        p.executableURL = Paths.qemu
        // The Mac's input methods switched in the app while the VM was stopped
        // (#316): the record follows that choice, the VM's part comes below.
        let imePending = MacIME.prepareStart(folder: c.folder)
        // WebGPU and GPU compute switched in the window while it was stopped: the same way.
        let gpuComputePending = GPUCompute.switchState.prepareStart(folder: c.folder)
        // Drag and drop switched in the window while it was stopped: the same way.
        let dropPending = DragDrop.switchState.prepareStart(folder: c.folder)
        // The USB security key switched in the window while it was stopped: the same way.
        let securityKeyPending = SecurityKey.switchState.prepareStart(folder: c.folder)
        // Prefer VP9 on YouTube switched in the window while it was stopped: the same way.
        let vp9Pending = YouTubeVP9.switchState.prepareStart(folder: c.folder)
        // Mission Control switched in the window while it was stopped: the same way.
        let missionControlPending = MissionControl.switchState.prepareStart(folder: c.folder)
        // Fewer animations switched in the window while it was stopped: the same way.
        let animationsPending = FewerAnimations.switchState.prepareStart(folder: c.folder)
        // The Apple logo's light switched in the window while it was stopped: the same way.
        let logoPending = LogoLight.switchState.prepareStart(folder: c.folder)
        // What of the Mac this start may use (its features), read once.
        links = MacLinks.load(folder: c.folder)
        // The strip beside the notch (NotchArea, #339): FullPanel only with the
        // VM's setting, a full-screen start and a notch: now, or with the
        // built-in display off (the lid closed) as last measured on this Mac
        // (#716; QEMU then takes the strip once its full screen is on the
        // MacBook's display). Then QEMU covers the strip and the guest's bar
        // sits in it: no Omanotch link for this start (the VM's features keep
        // it; the next native start has it again).
        // A test build on a Mac without a notch may be given one (OMACVM_TEST_NOTCH_GEOMETRY).
        let macNotch = NotchArea.geometry(text: TestHooks.value("OMACVM_TEST_NOTCH_GEOMETRY",
                                                                bundleID: Bundle.main.bundleIdentifier)).map { MacNotch.now($0) } ?? Mac.notch
        notchStart = NotchArea.start(mode: NotchArea.read(folder: c.folder),
                                     fullScreen: Settings.startFullScreen, notch: macNotch,
                                     guestReady: NotchArea.guestReady(folder: c.folder, features: try? String(
                                        contentsOf: c.folder.appendingPathComponent("features"), encoding: .utf8)))
        if notchStart.fullPanel { links.omanotch = false }
        notchSkip = NotchSkip.read(folder: c.folder)
        notchApps = NotchApps.read(folder: c.folder)
        // HDR and 10-bit colour: one answer for the guest, QEMU and qemu.log.
        hdr = Settings.hdrStart()
        // Extra brightness: QEMU follows the switch itself; this is the start's answer.
        extraBright = Settings.extraBrightnessStart()
        // Draw only what changed: one answer for the guest, QEMU and qemu.log.
        tiles = Settings.presentTilesStart()
        // Show frames directly: one answer for QEMU and qemu.log.
        direct = Settings.presentDirectStart()
        // Partial present: one answer for QEMU and qemu.log (not for HDR starts yet).
        partial = Settings.partialPresentStart(hdr: hdr.on)
        // Drag and drop: this app's side listens before QEMU starts (QEMU
        // connects at its start). Cannot listen: off for this start, said why.
        dropRecord = DropPlan.record(on: false)
        if links.dragDrop {
            let peer = DropPeer()
            let server = DropServer(listenPath: c.dropSocket.path, portPath: c.dropPortSocket.path,
                                    stage: DropStage(root: c.dropFolder.path), qemuPID: { peer.value }) { [weak self] line in
                Task { @MainActor in self?.appendLog(line) }
            }
            do {
                try server.start()
                drop = server
                dropPeer = peer
                dropRecord = DropPlan.record(on: true)
            } catch {
                links.dragDrop = false
                dropRecord = "off this start: its socket could not be made (\(error.localizedDescription))"
            }
        }
        // Whatever fails from here before QEMU runs (qemu.log cannot be
        // opened, QEMU cannot start) stops the drop server again: its threads,
        // its listening socket and its staging folder.
        var qemuRuns = false
        defer { if !qemuRuns { drop?.stop(); drop = nil; dropPeer = nil } }
        p.arguments = arguments()
        var env = ProcessInfo.processInfo.environment
        env["OMACVM_PRODUCT_NAME"] = Product.name
        // QEMU's FullPanel (omacvm-cocoa-fullpanel.patch): only for this start.
        if notchStart.fullPanel { env["OMACVM_FULLPANEL"] = "1" } else { env.removeValue(forKey: "OMACVM_FULLPANEL") }
        // The panel its notch was measured on: a full screen entered on another
        // display takes the strip later only on one of this size (#716).
        if notchStart.fullPanel, let g = notchStart.geometry { env["OMACVM_FULLPANEL_PANEL"] = g.panel } else {
            env.removeValue(forKey: "OMACVM_FULLPANEL_PANEL")
        }
        // The scale the guest asked for, kept for FullPanel's next start (#355, omacvm-cocoa-fullpanel-scale.patch).
        env["OMACVM_FULLPANEL_SCALE_FILE"] = c.folder.appendingPathComponent("fullpanel-scale").path
        // Named under the boot logo when the VM is slow to show anything.
        env["OMACVM_LOGS"] = c.folder.appendingPathComponent("logs").path
        // The icon in the look chosen in the window (AppIcon), else the bundle's.
        if let icon = AppIcon.fileForQEMU() ?? Paths.icon { env["OMACVM_ICON"] = icon.path }
        // The VM reaches the Mac's 127.0.0.1 (as 10.0.2.2) only on OmacVM's
        // ports (patched libslirp), and only for its features that are on:
        // Omanotch, Gestures, Bridge.
        env["OMACVM_SLIRP_HOST_PORTS"] = links.hostPorts
        // And the port of the Mac's proxy on its 127.0.0.1, if it has one
        // (MacProxy, #122): a VM built behind it reaches it as 10.0.2.2.
        let proxy = MacProxy.current()
        env["OMACVM_SLIRP_HOST_PORTS"] = proxy.addingPorts(to: links.hostPorts)
        if Settings.macShortcuts { env["OMACVM_MAC_SHORTCUTS"] = "1" }
        if !Settings.pointerStart { env["OMACVM_POINTER_START"] = "0" }
        if Settings.macPointer { env["OMACVM_HW_CURSOR"] = "1" }
        env["OMACVM_TOUCH"] = TouchDisplay.environment(on: touchScreen)   // after arguments(), which decides it
        if !Settings.globeKeyToVM { env["OMACVM_GLOBE_KEY"] = "mac" }
        // Keyboard sharing apps see the keys before QEMU's tap (#350, omacvm-cocoa-keys-last.patch).
        ShareKeyboard.apply(Settings.shareKeyboard, to: &env)
        // Apple ISO keyboards: the keys left of 1 and left of Z where Linux has them (#784).
        ISOKeyboard.apply(ISOKeyboard.isISO, to: &env)
        // Closing the window (#358, org.omacvm.app closeAction; omacvm-cocoa-close.patch).
        env["OMACVM_CLOSE_ACTION"] = UserDefaults.standard.string(forKey: "closeAction") ?? "shutdown"
        // Video decoding on the Mac's media engine (H.264, VP9, HEVC). AV1 only for
        // VMs whose VA-API shim keeps it to Chromium (omacvm apply writes
        // video-decode): FFmpeg's AV1 cannot go to VideoToolbox.
        if let v = try? String(contentsOf: c.folder.appendingPathComponent("video-decode"), encoding: .utf8),
           v.contains("av1") {
            env["OMACVM_VIDEO_AV1"] = "1"
        }
        // QEMU's window code talks to the VM's display agent over this port.
        env["OMACVM_DISPLAY_SOCKET"] = c.displaySocket.path
        // Drag and drop: QEMU's windows take drops only with this (drag-drop on only).
        if links.dragDrop { env[DropPlan.socketVariable] = c.dropSocket.path }
        // And to the VM's Fcitx5 module over this one (mac-ime on only).
        if links.macIME {
            try? FileManager.default.removeItem(at: c.imeSocket)
            env[MacIME.socketVariable] = c.imeSocket.path
        }
        // "Features…" in QEMU's app menu asks this app to open the control
        // centre in the VM (ControlCentreRoute).
        let route = ControlCentreRoute(agentPath: c.agentSocket.path, vmName: c.name, takeKeys: { [weak self] window in
            AskKeys.take(window, overVM: self?.process?.processIdentifier)
        }) { [weak self] line in
            self?.appendLog(line)
        }
        env["OMACVM_FEATURES_REQUEST"] = route.requestName
        // "Restart the Desktop…" in QEMU's app menu after Later on the
        // desktop-lost window (GPUMemoryWatch, DesktopRestart).
        let desktop = DesktopRestart(for: c)
        env["OMACVM_DESKTOP_LOST"] = desktop.lost.path
        env["OMACVM_DESKTOP_RESTART_REQUEST"] = desktop.requestName
        // Touch ID's panel in QEMU's own window process (omacvm-cocoa-touchid-panel.patch):
        // macOS reads the finger only for the app in front. Loaded for every
        // VM, as the port: it only listens on the app's private socket, and
        // shows only what the Bridge verified (Touch ID on, a finger asked).
        if let panel = Paths.touchIDPanel {
            try? FileManager.default.removeItem(at: c.touchIDPanelSocket)
            env["OMACVM_TOUCHID_PANEL"] = panel.path
            env["OMACVM_TOUCHID_PANEL_SOCKET"] = c.touchIDPanelSocket.path
        }
        // "USB Devices…" in QEMU's app menu (a runtime with that item) opens
        // the list while the VM runs (USBRun.requestName).
        if usbOn { env["OMACVM_USB_REQUEST"] = USBRun.requestName() }
        // The VM's graphics memory on the Mac, for this app and omacvm check (GPUMemory).
        env["OMACVM_GPU_MEMORY_STATUS"] = GPUMemory.file(for: c).path
        try? FileManager.default.removeItem(at: GPUMemory.file(for: c))
        // QEMU's reclaim fix says there when macOS keeps the pages the VM gives
        // back (GPUMemoryWatch turns its give-back while macOS compresses off).
        env["OMACVM_RECLAIM_STATUS"] = MemoryGiveBack.reclaimFile(for: c).path
        try? FileManager.default.removeItem(at: MemoryGiveBack.reclaimFile(for: c))
        // The window opens on the display the user is using (WindowPlacement).
        // QEMU's hook for that (omacvm-cocoa-displays.patch) still has the name
        // its first user, the display tests, gave it; it is no test mode.
        // A test build keeps a display it was given (a virtual one), so a test
        // never opens a window on the user's screens.
        if TestHooks.value("OMACVM_TEST_MAIN_DISPLAY", bundleID: Bundle.main.bundleIdentifier) == nil,
           let d = Runner.placement() {
            env["OMACVM_TEST_MAIN_DISPLAY"] = String(d)
        }
        // HDR (Settings.hdrStart): QEMU shows the window's 10-bit frames with
        // the Mac's EDR (qemu-cocoa-gl-present-color.patch). Not OMACVM_GL_HDR:
        // a runtime that reads it tags every 10-bit frame PQ, while the guest
        // stays SDR until QEMU says it shows PQ.
        if hdr.on {
            env["OMACVM_GL_EDR"] = "1"
        }
        // Extra brightness (ADR 0050): QEMU started as the app reads the switch
        // live from the app's defaults; this covers a QEMU that is not.
        if extraBright.on { env["OMACVM_EXTRA_BRIGHT"] = "1" } else { env.removeValue(forKey: "OMACVM_EXTRA_BRIGHT") }
        // A test build may stand in for the window's display (potential,headroom).
        if TestHooks.value("OMACVM_TEST_EDR", bundleID: Bundle.main.bundleIdentifier) == nil {
            env.removeValue(forKey: "OMACVM_TEST_EDR")
        }
        // A test build may make QEMU's own-view sweep go wrong on purpose (ADR 0066).
        if TestHooks.value("OMACVM_TEST_SWEEP_DIVERGE", bundleID: Bundle.main.bundleIdentifier) == nil {
            env.removeValue(forKey: "OMACVM_TEST_SWEEP_DIVERGE")
        }
        // QEMU puts its main loop (sound card timers, virgl) at user-interactive
        // QoS and logs which one it got; audioClassic keeps the default.
        if Settings.audioClassic {
            env["OMACVM_MAIN_LOOP_QOS"] = "default"
        }
        // The sound card's DMA and the mixer on a real-time thread of their
        // own (qemu-audio-own-thread.patch); audioMainLoop keeps them in the
        // main loop, as up to 3.1.14.
        if audioThread {
            env["OMACVM_AUDIO_THREAD"] = "1"
        }
        // Playback buffers the Mac's output takes (#548): AirPods refuse the own
        // thread's 256-frame queue. QEMU reads the size for the output now from
        // this file; AudioLatencyWatch keeps it current while the VM runs.
        audioFramesFile = Paths.runDir.appendingPathComponent("\(c.id).audio-out-frames").path
        if AudioLatencyWatch.writeFrames(audioFramesFile, audioFramesStart) {
            env["OMACVM_AUDIO_OUT_FRAMES_FILE"] = audioFramesFile
        }
        // virgl's GPU-only commands without the BQL (gpuOffMainLoop, ADR 0046;
        // qemu-virtio-gpu-virgl-unlocked.patch); safe mode keeps the BQL. The
        // VM's frames then come steadily, and the present skips a frame left
        // over for a quarter second (qemu-cocoa-gl-present-trim.patch), or
        // the queue would keep extra frames of latency.
        if Settings.gpuOffMainLoop {
            env["OMACVM_GPU_UNLOCKED"] = "1"
            env["OMACVM_GL_TRIM"] = "quarter"
        }
        // Vulkan windows without a copy (vkWindowsNoCopy, ADR 0047;
        // virgl-vulkan-windows-iosurface.patch): window buffers are IOSurfaces
        // when the Vulkan driver is KosmicKrisp; virglrenderer checks the driver
        // and says in qemu.log which way this start went.
        if Settings.vkWindowsNoCopy {
            env["OMACVM_VK_WINDOWS"] = "iosurface"
        }
        // Draw only what changed (Settings.presentTilesStart, experimental; ADR
        // 0055): QEMU's tiled present; it says once a minute how many frames
        // went in tiles. Not in GPU safe mode (its present is the plain layer).
        // An inherited =check (tests: every 30th tile frame is compared with
        // the same frame drawn whole) stays.
        if tiles.on {
            env["OMACVM_GL_PRESENT_TILES"] = env["OMACVM_GL_PRESENT_TILES"] == "check" ? "check" : "1"
        }
        // Show frames directly (Settings.presentDirectStart, experimental; #864):
        // virglrenderer makes the VM's screen buffers IOSurfaces and QEMU shows
        // them as they are. Off (an inherited value too): every frame drawn as before.
        env["OMACVM_GL_PRESENT_DIRECT"] = direct.on ? "1" : nil
        // Partial present (Settings.partialPresentStart, on by default for SDR
        // starts; ADR 0051): QEMU draws only what the VM changed into the
        // window's picture and says once a minute how the frames went. An
        // inherited =check (tests: partial frames compared with full draws)
        // stays; off, QEMU draws every frame in full as before.
        if partial.on {
            env["OMACVM_GL_PRESENT_DAMAGE"] = env["OMACVM_GL_PRESENT_DAMAGE"] == "check" ? "check" : "1"
        }
        // VM CPU clock saver (ADR 0073): QEMU, which runs as the app, reads and
        // watches vcpuClockSaver itself; an inherited OMACVM_VCPU_CLOCK_SAVER
        // decides instead (as OMACVM_GUEST_PAUSE does). GPU safe mode keeps it off.
        if Settings.gpuSafeMode {
            env["OMACVM_VCPU_CLOCK_SAVER"] = "0"
            env["OMACVM_VIRGL_POLL_FENCES"] = "1"
            env["OMACVM_GL_PRESENT"] = "layer"
            env["OMACVM_GL_PRESENT_ON_TICK"] = "1"
        }
        p.environment = env
        // One OmacVM in the Dock: QEMU counts as this app (DockIdentity).
        let launch = DockIdentity.launchPath(qemu: Paths.qemu.path, bundle: Bundle.main.bundlePath, env: env)
        p.executableURL = URL(fileURLWithPath: launch)
        let logURL = c.folder.appendingPathComponent("logs/qemu.log")
        // Append mode: this app adds "OmacVM: ..." lines while QEMU writes
        // (appendLog); without O_APPEND QEMU's next write lands at its own
        // offset and overwrites them.
        let fd = open(logURL.path, O_WRONLY | O_CREAT | O_TRUNC | O_APPEND | O_CLOEXEC, 0o644)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: logURL.path]) }
        let log = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        // Which network this start took, for omacvm check and the omacvm command
        // (SSH: the VM's vmnet address, else 127.0.0.1:SSH_PORT).
        log.write(Data("OmacVM: network: \(network.record)\n".utf8))
        log.write(Data("OmacVM: Mac links: \(links.record)\n".utf8))
        if let h = helpersNote { log.write(Data("OmacVM: Mac helpers: \(h)\n".utf8)) }
        log.write(Data("\(NotchArea.logPrefix)\(notchStart.record)\n".utf8))
        if notchSkip { log.write(Data("OmacVM: skip the notch: on\n".utf8)) }
        if notchApps { log.write(Data("OmacVM: full-screen apps use the notch strip: on\n".utf8)) }
        log.write(Data("OmacVM: Mac proxy: \(proxy.record(fastNetwork: network.vmnet))\n".utf8))
        log.write(Data("OmacVM: Mac folder: \(macFolder)\n".utf8))
        log.write(Data("OmacVM: drag and drop: \(dropRecord)\n".utf8))
        if let n = sizeNote { log.write(Data("OmacVM: resources: \(c.cpus) CPUs, \(c.memoryMB) MB for this start: \(n)\n".utf8)) }
        if let g = graphics { log.write(Data("OmacVM: graphics: \(g.record)\n".utf8)) }
        log.write(Data("OmacVM: USB devices: \(usbRecord)\n".utf8))
        log.write(Data("OmacVM: touch screen: \(TouchDisplay.record(on: touchScreen, setting: touchSetting))\n".utf8))
        log.write(Data("OmacVM: media controls: \(Settings.mediaControls ? "on" : "off") (the app's switch AirPods and media controls)\n".utf8))
        if Settings.firmwareWait > 0 {
            log.write(Data("OmacVM: the firmware waits \(Settings.firmwareWait) s for a key (firmwareWait)\n".utf8))
        }
        try? Data("\(network.record)\n".utf8).write(to: c.folder.appendingPathComponent("logs/network"))
        if !Runner.micAllowed {
            log.write(Data("OmacVM: no microphone permission yet: the VM records nothing until its next start\n".utf8))
        }
        log.write(Data("OmacVM: \(KeyAccess.record)\n".utf8))
        log.write(Data("OmacVM: \(DockIdentity.record(launch: launch, qemu: Paths.qemu.path))\n".utf8))
        // HDR for omacvm check: on, or why not while the switch is on.
        if hdr.on || Settings.hdr {
            log.write(Data("OmacVM: HDR: \(hdr.on ? "on" : "off") (\(hdr.why))\n".utf8))
        }
        // The pointer on its own layer for omacvm check, while the switch is on.
        // "asked": the guest's driver loader decides (an old guest or a driver
        // not built yet keeps the stock one); omacvm check says what runs.
        if Settings.pointerPlane {
            log.write(Data("OmacVM: pointer layer: \(Settings.macPointer ? "off (macPointer is on)" : "asked (omacvm check says if it runs)")\n".utf8))
        }
        // Ghostty on the Mac's GPU for omacvm check and the window's row, while the switch is on.
        if Settings.ghosttyGPU {
            log.write(Data("\(GhosttyGPU.record(ghosttyGPU))\n".utf8))
        }
        // Draw only what changed, while the switch is on (QEMU's minute lines say how often).
        log.write(Data("OmacVM: partial present: \(partial.on ? "on" : "off") (\(partial.why))\n".utf8))
        if Settings.presentTiles {
            log.write(Data("OmacVM: tiled present: \(tiles.on ? "on" : "off") (\(tiles.why))\n".utf8))
        }
        // Show frames directly, while the switch is on (virglrenderer and QEMU's minute lines follow).
        if Settings.presentDirect {
            log.write(Data("OmacVM: direct present: \(direct.on ? "on" : "off") (\(direct.why))\n".utf8))
        }
        // A wireless output at the start (#548): QEMU opens it with larger buffers.
        if audioFramesStart > 0 {
            log.write(Data("OmacVM: sound: the Mac's output is wireless: \(audioThread ? "the main loop path's queue on the own thread (44.1 kHz, 512 frames)" : "512-frame buffers")\n".utf8))
        }
        // Extra brightness for omacvm check, while the switch is on (QEMU's own lines follow it).
        if Settings.extraBrightness {
            log.write(Data("OmacVM: extra brightness: \(extraBright.on ? "on" : "off") (\(extraBright.why))\n".utf8))
        }
        p.standardOutput = log
        p.standardError = log
        let agentPath = c.agentSocket.path
        let framesFile = audioFramesFile
        p.terminationHandler = { [weak self] proc in
            let status = proc.terminationStatus
            // QEMU's playback size file (#548) is of this run only.
            if !framesFile.isEmpty { try? FileManager.default.removeItem(atPath: framesFile) }
            // A QEMU killed while the VM had the keyboard leaves macOS's globe
            // shortcut off: give it back (GlobeKey).
            let globe = GlobeKey.giveBack(after: proc.processIdentifier)
            GuestAgent.release(socketPath: agentPath)
            let reason = proc.terminationReason
            Task { @MainActor in
                // First: the launcher stays alive after a crash, a Vulkan
                // fallback or a lost drive, and must not stay Now Playing.
                self?.media?.stop("the VM stopped")
                self?.media = nil
                self?.noteEarlyExit(status: status, reason: reason)
                self?.unmark(status: status)
                if globe { self?.appendLog("OmacVM: macOS's globe shortcut given back (QEMU ended without)") }
                self?.stopObserving()
                self?.driveWatch?.stop()
                self?.gpuMemory?.stop()
                self?.clipboard?.stop()
                self?.battery?.stop()
                self?.securityKey?.stop()
                self?.control?.stop()
                self?.featuresRoute?.stop()
                self?.audioLatency?.stop()
                self?.audioLatency = nil
                self?.auth?.stop()
                self?.usb?.stop()
                self?.usb = nil
                self?.drop?.stop()
                self?.drop = nil
                self?.onExit?(status)
            }
        }
        // QEMU records through SDL in its own process, which cannot ask macOS
        // for the microphone (its AudioQueueStart just fails): the app asks,
        // once, and QEMU records under its grant from then on.
        // Not in a hidden test run (OMACVM_COCOA_HIDDEN) and not for the test
        // identity (its grants are given once, by hand; tests run unattended):
        // no prompt there.
        if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined,
           ProcessInfo.processInfo.environment["OMACVM_COCOA_HIDDEN"] == nil, !TestIdentity.isOn {
            AVCaptureDevice.requestAccess(for: .audio) { _ in }
        }
        try p.run()
        qemuRuns = true
        process = p
        dropPeer?.set(p.processIdentifier)
        mark(pid: p.processIdentifier)
        if usbOn {
            usb = USBRun(config: c, qemuPID: p.processIdentifier) { [weak self] line in self?.appendLog(line) }
        }
        driveWatch = DriveWatch(folder: c.folder) { [weak self] name in
            MainActor.assumeIsolated { self?.driveLost(name) }
        }
        route.start()
        featuresRoute = route
        startedAt = Date()
        if network.vmnet { watchFastNetwork() }
        if graphics?.venus == true { watchVenusStart() }
        observeSleep()
        let watch = GPUMemoryWatch(config: c, qemuPID: p.processIdentifier) { [weak self] line in self?.appendLog(line) }
        watch.start()
        gpuMemory = watch
        observeActivation()
        startClipboard()
        // A feature that is off: nothing of the Mac on its port.
        if links.battery { startBattery() }
        if links.camera { startCamera() }
        if links.securityKey { startSecurityKey() }
        startControl()
        startMedia()
        // The sound's delay on the Mac, so the VM's videos keep the picture in step.
        let audioDelay = AudioLatencyWatch(agentSocket: agentPath, thread: audioThread, wireless: audioWireless,
                                           framesFile: audioFramesFile, initialFrames: audioFramesStart,
                                           initialDevice: audioDeviceStart) { [weak self] line in
            Task { @MainActor in self?.appendLog(line) }
        }
        audioDelay.start()
        audioLatency = audioDelay
        // Touch ID's port, relayed for every VM (the Bridge decides on or off per request).
        startAuth()
        // USB devices (switch on): asked about as they are plugged in, once QMP answers.
        if let u = usb {
            u.listen()
            u.start()
        }
        // Held while QEMU runs, so qemu-ga in the VM sleeps (GuestAgent).
        // Then the folder's SSH key into the VM, when it lacks it (VMKey: a VM
        // from another Mac, or from before 3.0.12), and only after that the
        // feature switches made while the VM was stopped: their apply goes
        // over SSH. Nothing on screen; qemu.log says it when the key was added.
        // One wait for the guest agent for all of them: ten minutes from now.
        let pid = p.processIdentifier
        let folder = c.folder
        let agentDeadline = Date().addingTimeInterval(600)
        Thread.detachNewThread { [weak self] in
            GuestAgent.hold(socketPath: agentPath)
            let r = VMKey.ensure(folder: folder, agentPath: agentPath, pingWait: agentDeadline.timeIntervalSinceNow,
                                 running: { kill(pid, 0) == 0 })
            if let line = SSHRepair.logLine(r, stillRunning: kill(pid, 0) == 0) {
                Task { @MainActor in self?.appendLog(line) }
            }
            if let on = imePending {
                FeatureStart.run(config: c, switch: MacIME.switchState, what: "Mac input methods", on: on, agentPath: agentPath,
                                 until: agentDeadline, running: { kill(pid, 0) == 0 }) { [weak self] line in
                    Task { @MainActor in self?.appendLog(line) }
                }
            }
            if let on = dropPending {
                FeatureStart.run(config: c, switch: DragDrop.switchState, what: "Drag and drop", on: on, agentPath: agentPath,
                                 until: agentDeadline, running: { kill(pid, 0) == 0 }) { [weak self] line in
                    Task { @MainActor in self?.appendLog(line) }
                }
            }
            if let on = securityKeyPending {
                FeatureStart.run(config: c, switch: SecurityKey.switchState, what: "USB security key", on: on, agentPath: agentPath,
                                 until: agentDeadline, running: { kill(pid, 0) == 0 }) { [weak self] line in
                    Task { @MainActor in self?.appendLog(line) }
                }
            }
            if let on = vp9Pending {
                FeatureStart.run(config: c, switch: YouTubeVP9.switchState, what: "Prefer VP9 on YouTube", on: on, agentPath: agentPath,
                                 until: agentDeadline, running: { kill(pid, 0) == 0 }) { [weak self] line in
                    Task { @MainActor in self?.appendLog(line) }
                }
            }
            if let on = missionControlPending {
                FeatureStart.run(config: c, switch: MissionControl.switchState, what: "Mission Control", on: on, agentPath: agentPath,
                                 until: agentDeadline, running: { kill(pid, 0) == 0 }) { [weak self] line in
                    Task { @MainActor in self?.appendLog(line) }
                }
            }
            if let on = animationsPending {
                FeatureStart.run(config: c, switch: FewerAnimations.switchState, what: "Fewer animations", on: on, agentPath: agentPath,
                                 until: agentDeadline, running: { kill(pid, 0) == 0 }) { [weak self] line in
                    Task { @MainActor in self?.appendLog(line) }
                }
            }
            if let on = logoPending {
                FeatureStart.run(config: c, switch: LogoLight.switchState, what: "The Apple logo's light", on: on, agentPath: agentPath,
                                 until: agentDeadline, running: { kill(pid, 0) == 0 }) { [weak self] line in
                    Task { @MainActor in self?.appendLog(line) }
                }
            }
            if let on = gpuComputePending {
                FeatureStart.run(config: c, switch: GPUCompute.switchState, what: "WebGPU and GPU compute", on: on, agentPath: agentPath,
                                 until: agentDeadline, running: { kill(pid, 0) == 0 }) { [weak self] line in
                    Task { @MainActor in self?.appendLog(line) }
                }
            }
        }
        // Grow or Compact asked for in the window (VMDisk), once the guest answers.
        VMDisk.runJobs(config: c, agentPath: agentPath, running: { kill(pid, 0) == 0 })
        Runner.watchNotchSwitch(NotchSkip.self, name: "skip the notch", folder: c.folder, atStart: notchSkip, agentPath: agentPath,
                                running: { kill(pid, 0) == 0 }) { [weak self] line in
            Task { @MainActor in self?.appendLog(line) }
        }
        Runner.watchNotchSwitch(NotchApps.self, name: "full-screen apps use the notch strip", folder: c.folder, atStart: notchApps,
                                agentPath: agentPath, running: { kill(pid, 0) == 0 }) { [weak self] line in
            Task { @MainActor in self?.appendLog(line) }
        }
    }

    /// A switch of the VM's bar (NotchBarSwitch: Skip the notch, Full-screen
    /// apps use the notch strip) switched while the VM runs (the window,
    /// `omacvm notch`, the control centre: all write the folder's file): the
    /// VM's bar gets it at once (NotchSkipLive). The file is read when the
    /// folder's entries change (a kqueue watch: the file comes, goes or is
    /// replaced), and every 10 s in case a change slipped by.
    nonisolated static func watchNotchSwitch<S: NotchBarSwitch>(_: S.Type, name: String, folder: URL, atStart: Bool, agentPath: String,
                                                               running: @escaping @Sendable () -> Bool,
                                                               log: @escaping @Sendable (String) -> Void) {
        Thread.detachNewThread {
            var live = NotchSkipLive(atStart: atStart)
            let changed = DispatchSemaphore(value: 0)
            let fd = open(folder.path, O_EVTONLY)
            let watch = fd >= 0 ? DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: fd, eventMask: [.write, .rename, .delete], queue: .global(qos: .utility)) : nil
            watch?.setEventHandler { changed.signal() }
            watch?.setCancelHandler { close(fd) }
            watch?.resume()
            defer { watch?.cancel() }
            while running() {
                _ = changed.wait(timeout: .now() + 10)
                let on = S.read(folder: folder)
                guard live.due(on, at: Date()), running() else { continue }
                let cmd = S.guestCommand(on)
                if GuestAgent.start(socketPath: agentPath, cmd.path, cmd.args) == .started {
                    if on != live.told ?? atStart { log("OmacVM: \(name): \(on ? "on" : "off") (switched while the VM runs)") }
                    live.sent(on, at: Date())
                }
            }
        }
    }

    /// What of the Mac this start of the VM may use (its features).
    private(set) var links = MacLinks()
    /// This start and the strip beside the notch (NotchArea), set in start().
    private(set) var notchStart = NotchStart(fullPanel: false, record: "native")
    /// Skip the notch at this start (NotchSkip), set in start().
    private(set) var notchSkip = false
    /// Full-screen apps use the notch strip at this start (NotchApps), set in start().
    private(set) var notchApps = false
    /// HDR and 10-bit colour at this start (Settings.hdrStart), set in start().
    private(set) var hdr: (on: Bool, why: String) = (false, "switch off")
    /// Draw only what changed at this start (Settings.presentTilesStart), set in start().
    private(set) var tiles: (on: Bool, why: String) = (false, "switch off")
    /// Show frames directly at this start (Settings.presentDirectStart), set in start().
    private(set) var direct: (on: Bool, why: String) = (false, "switch off")
    /// Partial present at this start (Settings.partialPresentStart), set in start().
    private(set) var partial: (on: Bool, why: String) = (false, "switch off")
    /// Ghostty on the Mac's GPU at this start (Settings.ghosttyGPUStart), set in arguments().
    private(set) var ghosttyGPU: (on: Bool, why: String) = (false, "switch off")
    /// Extra brightness at this start (Settings.extraBrightnessStart), set in start().
    private(set) var extraBright: (on: Bool, why: String) = (false, "switch off")

    /// omacvm-netd may still refuse QEMU (another build, the limit), vmnet
    /// may not start, or the daemon may go away later: then QEMU only tries
    /// to connect again and again, and the VM has no network. Watched for the
    /// whole run: when vmnet stays down, QEMU's user network takes over
    /// (switchNetwork); when it is back for a whole window, vmnet takes over
    /// again, make before break: the user network stays up until the guest
    /// has had time for its vmnet address (FastNetworkWatch, tested by
    /// `swift run net-tests`). A switch that fails or is only half done (QMP
    /// busy or timed out) is tried again at the next poll: switching is safe
    /// to repeat.
    /// logs/network and qemu.log say what the VM has now (omacvm check,
    /// app_ip). launchd accepts every connect at first, so one "connected"
    /// poll proves nothing: most of the last polls must see it.
    private func watchFastNetwork() {
        let qmpPath = config.qmpSocket.path
        let sshPort = config.sshPort
        let pid = process?.processIdentifier
        // Polls and switches off the main thread (QMP blocks); the verdicts back here.
        Task { [weak self] in
            var watch = FastNetworkWatch()
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            while self?.isRun(pid) == true {
                let up = await Task.detached(operation: { Runner.fastLinkUp(qmpPath: qmpPath) }).value
                let step = watch.poll(up)
                if step != .none {
                    let links = await Task.detached(operation: {
                        Runner.switchNetwork(qmpPath: qmpPath, sshPort: sshPort, step: step)
                    }).value
                    guard let self, self.isRun(pid) else { return }
                    watch.finished(step, ok: links.error == nil)
                    if step != .userDown, let line = Runner.networkRecord(links, toUser: step == .toUser) {
                        self.recordNetwork(line, note: line == "vmnet" ? "the fast network is back" : nil)
                    }
                }
                try? await Task.sleep(nanoseconds: 3_000_000_000)
            }
        }
    }

    /// What logs/network says after a switch: what the VM has now (nil:
    /// nothing changed for it).
    nonisolated static func networkRecord(_ l: NetLinks, toUser: Bool) -> String? {
        let why = "the fast network stopped working (QEMU could not stay connected to omacvm-netd; its log: /var/log/org.omacvm.netd.log)"
        if toUser {
            if l.user == true {
                return "slirp fallback: \(why): QEMU's user network took over until it is back"
                    + (l.fast == false ? "" : " (the fast network's NIC is still up: trying again)")
            }
            return "vmnet-down \(why), and the user network could not take over yet (\(l.error ?? "unknown")): trying again every 3 s (omacvm check; omacvm disable fast-network)"
        }
        // Back to vmnet once its NIC is up again; until then the user network stays.
        return l.fast == true ? "vmnet" : nil
    }

    /// One "OmacVM: ..." line at the end of qemu.log.
    private func appendLog(_ line: String) {
        guard let h = FileHandle(forWritingAtPath: config.folder.appendingPathComponent("logs/qemu.log").path) else { return }
        h.seekToEndOfFile()
        h.write(Data("\(line)\n".utf8))
        try? h.close()
    }

    /// logs/network (first line: vmnet, slirp or vmnet-down, then why) and a
    /// line in qemu.log; a retry that changes nothing writes nothing.
    private func recordNetwork(_ line: String, note: String? = nil) {
        if line == network.record { return }
        try? Data("\(line)\n".utf8).write(to: config.folder.appendingPathComponent("logs/network"))
        if let h = FileHandle(forWritingAtPath: config.folder.appendingPathComponent("logs/qemu.log").path) {
            h.seekToEndOfFile()
            h.write(Data("OmacVM: network: \(line)\(note.map { " (\($0))" } ?? "")\n".utf8))
            try? h.close()
        }
        network = FastNetwork.Choice(vmnet: line == "vmnet", mac: network.mac, record: line)
    }

    /// QEMU of the run with this pid still runs.
    private func isRun(_ pid: Int32?) -> Bool { isRunning && process?.processIdentifier == pid }

    /// Is QEMU connected to omacvm-netd? nil when QMP did not answer (busy).
    /// "info network" shows "fast: index=0,type=stream,unix:<path>" while
    /// connected, "connecting" or an error while not.
    nonisolated static func fastLinkUp(qmpPath: String) -> Bool? {
        guard let qmp = try? QMPConnection(socketPath: qmpPath, identifierPrefix: "omacvm-net") else { return nil }
        defer { qmp.close() }
        guard let r = try? qmp.execute("human-monitor-command", arguments: ["command-line": "info network"]),
              let text = r["text"] as? String else { return nil }
        let line = text.split(whereSeparator: \.isNewline).first { $0.contains("fast: index=") } ?? ""
        return line.contains("type=stream,unix:") && !line.contains("link=down")
    }

    /// The two NICs after a switch: true/false once set, nil when the switch
    /// stopped before (error says why).
    struct NetLinks { var fast: Bool?; var user: Bool?; var error: String? }

    /// To QEMU's user network (toUser) or back to vmnet; safe to repeat after
    /// a half-done switch. The user network is as at a start without the fast
    /// network (SSH on 127.0.0.1:sshPort): its netdev ("slow") and its NIC
    /// ("nic1", in the empty slot; the guest's NetworkManager takes it up with
    /// DHCP: 10.0.2.15) are added the first time, only what is not there yet;
    /// later its link goes up again. The vmnet NIC's link goes down, so its
    /// address and route go. Its netdev stays: QEMU keeps a NIC's netdev until
    /// the NIC goes (and cannot unplug this one), and its reconnects are what
    /// tells that vmnet is back. Back (toVmnet): the vmnet NIC's link up (the
    /// guest asks DHCP); the user network's NIC stays up until userDown, a few
    /// polls later, so the guest is never without a network meanwhile (at
    /// once, its DHCP on vmnet left it without one for about 8 s).
    nonisolated static func switchNetwork(qmpPath: String, sshPort: Int, step: FastNetworkWatch.Step) -> NetLinks {
        var l = NetLinks()
        guard let qmp = try? QMPConnection(socketPath: qmpPath, identifierPrefix: "omacvm-net") else {
            l.error = "QEMU's monitor did not answer"
            return l
        }
        defer { qmp.close() }
        do {
            let have = networkNames(try qmp.execute("human-monitor-command", arguments: ["command-line": "info network"])["text"] as? String ?? "")
            switch step {
            case .toUser:
                if !have.contains("slow") {
                    _ = try qmp.execute("netdev_add", arguments: [
                        "type": "user", "id": "slow", "hostfwd": [["str": "tcp:127.0.0.1:\(sshPort)-:22"]]])
                }
                if !have.contains("nic1") {
                    _ = try qmp.execute("device_add", arguments: [
                        "driver": "virtio-net-pci", "id": "nic1", "netdev": "slow", "bus": "netfb",
                        "mac": FastNetwork.defaultMAC, "romfile": ""])
                } else {
                    _ = try qmp.execute("set_link", arguments: ["name": "nic1", "up": true])
                }
                l.user = true
                _ = try qmp.execute("set_link", arguments: ["name": "nic0", "up": false])
                l.fast = false
            case .toVmnet:
                _ = try qmp.execute("set_link", arguments: ["name": "nic0", "up": true])
                l.fast = true
            case .userDown:
                if have.contains("nic1") { _ = try qmp.execute("set_link", arguments: ["name": "nic1", "up": false]) }
                l.user = false
            case .none:
                break
            }
        } catch {
            l.error = error.localizedDescription
        }
        return l
    }

    /// The NICs and netdevs "info network" lists: "nic0: index=0,...", its
    /// netdev indented after a backslash, a netdev without a NIC on its own line.
    nonisolated static func networkNames(_ text: String) -> Set<String> {
        var names = Set<String>()
        for line in text.split(whereSeparator: \.isNewline) {
            var l = line.drop { $0 == " " }
            if l.hasPrefix("\\ ") { l = l.dropFirst(2) }
            if let colon = l.firstIndex(of: ":"), l[colon...].hasPrefix(": index=") { names.insert(String(l[..<colon])) }
        }
        return names
    }

    /// The sound backend's options (AudioPath). No recording without the
    /// microphone permission (in.voices=0).
    static func audiodev(thread: Bool, wireless: Bool = false, mic: Bool) -> String {
        let ring = AudioPath.options(thread: thread, wireless: wireless)
        return "sdl,id=snd0,timer-period=1000,\(ring)\(mic ? "" : ",in.voices=0")"
    }

    static var micAllowed: Bool { AVCaptureDevice.authorizationStatus(for: .audio) == .authorized }

    /// Asks the guest to shut down: the power button, then the guest agent
    /// if Omarchy is still up after 20 seconds. byApp: the Vulkan start
    /// watch; else the user asked, and no OpenGL start follows.
    func powerDown(byApp: Bool = false) {
        stopAsked = true
        if !byApp { venusFallback = nil }
        let qmpPath = config.qmpSocket.path, agentPath = config.agentSocket.path
        Task.detached {
            if let qmp = try? QMPConnection(socketPath: qmpPath, identifierPrefix: "omacvm-power") {
                // A VM paused by the Mac's sleep cannot shut down: resume it first.
                if let status = try? qmp.execute("query-status"), status["status"] as? String == "paused" {
                    _ = try? qmp.execute("cont")
                }
                _ = try? qmp.execute("system_powerdown")
                qmp.close()
            }
            try? await Task.sleep(nanoseconds: 20_000_000_000)
            GuestAgent.shutdown(socketPath: agentPath)
        }
    }

    /// Stops QEMU at once (the guest gets no chance to save anything):
    /// SIGTERM, then SIGKILL after 5 s if QEMU is still there (its main loop
    /// may hang, and only that loop handles SIGTERM).
    func forceStop(byApp: Bool = false) {
        guard let p = process, p.isRunning else { return }
        stopAsked = true
        if !byApp { venusFallback = nil }
        let pid = p.processIdentifier
        p.terminate()
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard let self, self.isRun(pid) else { return }
            self.appendLog("OmacVM: QEMU did not stop in 5 s: killed")
            kill(pid, SIGKILL)
        }
    }

    // MARK: The drive with the VM's folder goes away (DriveWatch)

    private var driveWatch: DriveWatch?
    /// The drive's name when it went away while the VM ran: QEMU is being
    /// stopped for it, and main.swift then shows the VM as unavailable.
    private(set) var driveGone: String?

    /// The VM's disk went with the drive: the VM cannot go on, nor shut down
    /// in the guest. QEMU is asked to pause the VM and quit (it closes its
    /// window and hands macOS's shortcuts back itself); if it has not ended
    /// within 5 s, forceStop (SIGTERM, then SIGKILL). Nothing is written to
    /// the VM's folder: it is not there (appendLog finds no qemu.log).
    private func driveLost(_ name: String) {
        guard driveGone == nil, let pid = process?.processIdentifier, isRunning else { return }
        driveGone = name
        stopAsked = true
        venusFallback = nil
        FileHandle.standardError.write(Data("drive: \(name), the drive with \(config.name), is gone: stopping QEMU\n".utf8))
        let qmpPath = config.qmpSocket.path
        Task.detached {
            guard let qmp = try? QMPConnection(socketPath: qmpPath, identifierPrefix: "omacvm-drive") else { return }
            defer { qmp.close() }
            _ = try? qmp.execute("stop")
            _ = try? qmp.execute("quit")
        }
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard let self, self.isRun(pid) else { return }
            self.forceStop(byApp: true)
        }
    }

    // MARK: The VM's run marker (RunMarker): which Mac runs it.

    /// The marker found before this start (another Mac's, after "Start Anyway"):
    /// put back when QEMU could not take the disk.
    private var markBefore: Data?

    private func mark(pid: Int32) {
        let url = config.folder.appendingPathComponent(RunMarker.fileName)
        markBefore = try? Data(contentsOf: url)
        let m = RunMarker.Mark(mac: Mac.hardwareID, name: Mac.computerName, pid: pid)
        try? Data(RunMarker.text(m).utf8).write(to: url, options: .atomic)
    }

    /// A clean stop (the guest shut down; the app's own stop for an OpenGL
    /// start): the marker goes. Else it stays, and the next start warns.
    private func unmark(status: Int32) {
        let url = config.folder.appendingPathComponent(RunMarker.fileName)
        if diskLocked {
            if let b = markBefore { try? b.write(to: url, options: .atomic) } else { try? FileManager.default.removeItem(at: url) }
        } else if status == 0 || venusFallback != nil {
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// QEMU of a Vulkan start ended with an error within 15 s, unasked (an
    /// option this QEMU refuses, Venus failing to set up): start once more on
    /// OpenGL. If that fails too, the error is not Vulkan's and shows as usual.
    private func noteEarlyExit(status: Int32, reason: Process.TerminationReason) {
        if status != 0, Date().timeIntervalSince(startedAt) < 15,
           let log = try? String(contentsOf: config.folder.appendingPathComponent("logs/qemu.log"), encoding: .utf8),
           VMOpen.diskLocked(log: log) {
            diskLocked = true
            return
        }
        guard venusFallback == nil, graphics?.venus == true, !stopAsked,
              reason == .exit, status != 0, Date().timeIntervalSince(startedAt) < 15 else { return }
        venusFallback = ("QEMU stopped at once with Vulkan (exit \(status))", false)
    }

    // MARK: Mac sleep: pause the VM before, resume after (from try-omarchy).

    // MARK: Clipboard (try-omarchy's bridge), reconnected while QEMU runs.

    private var clipboard: NativeClipboardBridge?

    private func startClipboard() {
        let path = config.clipboardSocket.path
        Thread.detachNewThread { [weak self] in
            while true {
                let running = DispatchQueue.main.sync { self?.isRunning ?? false }
                guard running else { return }
                if FileManager.default.fileExists(atPath: path),
                   let bridge = try? NativeClipboardBridge(socketPath: path) {
                    DispatchQueue.main.sync {
                        self?.clipboard = bridge
                        bridge.setVMActive(self?.qemuIsActive ?? true)
                    }
                    try? bridge.run()
                    bridge.stop()
                }
                Thread.sleep(forTimeInterval: 1)
            }
        }
    }

    // MARK: The Mac's battery (try-omarchy's bridge), reconnected while QEMU runs.

    private var battery: NativeBatteryBridge?

    private func startBattery() {
        let path = config.batterySocket.path
        Thread.detachNewThread { [weak self] in
            while true {
                let running = DispatchQueue.main.sync { self?.isRunning ?? false }
                guard running else { return }
                if FileManager.default.fileExists(atPath: path),
                   let bridge = try? NativeBatteryBridge(socketPath: path) {
                    DispatchQueue.main.sync { self?.battery = bridge }
                    try? bridge.run()
                    bridge.stop()
                }
                Thread.sleep(forTimeInterval: 1)
            }
        }
    }

    // MARK: A USB security key on the Mac (security-key on only; OmacVMFIDO), reconnected while QEMU runs.

    private var securityKey: NativeFIDOBridge?

    /// The port's bridge on a thread of its own, whose run loop also gets the
    /// key's reports; QEMU's socket outlives the VM's relay, so one
    /// connection serves every session. A key the VM holds goes back to
    /// macOS when the bridge ends (QEMU gone, stop(), a broken frame).
    /// Each HELLO reads the VM's record again: switched off while the VM runs
    /// (or no record), the VM gets no key.
    private func startSecurityKey() {
        let path = config.fidoSocket.path
        let record = config.folder.appendingPathComponent("features")
        Thread.detachNewThread { [weak self] in
            let open: FIDOHostCore.Open = { received, removed in
                guard SecurityKey.isOn(features: try? String(contentsOf: record, encoding: .utf8)) else {
                    throw FIDOError("switched off for this VM")
                }
                return try HostFIDODevices.openFirst(received: received, removed: removed)
            }
            while true {
                let running = DispatchQueue.main.sync { self?.isRunning ?? false }
                guard running else { return }
                if let fd = try? NativeBridgeSocket.connectSecure(path: path, label: "security key port"),
                   let bridge = try? NativeFIDOBridge(descriptor: fd, open: open, log: { line in
                       Task { @MainActor in self?.appendLog("OmacVM: USB security key: \(line)") }
                   }) {
                    DispatchQueue.main.sync { self?.securityKey = bridge }
                    do {
                        try bridge.run()
                    } catch {
                        Task { @MainActor in self?.appendLog("OmacVM: USB security key: the port broke off: \(error)") }
                    }
                }
                Thread.sleep(forTimeInterval: 1)
            }
        }
    }

    // MARK: The control centre's port (NativeControlBridge.swift), reconnected while QEMU runs.

    private var control: NativeControlBridge?
    private var audioLatency: AudioLatencyWatch?
    /// QEMU's playback size file and what this start wrote into it (#548).
    private var audioFramesFile = ""
    private var audioFramesStart = 0
    private var audioDeviceStart = AudioLatencyWatch.unknown

    private func startControl() {
        let path = config.controlSocket.path, name = config.name, gpuMemory = GPUMemory.file(for: config)
        // The VM's Extra brightness switch (its Display panel): this run's
        // GPU safe mode, not today's setting (that counts from the next start).
        let safeMode = !ExtraBrightness.start(on: true, display: true, gpuSafeMode: Settings.gpuSafeMode,
                                              layerPresent: ProcessInfo.processInfo.environment["OMACVM_GL_PRESENT"] == "layer").on
        let front: @MainActor () -> Bool = { [weak self] in (self?.qemuIsActive ?? false) || Self.testAnyWindow }
        let folder = config.folder
        let app = NativeControlBridge.AppSide(
            front: front,
            bridgeOn: { MacLinks.load(folder: folder).bridge },
            extraBrightness: {
                ExtraBrightnessGuest.Context(display: Mac.hasExtraBrightnessDisplay, safeMode: safeMode,
                                             front: front(), on: Settings.extraBrightness)
            },
            setExtraBrightness: { [weak self] on in
                guard on != Settings.extraBrightness else { return }
                Settings.extraBrightness = on
                self?.appendLog("OmacVM: the VM switched extra brightness \(on ? "on" : "off") (its Display panel)")
            })
        Thread.detachNewThread { [weak self] in
            while true {
                let running = DispatchQueue.main.sync { self?.isRunning ?? false }
                guard running else { return }
                if FileManager.default.fileExists(atPath: path),
                   let bridge = try? NativeControlBridge(socketPath: path, vmName: name, gpuMemoryFile: gpuMemory, app: app) {
                    DispatchQueue.main.sync { self?.control = bridge }
                    try? bridge.run()
                    bridge.stop()
                }
                Thread.sleep(forTimeInterval: 1)
            }
        }
    }

    // MARK: AirPods and media controls (NowPlaying.swift), reconnected while QEMU runs.

    private var media: MediaSession?

    private func startMedia() {
        let path = config.mediaSocket.path
        let session = MediaSession { [weak self] line in self?.appendLog(line) }
        media = session
        Thread.detachNewThread { [weak self] in
            while true {
                let running = DispatchQueue.main.sync { self?.isRunning ?? false }
                guard running else { return }
                if FileManager.default.fileExists(atPath: path),
                   let fd = try? NativeBridgeSocket.connectSecure(path: path, label: "media port") {
                    let bridge = NativeMediaBridge(fd: fd)
                    // QEMU ended meanwhile: attach closed the descriptor, so nothing reads it.
                    guard DispatchQueue.main.sync(execute: { MainActor.assumeIsolated { session.attach(bridge) } }) else { return }
                    bridge.read(message: { session.received($0) }, dropped: { session.dropped($0) })
                    DispatchQueue.main.sync { MainActor.assumeIsolated { session.detach(bridge) } }
                }
                Thread.sleep(forTimeInterval: 1)
            }
        }
    }

    // MARK: Touch ID's port (OmacVMAuth), reconnected while QEMU runs.

    private var auth: AuthRelay?

    private func startAuth() {
        let path = config.authSocket.path, name = config.name, folder = config.folder
        let panelPath = config.touchIDPanelSocket.path
        let panel: AuthRelay.Panel? = Paths.touchIDPanel == nil ? nil : { prompt, gone in
            guard let fd = try? NativeBridgeSocket.connectSecure(path: panelPath, label: "Touch ID panel") else {
                FileHandle.standardError.write(Data("[auth] Touch ID panel: not there (the Mac's own dialog instead)\n".utf8))
                return .error
            }
            defer { Darwin.close(fd) }
            return TouchIDPanelClient.ask(fd: fd, prompt, gone: gone)
        }
        Thread.detachNewThread { [weak self] in
            while true {
                let running = DispatchQueue.main.sync { self?.isRunning ?? false }
                guard running else { return }
                if FileManager.default.fileExists(atPath: path),
                   let fd = try? NativeBridgeSocket.connectSecure(path: path, label: "auth port") {
                    let relay = AuthRelay(guest: fd, connectBridge: {
                        try? NativeBridgeSocket.connectSecure(path: NativeControlBridge.relaySocketPath, label: "Bridge relay")
                    },
                                          headers: { NativeControlBridge.relayHeaders(vmName: name) },
                                          panel: panel,
                                          // The features as they are now: on works at once, off is refused here.
                                          enabled: { MacLinks.load(folder: folder).touchID },
                       log: { FileHandle.standardError.write(Data("[auth] \($0)\n".utf8)) })
                    DispatchQueue.main.sync { self?.auth = relay }
                    try? relay.run()
                    relay.stop()
                }
                Thread.sleep(forTimeInterval: 1)
            }
        }
    }

    // MARK: The Mac's camera (camera.swift, shared with OmacVM Bridge), reconnected while QEMU runs.

    private let camera = CameraHub { FileHandle.standardError.write(Data("camera: \($0)\n".utf8)) }

    private func startCamera() {
        let path = config.cameraSocket.path, hub = camera
        Thread.detachNewThread { [weak self] in
            while true {
                let running = DispatchQueue.main.sync { self?.isRunning ?? false }
                guard running else { return }
                if FileManager.default.fileExists(atPath: path),
                   let fd = try? NativeBridgeSocket.connectSecure(path: path, label: "camera") {
                    hub.run(fd: fd, label: "VM")   // until QEMU closes it
                }
                Thread.sleep(forTimeInterval: 1)
            }
        }
    }

    /// Test identity only (headless kit rows, no window in front): the VM's
    /// Extra brightness switch is taken from any of its VMs.
    /// defaults write org.omacvm.app.test testExtraBrightnessAnyWindow -bool true
    static var testAnyWindow: Bool {
        TestIdentity.isOn && UserDefaults.standard.bool(forKey: "testExtraBrightnessAnyWindow")
    }

    /// QEMU's window is the active app (the clipboard polls only then).
    private var qemuIsActive: Bool {
        guard let pid = process?.processIdentifier else { return false }
        return NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
    }

    /// The clipboard polls fast only while QEMU's window is the active app.
    private func observeActivation() {
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didActivateApplicationNotification, NSWorkspace.didDeactivateApplicationNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.clipboard?.setVMActive(self.qemuIsActive)
                }
            })
        }
    }

    private func observeSleep() {
        let center = NSWorkspace.shared.notificationCenter
        observers.append(center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.willSleep() }
        })
        observers.append(center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.didWake() }
        })
        // The socket appears a moment after QEMU starts.
        Task { [weak self] in
            for _ in 0..<50 {
                try? await Task.sleep(nanoseconds: 200_000_000)
                guard let self else { return }
                if FileManager.default.fileExists(atPath: self.config.qmpSocket.path) {
                    if (try? self.sleep.connect(to: self.config.qmpSocket.path)) != nil { return }
                }
            }
        }
    }

    private func willSleep() {
        hostAsleep = true
        media?.sleep()
        securityKey?.hostWillSleep()
        try? sleep.prepareForHostSleep(vmIsRunning: isRunning, isStopping: false)
    }

    private func didWake() {
        hostAsleep = false
        venusWatch.woke()
        media?.wake()
        do {
            try sleep.resumeAfterHostWake(vmIsRunning: isRunning, isStopping: false)
            syncClock()
        } catch {
            if !sleep.scheduleWakeRetry({ [weak self] in self?.didWake() }) {
                wakeFailed()
            }
        }
    }

    /// The VM's clock stood still while the Mac slept: set it to the Mac's
    /// (guest agent), a few tries while the guest wakes up.
    private func syncClock() {
        let path = config.agentSocket.path
        Task.detached {
            for _ in 0..<5 {
                if GuestAgent.setTime(socketPath: path) { return }
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }
    }

    /// Resume after sleep failed for good: the VM stays paused. Say so.
    private func wakeFailed() {
        let alert = NSAlert()
        alert.messageText = "\(config.name) did not wake up with the Mac"
        alert.informativeText = "It is paused. Resume it, or shut it down."
        alert.addButton(withTitle: "Resume")
        alert.addButton(withTitle: "Shut Down")
        AskKeys.take(alert.window, overVM: process?.processIdentifier)
        let shutDown = alert.runModal() == .alertSecondButtonReturn
        resumeIfPaused()
        if shutDown { powerDown() } else { syncClock() }
    }

    /// cont on a fresh QMP connection when QEMU reports "paused".
    private func resumeIfPaused() {
        guard let qmp = try? QMPConnection(socketPath: config.qmpSocket.path, identifierPrefix: "omacvm-resume") else { return }
        defer { qmp.close() }
        if let status = try? qmp.execute("query-status"), status["status"] as? String == "paused" {
            _ = try? qmp.execute("cont")
        }
    }

    private func stopObserving() {
        observers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
        observers.removeAll()
        sleep.disconnect()
    }
}

/// The runtime's QEMU binary, read once per app run. Not on the main actor:
/// the app reads it at launch on a background queue (M1/M2 only), so the
/// window never waits for it.
enum RuntimeQEMU {
    static let takesSmallHighWindow = Graphics.qemuTakesSmallHighWindow(binary: Paths.qemu)
}
