import AppKit
import OmacVMDesktop
import OmacVMUSB
import OmacVMUpdate
import OmacVMIcon
import OmacVMWindow
import SwiftUI
import OmacVMFeatures

/// --render-vm-window DIR (test builds and `swift build`, never the released
/// app): draws the app's window (header, window buttons, sidebar, settings)
/// for made-up VMs in a temporary folder, light and dark, into DIR/*.png: at
/// the height it opens with on a 13-inch MacBook Air (WindowSize), scrolled to
/// each section, each state and sheet; and the whole page of settings at
/// once. Writes DIR/heights.txt and exits 1 when something does not fit that
/// window (a sheet taller than it, a part outside the window's sides), the
/// controls at the end of the rows are not on one line (WindowLayout), or the
/// memory warning above this Mac's Best tier is missing, outside the window
/// or shown at Best (memoryPictures). CI runs it.
@MainActor
enum RenderVMWindow {
    /// What the pictures show instead of this Mac's answers.
    struct Preview {
        var keyNote: KeyNote?
        var terminal: CommandLineInstall.State?
        /// The app's OmacVM: Update VM when the VM's is older.
        var appVersion: String? = nil
        /// As on a Mac with a notch (Start in has "including notch").
        var notch = false
        var running: Bool? = nil
        /// Scrolled to this section.
        var section: String? = nil
        var sheet: ReadyView.ReadySheet? = nil
        var magicMouse: Bool? = false
        /// A display that can show HDR (the HDR row).
        var hdr: Bool? = false
        /// A display with headroom above 2x (the extra brightness row).
        var extraBrightness: Bool? = false
        /// The media engine decodes AV1 (true: no Prefer VP9 on YouTube row).
        var decodesAV1: Bool? = true
        /// macOS keeps the menu bar in full screen (#356).
        var menuBar: Bool? = false
        /// Disk › Change… open: what Omarchy needs, the size chosen.
        var disk: (need: DiskSize.Need, gb: Int)? = nil
        /// Skip the notch's (i) open.
        var notchSkipInfo: Bool? = nil
        /// This Mac not set up for the VM (the notice, the header's Update VM).
        var macSetup: MacSetup? = nil
        /// Move to Omarchy 4.5: the card's state (nil: hidden in the pictures).
        var move: OmarchyMoveCard.Preview? = OmarchyMoveCard.Preview(card: .hidden)
        /// The backup row under Storage & Updates (nil: not shown).
        var moveBackup: (bytes: Int64, exact: Bool)? = nil
        /// The Battery saver group open (nil: as the app's key says).
        var batterySaverOpen: Bool? = nil
        /// The setup: what its lookup for a ready made VM said (nil: the Mac's own lookup).
        var prebuilt: PrebuiltImage.Lookup? = nil
    }

    static func allowed(bundleID: String?) -> Bool {
        bundleID == nil || TestHooks.allowed(bundleID: bundleID)
    }

    /// The window's height on a 13-inch MacBook Air.
    nonisolated static let smallHeight = WindowSize.defaultHeight(visible: WindowSize.smallScreenVisible)

    private static var lines: [String] = []
    private static var failed = false

    static func run(into dir: URL) -> Never {
        dirURL = dir
        NSApp.setActivationPolicy(.prohibited)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("omacvm-render-\(getpid())")
        let folder = tmp.appendingPathComponent("Omarchy")
        guard let config = makeVM(folder) else {
            print("could not make the VM folder in \(tmp.path)")
            exit(1)
        }
        // The settings the pictures change are this run's own, put back after.
        let saved = SavedDefaults()
        LayoutProbe.on = true
        let state = AppState(watchDrives: false)
        state.storage.shownRoot = tmp
        state.storage.refresh()
        state.config = config
        state.screen = .ready
        state.message = nil
        let u = Updater.shared
        let terminal = CommandLineInstall.State.installed(at: "/usr/local/bin/omacvm")
        let usual = Preview(keyNote: KeyNote.none, terminal: terminal, notch: true)

        // The usual state at its defaults, no update waiting: each section
        // as the window shows it on a 13-inch MacBook Air (with a notch).
        u.showForRendering(staged: nil, notice: nil, enabled: true, waiting: false, previous: nil, outcome: .upToDate)
        for (i, s) in SettingsNav.items.enumerated() {
            var p = usual
            p.section = s.id
            window("window-\(i + 1)-\(s.id)", state, p)
        }
        // Scrolled to the very bottom by hand: the last section is marked
        // (the sidebar follows the scroll down to the end).
        var end = usual
        end.section = SpyScroll<EmptyView>.end
        window("window-16-scrolled-to-end", state, end)
        // The whole page: as a Mac with a notch and as one without (the
        // Mac mini: Window and Full screen only).
        page("page-1-notch", state, usual)
        var noNotch = usual
        noNotch.notch = false
        page("page-2-no-notch", state, noNotch)

        // Everything on: notes under the switches, a disk job, a Magic Mouse,
        // custom resources, "including notch" chosen, keyboard not allowed.
        try? Data("on\n".utf8).write(to: folder.appendingPathComponent("fast-network"))
        try? USBSwitch.set(true, folder: folder)
        try? USBMemory(devices: [.init(vendor: "0483", product: "3748", name: "STM32 STLink", maker: "STMicroelectronics",
                                       choice: .omarchy, since: "2026-10-07")]).save(folder: folder)
        try? MacFolder.set(FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Documents"), for: config)
        try? VMDisk.setJobs([.grow], config)
        try? NotchArea.write(.fullpanel, folder: folder)
        var custom = config
        custom.cpus = 3
        custom.memoryMB = 6 * 1024
        try? custom.writeResources()
        state.config = custom
        var allOn = usual
        allOn.keyNote = .needsUser
        allOn.magicMouse = true
        allOn.hdr = true
        allOn.extraBrightness = true
        page("page-3-all-on", state, allOn)
        allOn.section = "general"
        window("window-6-custom-resources", state, allOn)
        // Including notch, ready, Keep the Dock away off, and macOS keeping
        // the menu bar in full screen: the note with Open Menu Bar Settings.
        try? Data().write(to: folder.appendingPathComponent(NotchArea.readyFileName))
        Settings.keepDockAway = false
        var menuBar = usual
        menuBar.menuBar = true
        menuBar.section = "display"
        window("window-15-notch-menu-bar", state, menuBar)
        Settings.keepDockAway = true
        // Skip the notch on, the VM ready for it; then not ready yet (its line
        // says what it needs); and its (i) on its own.
        try? NotchSkip.write(true, folder: folder)
        try? Data().write(to: folder.appendingPathComponent(NotchSkip.readyFileName))
        var skip = usual
        skip.section = "display"
        window("window-17-notch-skip", state, skip)
        try? FileManager.default.removeItem(at: folder.appendingPathComponent(NotchSkip.readyFileName))
        window("window-18-notch-skip-not-ready", state, skip)
        try? NotchSkip.write(false, folder: folder)
        sheet("popover-1-notch-skip") { NotchSkipInfo() }
        sheet("popover-1b-notch-apps") { InfoText(text: NotchAppsRow.info) }
        try? FileManager.default.removeItem(at: folder.appendingPathComponent(NotchArea.readyFileName))
        try? NotchArea.write(.native, folder: folder)
        try? VMDisk.setJobs([], config)
        try? config.writeResources()
        state.config = config
        missionControlPictures(state, usual)
        memoryPictures(state, config, usual)
        batterySaverPictures(state, folder, usual)

        // Disk › Change… open: a 128 GB disk with 9 GB used, a smaller size
        // chosen; and a 64 GB one, which cannot shrink, made larger.
        var disk = usual
        disk.section = "storage"
        _ = truncate(config.disk.path, 128 << 30)
        try? config.writeEnv(["DISK_GB": "128"])
        state.config = VMConfig.load(from: folder) ?? config
        disk.disk = (DiskSize.Need(allocated: 13 * DiskSize.gib, used: 9 * DiskSize.gib, rootStart: 2 * DiskSize.gib), 96)
        window("window-7-disk-smaller", state, disk)
        _ = truncate(config.disk.path, 64 << 30)
        try? config.writeEnv(["DISK_GB": "64"])
        state.config = config
        disk.disk = (DiskSize.Need(allocated: 13 * DiskSize.gib, used: 9 * DiskSize.gib, rootStart: 2 * DiskSize.gib), 128)
        window("window-8-disk-larger", state, disk)

        // A VM with a home disk (docs/adr/0077): its row under the disk's.
        // The pictures after it are of a VM without one again.
        let env = folder.appendingPathComponent("vm.env")
        let envBefore = try? Data(contentsOf: env)
        let homeDisk = folder.appendingPathComponent(HomeDisk.file)
        FileManager.default.createFile(atPath: homeDisk.path, contents: Data(count: 8 << 20))
        _ = truncate(homeDisk.path, 200 << 30)
        try? config.writeEnv(["HOME_GB": "200"])
        state.config = VMConfig.load(from: folder) ?? config
        disk.disk = nil
        window("window-8-home-disk", state, disk)
        try? FileManager.default.removeItem(at: homeDisk)
        try? envBefore?.write(to: env)
        state.config = config

        // An update is ready: the banner (and its What's New from the new
        // app's own CHANGELOG), stopped and while the VM runs.
        let staged = makeStagedApp(tmp, version: "3.1.1")
        u.showForRendering(staged: staged, notice: nil, enabled: true, waiting: false, previous: nil)
        window("window-9-update", state, usual)
        var updateRow = usual
        updateRow.section = "storage"
        window("window-9c-update-row", state, updateRow)
        u.showForRendering(staged: nil, notice: nil, enabled: true, waiting: false, previous: nil, checking: true, downloading: "3.1.1",
                             downloaded: (12_300_000, 34_800_000))
        window("window-9d-update-downloading", state, updateRow)
        u.showForRendering(staged: staged, notice: nil, enabled: true, waiting: false, previous: nil)
        var runs = usual
        runs.running = true
        window("window-10-update-vm-runs", state, runs)
        u.showForRendering(staged: staged, notice: Updater.waitingNotice("A VM runs from \(Product.name)", version: "3.1.1"),
                           enabled: true, waiting: true, previous: nil)
        window("window-11-update-waits", state, runs)
        u.showForRendering(staged: Updater.Staged(version: "3.1.1", app: URL(fileURLWithPath: "/nonexistent.app"),
                                                  notes: URL(string: "https://github.com/gillesgoetsch/OmacVM/releases"), teams: []),
                           notice: nil, enabled: true, waiting: false, previous: nil)
        window("window-12-update-no-changelog", state, usual)
        // Update VM asks before it builds a newer memory-optimized kernel.
        let screen = state.screen
        state.creator.showForRendering(kernel: .init(have: "7.2.10-1", latest: "7.2.11-1", cpus: 8, low: 20, high: 30))
        state.screen = .building
        window("window-20-update-kernel-question", state, usual)
        // Update VM: SSH turned the key down and the guest agent did not answer.
        state.creator.showForRendering(keyRefused: config)
        window("window-21-update-ssh-key", state, usual)
        state.screen = screen
        u.showForRendering(staged: staged, notice: nil, enabled: true, waiting: false, previous: nil)
        sheet("sheet-1-whats-new") { WhatsNewSheet(updater: u, running: false) {} }
        // An update past three versions (3.1.0 runs, 3.1.3 is ready): each version's section, newest first.
        u.showForRendering(staged: makeStagedAppThree(tmp), notice: nil, enabled: true, waiting: false, previous: nil, running: "3.1.0")
        sheet("sheet-1b-whats-new-three") { WhatsNewSheet(updater: u, running: false) {} }
        // Past more versions than it shows (3.0.0 runs, 3.0.8 is ready): 5 versions, the rest counted.
        u.showForRendering(staged: makeStagedAppMany(tmp), notice: nil, enabled: true, waiting: false, previous: nil, running: "3.0.0")
        sheet("sheet-1c-whats-new-more") { WhatsNewSheet(updater: u, running: false) {} }
        u.showForRendering(staged: nil, notice: nil, enabled: true, waiting: false, previous: nil)

        // This Mac not set up for the VM: a folder copied from another Mac
        // (the notice and the header's Update VM), the same with a VM from a
        // newer OmacVM, Gestures not allowed yet, the Bridge off in Login Items.
        var notSetUp = usual
        notSetUp.macSetup = MacSetup.parse("verdict\tsetup\nfix\tupdate-vm\nwhy\tother-mac\nhelpers\tOmacVM Bridge|OmacVM Gestures\n"
            + "helper\tOmacVM Bridge\tmissing\tnot installed\nhelper\tOmacVM Gestures\tmissing\tnot installed\n")
        window("window-22-mac-setup-copied", state, notSetUp)
        notSetUp.macSetup = MacSetup.parse("verdict\tsetup\nfix\tupdate-app\nwhy\tother-mac\nhelpers\tOmacVM Gestures\nversion\t3.1.28\nvm-version\t3.2.0\n")
        window("window-23-mac-setup-newer-vm", state, notSetUp)
        notSetUp.macSetup = MacSetup.parse("verdict\tpermission\nfix\tsettings\nhelpers\tOmacVM Gestures\nmissing\tAccessibility, Input Monitoring\n"
            + "helper\tOmacVM Gestures\tpermission\trunning, but Accessibility, Input Monitoring is off\n")
        window("window-24-mac-setup-permission", state, notSetUp)
        notSetUp.macSetup = MacSetup.parse("verdict\tlogin-items\nfix\tlogin-items\nhelpers\tOmacVM Bridge\n")
        notSetUp.running = true
        window("window-25-mac-setup-login-items-vm-runs", state, notSetUp)

        movePictures(state, config, usual, staged: staged)

        // Long names: a VM name of 62 characters, a deep VMs folder, a
        // message, an older OmacVM in the VM (Update VM).
        let longRoot = tmp.appendingPathComponent("A folder with a rather long name for the VMs of this Mac/and-one-more-level-light-test/vms")
        let longFolder = longRoot.appendingPathComponent("OmacVM Test with a very long VM name to check the window sides")
        if let long = makeVM(longFolder, name: longFolder.lastPathComponent) {
            try? Data("3.0.5\n".utf8).write(to: longFolder.appendingPathComponent("omacvm-version"))
            state.storage.shownRoot = longRoot
            state.storage.refresh()
            state.config = long
            state.tell("OmacVM in \(long.name) is now 3.0.5.")
            var p = usual
            p.appVersion = "3.1.0"
            p.keyNote = .needsUser
            window("window-13-long-names", state, p)
            p.section = "storage"
            window("window-14-long-names-storage", state, p)
            state.message = nil
            // The new VM's setup with the same VMs folder.
            state.screen = .setup
            window("setup-1", state, p)
            page("setup-2-page", state, p)
            // A home disk chosen (docs/adr/0077); and with a ready made VM
            // to download, where the row is off and says why.
            state.config.homeGB = 128
            p.prebuilt = PrebuiltImage.Lookup.none
            page("setup-3-home-disk-page", state, p)
            p.prebuilt = .found(PrebuiltImage(release: "prebuilt-3.4.5", bytes: 4_600_000_000, omarchy: "4.5.0"))
            page("setup-4-home-disk-download-page", state, p)
            // The Home disk row's (i), as its popover shows it (InfoButton).
            sheet("popover-4-home-disk") { InfoText(text: HomeDisk.setupHelp) }
            state.screen = .ready
            state.config = config
            state.storage.shownRoot = tmp
            state.storage.refresh()
        } else {
            note("window-13-long-names: could not make the VM folder", fail: true)
        }

        // The other screens.
        state.screen = .driveMissing
        window("screen-1-drive-missing", state, usual)
        state.screen = .unavailable
        window("screen-2-unavailable", state, usual)
        state.screen = .install
        window("screen-3-install", state, usual)
        state.screen = .ready

        // The sheets: Delete (typed, and while the VM runs), All VMs, USB
        // devices, the icon's looks.
        sheet("sheet-2-delete") { DeleteSheet(vm: config, size: 9 * DiskSize.gib, running: false) { _ in } }
        sheet("sheet-3-delete-vm-runs") { DeleteSheet(vm: config, size: 9 * DiskSize.gib, running: true) { _ in } }
        let all = StorageModel()
        all.shownRoot = longRoot
        all.root = longRoot
        all.vms = [("Omarchy", 41), ("OmacVM Test with a very long VM name to check the window sides", 23), ("Bench", 9)].compactMap { n, gb in
            var c = VMConfig()
            c.name = n
            c.location = longRoot.appendingPathComponent(n)
            return StorageModel.Entry(config: c, size: Int64(gb) * DiskSize.gib, legacy: n == "Bench")
        }
        sheet("sheet-4-all-vms") { AllVMsView(storage: all, selected: all.vms.first?.folder) {} }
        usbPictures(folder: folder, into: dir)
        sheet("sheet-8-icon-looks") { AppIconPicker(selected: IconTheme.all[0]) { _ in } }
        // The (i) of Ghostty on the Mac's GPU, as its popover shows it (InfoButton).
        sheet("popover-3-ghostty-gpu") { InfoText(text: GhosttyGPURow.info) }
        // The (i) of VM CPU clock saver: the measured watts and drops (ADR 0073).
        sheet("popover-4-vcpu-clock-saver") { InfoText(text: VCPUClockSaverRow.info) }

        // The icon in every look, for the Dock.
        for t in IconTheme.all {
            if let tiff = AppIcon.image(t, size: 128).tiffRepresentation, let rep = NSBitmapImageRep(data: tiff) {
                try? rep.representation(using: .png, properties: [:])?.write(to: dir.appendingPathComponent("icon-\(t.id).png"))
            }
        }

        // Last: it turns on the accessibility tree, which makes every later picture slower.
        batterySaverAccessibility(state, folder, usual)

        saved.restore()
        try? FileManager.default.removeItem(at: tmp)
        let text = lines.joined(separator: "\n") + "\n"
        try? text.write(to: dir.appendingPathComponent("heights.txt"), atomically: true, encoding: .utf8)
        print(text, terminator: "")
        print("rendered into \(dir.path)")
        exit(failed ? 1 : 0)
    }

    /// Move to Omarchy 4.5: the card under the header in each state (the
    /// offer, blocked by space and by a drive without APFS, stopped with
    /// Resume, stopped with Undo only, interrupted, an Undo cut off, moved with the backup
    /// row), the move's progress with its steps (running and stopped), and
    /// the sheets. The card must be under the header in every picture
    /// ("move-card"), its buttons inside the window.
    private static func movePictures(_ state: AppState, _ config: VMConfig, _ usual: Preview, staged: Updater.Staged) {
        let gib = DiskSize.gib
        func card(_ c: OmarchyMove.Card, problem: String? = nil, backup: (bytes: Int64, exact: Bool)? = nil) -> OmarchyMoveCard.Preview {
            OmarchyMoveCard.Preview(card: c, problem: problem, backup: backup)
        }
        func shown(_ name: String, _ dark: Bool) {
            if LayoutProbe.frames["move-card"] == nil { note("\(name): the move card is missing\(dark ? " (dark)" : "")", fail: true) }
        }
        var p = usual
        p.move = card(.offer)
        window("window-move-1-offer", state, p) { dark in shown("window-move-1-offer", dark) }
        p.move = card(.offer, problem: OmarchyMove.problem(apfs: true, freeBytes: 21 * gib, allocated: 17 * gib,
                                                           diskJobPending: false, resizePending: false, otherCopy: nil))
        window("window-move-2-no-space", state, p) { dark in shown("window-move-2-no-space", dark) }
        p.move = card(.offer, problem: OmarchyMove.problem(apfs: false, freeBytes: 900 * gib, allocated: 17 * gib,
                                                           diskJobPending: false, resizePending: false, otherCopy: nil))
        window("window-move-3-not-apfs", state, p) { dark in shown("window-move-3-not-apfs", dark) }
        p.move = card(.failed(step: 5, reason: "Omarchy's package servers did not answer. Check the Mac's network, then Resume.", resumable: true))
        window("window-move-4-failed-resume", state, p) { dark in shown("window-move-4-failed-resume", dark) }
        p.move = card(.failed(step: 5, reason: "pacman stopped while it switched the packages (log: logs/move-4.5.log).", resumable: false))
        window("window-move-5-failed-undo-only", state, p) { dark in shown("window-move-5-failed-undo-only", dark) }
        p.move = card(.interrupted(step: 5, reason: "", resumable: true))
        window("window-move-6-interrupted", state, p) { dark in shown("window-move-6-interrupted", dark) }
        p.move = card(.running(step: 5))
        window("window-move-18-running-elsewhere", state, p) { dark in shown("window-move-18-running-elsewhere", dark) }
        p.move = card(.undoing(reason: "OmacVM quit or the Mac turned off during Undo. Undo again puts the disk from before the move back."))
        window("window-move-20-undo-cut-off", state, p) { dark in
            shown("window-move-20-undo-cut-off", dark)
            if LayoutProbe.frames["move-resume"] != nil || LayoutProbe.frames["move-keep"] != nil {
                note("window-move-20-undo-cut-off: Resume or Keep offered\(dark ? " (dark)" : "")", fail: true)
            }
        }
        // An app update ready too: the update's banner blue, the offer quiet under it.
        p.move = card(.offer)
        Updater.shared.showForRendering(staged: staged, notice: nil, enabled: true, waiting: false, previous: nil)
        window("window-move-17-offer-with-update", state, p) { dark in
            shown("window-move-17-offer-with-update", dark)
            if LayoutProbe.frames["update-now"] == nil { note("window-move-17-offer-with-update: no update banner", fail: true) }
        }
        Updater.shared.showForRendering(staged: nil, notice: nil, enabled: true, waiting: false, previous: nil)
        p.move = card(.stopping(step: 5))
        window("window-move-16-stopping", state, p) { dark in
            shown("window-move-16-stopping", dark)
            if LayoutProbe.frames["move-stopping"] == nil { note("window-move-16-stopping: no progress in the card\(dark ? " (dark)" : "")", fail: true) }
        }
        p.move = card(.done(since: "2026-11-06T01:12:00Z", kept: false), backup: (12 * gib, true))
        p.moveBackup = (12 * gib, true)
        p.section = "storage"
        window("window-move-7-done", state, p) { dark in shown("window-move-7-done", dark) }
        p.move = card(.done(since: "", kept: true), backup: (17 * gib, false))
        p.moveBackup = (17 * gib, false)
        window("window-move-8-kept", state, p) { dark in shown("window-move-8-kept", dark) }
        p = usual
        p.move = card(.offer)
        p.running = true
        window("window-move-9-offer-vm-runs", state, p) { dark in shown("window-move-9-offer-vm-runs", dark) }

        // The same read from the VM folder's own files (the app's path, no
        // preview): a failed move, then a finished one with its backup (a
        // clone of the made-up disk) and the backup row under Storage.
        let journal = MoveFiles.journalURL(config), backup = MoveFiles.backupURL(config)
        try? "format=1\nstate=failed\nstep=5\nfailed_step=5\nresumable=1\nreason=Omarchy's package servers did not answer. Check the Mac's network, then Resume.\n"
            .write(to: journal, atomically: true, encoding: .utf8)
        try? FileManager.default.createDirectory(at: backup, withIntermediateDirectories: true)
        _ = clonefile(config.disk.path, backup.appendingPathComponent("disk.img").path, 0)
        p = usual
        p.move = nil
        window("window-move-12-from-files-failed", state, p) { dark in shown("window-move-12-from-files-failed", dark) }
        try? "format=1\nstate=done\nstep=8\nfinished=2026-11-06T01:12:00Z\n".write(to: journal, atomically: true, encoding: .utf8)
        try? "4.5.0 aarch64 stable\n".write(to: config.folder.appendingPathComponent(OmarchyMove.recordName), atomically: true, encoding: .utf8)
        p.section = "storage"
        window("window-move-13-from-files-done", state, p) { dark in
            shown("window-move-13-from-files-done", dark)
            if LayoutProbe.frames["trailing-move-backup"] == nil { note("window-move-13-from-files-done: the backup row is missing", fail: true) }
        }
        try? FileManager.default.removeItem(at: journal)
        try? FileManager.default.removeItem(at: backup)
        try? FileManager.default.removeItem(at: config.folder.appendingPathComponent(OmarchyMove.recordName))
        // No record, no journal: offered (every VM before 3.4.0, D4).
        p.section = nil
        window("window-move-14-from-files-offer", state, p) { dark in shown("window-move-14-from-files-offer", dark) }
        // A VM on Omarchy 4.5: no card.
        try? "4.5.0 aarch64 stable\n".write(to: config.folder.appendingPathComponent(OmarchyMove.recordName), atomically: true, encoding: .utf8)
        window("window-move-15-from-files-on-45", state, p) { dark in
            if LayoutProbe.frames["move-card"] != nil { note("window-move-15-from-files-on-45: a card on a 4.5 VM\(dark ? " (dark)" : "")", fail: true) }
        }
        try? FileManager.default.removeItem(at: config.folder.appendingPathComponent(OmarchyMove.recordName))

        // The move's progress (BuildView): at the download, then stopped there.
        let screen = state.screen
        state.creator.showForRendering(move: 5, detail: "Downloading packages (part 6 of 13)", failed: nil)
        state.screen = .building
        window("window-move-10-progress", state, usual)
        state.creator.showForRendering(move: 5, detail: "Downloading packages (part 6 of 13)",
                                       failed: "Omarchy's package servers did not answer. Check the Mac's network, then Resume.", resumable: true)
        window("window-move-11-progress-stopped", state, usual) { dark in
            if LayoutProbe.frames["move-resume-progress"] == nil { note("window-move-11-progress-stopped: no Resume\(dark ? " (dark)" : "")", fail: true) }
        }
        state.creator.showForRendering(move: 5, detail: "Switching the packages (part 7 of 13)",
                                       failed: "pacman stopped while it switched the packages (log: logs/move-4.5.log). Undo brings the disk from before back.",
                                       resumable: false)
        window("window-move-19-progress-undo-only", state, usual) { dark in
            if LayoutProbe.frames["move-resume-progress"] != nil { note("window-move-19-progress-undo-only: Resume where it cannot go on", fail: true) }
        }
        state.creator.showForRendering(move: 5, detail: "", failed: nil)
        state.screen = screen

        sheet("sheet-move-1-confirm") { MoveConfirmSheet(vm: config.name, running: false, need: 31 * gib, free: 212 * gib) { _ in } }
        sheet("sheet-move-2-confirm-vm-runs") { MoveConfirmSheet(vm: config.name, running: true, need: 31 * gib, free: 212 * gib) { _ in } }
        sheet("sheet-move-3-undo") { MoveUndoSheet(vm: config.name, afterMove: true, since: "6 November 2026") { _ in } }
        sheet("sheet-move-3b-undo-kept") { MoveUndoSheet(vm: config.name, afterMove: true, kept: true, since: "6 November 2026") { _ in } }
        sheet("sheet-move-4-undo-stopped") { MoveUndoSheet(vm: config.name, afterMove: false, since: "") { _ in } }
        sheet("sheet-move-5-delete") { MoveDeleteSheet(size: "about 12 GB") { _ in } }
        sheet("sheet-move-6-keep") { MoveKeepSheet(vm: config.name) { _ in } }
    }

    private static func note(_ s: String, fail: Bool = false) {
        lines.append(s)
        if fail { failed = true }
    }

    // MARK: Pictures

    /// Mission Control's row in Input with its picture: off (its text beside
    /// the picture), on, and on an Omarchy below 4.5 (greyed out, the longer
    /// note). Its picture starts where Swipe out's does, the row above it;
    /// and the picture on its own, light and dark.
    private static func missionControlPictures(_ state: AppState, _ usual: Preview) {
        let folder = state.config.folder
        let features = folder.appendingPathComponent("features"), omarchy = folder.appendingPathComponent("omarchy")
        let savedFeatures = try? Data(contentsOf: features), savedOmarchy = try? Data(contentsOf: omarchy)
        func put(_ data: Data?, _ url: URL) {
            if let data { try? data.write(to: url) } else { try? FileManager.default.removeItem(at: url) }
        }
        var p = usual
        p.section = "input"
        func lineUp(_ name: String) -> (Bool) -> Void {
            { dark in
                guard let swipe = LayoutProbe.frames["trailing-swipe-out"], let mc = LayoutProbe.frames["trailing-mission-control"] else {
                    note("\(name): Swipe out's or Mission Control's row is missing\(dark ? " (dark)" : "")", fail: true)
                    return
                }
                if abs(swipe.minX - mc.minX) > WindowLayout.tolerance {
                    note("\(name): Swipe out's and Mission Control's pictures do not line up (\(Int(swipe.minX)) and \(Int(mc.minX)))", fail: true)
                }
            }
        }
        window("window-30-mission-control", state, p, each: lineUp("window-30-mission-control"))
        try? Data("\(MissionControl.feature)=on\n".utf8).write(to: features)
        window("window-31-mission-control-on", state, p, each: lineUp("window-31-mission-control-on"))
        put(savedFeatures, features)
        try? Data("4.0.3 omarchy-mac stable\n".utf8).write(to: omarchy)
        window("window-32-mission-control-40", state, p, each: lineUp("window-32-mission-control-40"))
        put(savedOmarchy, omarchy)
        sheet("picture-1-mission-control") { MissionControlPicture().padding(12) }
    }

    /// The window as the app makes it (main.swift), never on screen, at the
    /// 13-inch MacBook Air's height; checks that every part is inside it and
    /// the rows' controls end on one line.
    private static func window(_ name: String, _ state: AppState, _ preview: Preview, height: Double = smallHeight,
                               each: ((_ dark: Bool) -> Void)? = nil) {
        picture(name, into: dirURL, height: height, each: each) { RootView(state: state, preview: preview) }
        sides(name, height: height)
    }

    /// The window with this content, light and dark (the frames of the dark one stay in LayoutProbe).
    /// `each` looks at LayoutProbe's frames of each, light then dark.
    static func picture<V: View>(_ name: String, into dir: URL, height: Double = smallHeight,
                                 each: ((_ dark: Bool) -> Void)? = nil, _ root: () -> V) {
        for dark in [false, true] {
            LayoutProbe.frames = [:]
            let w = PictureWindow.make(root().environment(\.controlActiveState, .key))
            w.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            w.setContentSize(NSSize(width: WindowSize.width, height: height))
            settle(w)
            if let frame = w.contentView?.superview { WindowPicture.write(frame, "\(name)\(dark ? "-dark" : "")", into: dir) }
            each?(dark)
            w.contentViewController = nil
        }
    }

    /// The whole page of settings at once: a window tall enough for all of it.
    private static func page(_ name: String, _ state: AppState, _ preview: Preview) {
        window(name, state, preview, height: 2600)
        // Cut at the end of the content (the window's own pictures are the
        // check; this one is for reading).
    }

    /// A sheet's content on its own, light and dark: it must fit the window
    /// below its header.
    private static func sheet<V: View>(_ name: String, _ content: () -> V) {
        var height = 0.0
        for dark in [false, true] {
            LayoutProbe.frames = [:]
            let view = NSHostingView(rootView: content().environment(\.controlActiveState, .key))
            let w = PictureWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.borderless],
                                  backing: .buffered, defer: false)
            w.isReleasedWhenClosed = false
            w.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            w.contentView = view
            for _ in 0..<3 {
                view.frame = NSRect(origin: .zero, size: view.fittingSize)
                view.layoutSubtreeIfNeeded()
                RunLoop.main.run(until: Date().addingTimeInterval(0.15))
            }
            height = Double(view.fittingSize.height)
            WindowPicture.write(view, "\(name)\(dark ? "-dark" : "")", into: dirURL)
            w.contentView = nil
        }
        let room = smallHeight - Double(Look.headerHeight) - 16
        let fits = height <= room
        note("\(name): \(Int(height.rounded())) pt" + (fits ? ", fits" : ", TOO TALL for the window (\(Int(room)) at most)"), fail: !fits)
    }

    private static func settle(_ w: NSWindow) {
        for _ in 0..<4 {
            w.contentView?.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        }
    }

    /// Every part inside the window's sides; the rows' controls on one line
    /// (16 pt in from the card), the header's buttons at its margin.
    private static func sides(_ name: String, height: Double) {
        // The strips under the header and the sidebar run edge to edge.
        let boxes = LayoutProbe.boxes().filter { !["update-banner", "message", "notice", "move-card"].contains($0.name) && !$0.name.hasPrefix("nav-") }
        let rowEnd = WindowLayout.width - WindowLayout.contentInset - WindowLayout.rowInset
        var problems = WindowLayout.problems(boxes, width: WindowLayout.width, trailing: ["start"])
        let rows = boxes.filter { $0.name.hasPrefix("trailing-") }
        // A legacy (always shown) scroll bar takes 15 pt off every row alike.
        if let first = rows.first {
            let off = rows.filter { abs($0.maxX - first.maxX) > WindowLayout.tolerance }
            if !off.isEmpty { problems.append("row ends not on one line: " + rows.map { "\($0.name) \(Int($0.maxX.rounded()))" }.joined(separator: ", ")) }
            if first.maxX > rowEnd + WindowLayout.tolerance { problems.append("rows end at \(Int(first.maxX)), past \(Int(rowEnd))") }
        }
        // Settings wider than their column push the whole window, sidebar
        // and all, to the left (Start in's pictures with an always shown
        // scroll bar until 3.2.18: CI on macOS 15 has one).
        if let nav = LayoutProbe.boxes().first(where: { $0.name.hasPrefix("nav-") }),
           abs(nav.minX - WindowLayout.sidebarInset) > WindowLayout.tolerance {
            problems.append("the sidebar's items start at \(Int(nav.minX.rounded())), not \(Int(WindowLayout.sidebarInset)): the settings are wider than their column")
        }
        if let start = boxes.first(where: { $0.name == "start" }),
           abs(start.maxX - (WindowLayout.width - WindowLayout.inset)) > WindowLayout.tolerance {
            problems.append("Start ends at \(Int(start.maxX)), not at \(Int(WindowLayout.width - WindowLayout.inset))")
        }
        note("\(name): \(Int(WindowLayout.width)) x \(Int(height)) pt, sides " + (problems.isEmpty ? "ok" : "WRONG: " + problems.joined(separator: "; ")),
             fail: !problems.isEmpty)
        if ProcessInfo.processInfo.environment["OMACVM_RENDER_BOXES"] != nil {
            lines.append("  " + boxes.map { "\($0.name) \(Int($0.minX.rounded()))-\(Int($0.maxX.rounded()))" }.joined(separator: ", "))
        }
    }

    /// The orange warning under Resources when the memory is above this
    /// Mac's Best tier (ResourceLimits.warning, two long sentences) and the
    /// Resources (i)'s text, with a made-up last run in logs/gpu-memory (as
    /// QEMU writes it, GPUMemory.parse). The memory follows this Mac: 2 GB
    /// above its Best (aboveBestGB). The warning ("note-memory") must be in
    /// both pictures, inside the card's sides and below the header within the
    /// window's height, scrolled to General; at Best it must be gone. The
    /// VM's resources and graphics file are put back after.
    /// Battery saver (BatterySaverGroup): closed with nothing on, and open on
    /// a Mac like an M1 Max (a display that can show HDR, no AV1 decoder):
    /// three on (the line says "3 of 8 on."), HDR off so HDR only in full
    /// screen is greyed with its reason. The group's top row and switch must
    /// be there and inside the window; then the top row's (i).
    private static func batterySaverPictures(_ state: AppState, _ folder: URL, _ usual: Preview) {
        func shown(_ name: String, _ dark: Bool) {
            for probe in ["battery-saver", "trailing-battery-saver", "battery-saver-disclosure"] where LayoutProbe.frames[probe] == nil {
                note("\(name): \(probe) is missing\(dark ? " (dark)" : "")", fail: true)
            }
        }
        var p = usual
        p.hdr = true
        p.decodesAV1 = false
        p.batterySaverOpen = false
        window("page-4-battery-saver-closed", state, p, height: 2600) { dark in shown("page-4-battery-saver-closed", dark) }
        let record = folder.appendingPathComponent("features")
        let before = try? Data(contentsOf: record)
        Settings.hdr = false
        Settings.vcpuClockSaver = true
        Settings.pauseWhileHidden = true
        try? Data("fewer-animations=on\n".utf8).write(to: record)
        state.reloadSettings()
        p.batterySaverOpen = true
        window("page-5-battery-saver-open", state, p, height: 2600) { dark in shown("page-5-battery-saver-open", dark) }
        Settings.vcpuClockSaver = false
        Settings.pauseWhileHidden = false
        if let before { try? before.write(to: record) } else { try? FileManager.default.removeItem(at: record) }
        state.reloadSettings()
        sheet("popover-5-battery-saver") { InfoText(text: BatterySaver.info) }
    }

    /// VoiceOver: in the open group, the top switch ("Battery saver", its
    /// hint "3 of 8 on"), its (i), the disclosure ("Battery saver
    /// switches") and every shown switch below with its own label and (i).
    /// Read from the window's accessibility tree, as VoiceOver reads it.
    private static func batterySaverAccessibility(_ state: AppState, _ folder: URL, _ usual: Preview) {
        var p = usual
        p.hdr = true
        p.decodesAV1 = false
        p.batterySaverOpen = true
        let record = folder.appendingPathComponent("features")
        let before = try? Data(contentsOf: record)
        Settings.hdr = false
        Settings.vcpuClockSaver = true
        Settings.pauseWhileHidden = true
        try? Data("fewer-animations=on\n".utf8).write(to: record)
        state.reloadSettings()
        defer {
            Settings.vcpuClockSaver = false
            Settings.pauseWhileHidden = false
            if let before { try? before.write(to: record) } else { try? FileManager.default.removeItem(at: record) }
            state.reloadSettings()
        }
        // As an assistive app asks for it: SwiftUI builds its accessibility tree only then.
        for attr in ["AXEnhancedUserInterface", "AXManualAccessibility"] {
            NSApp.accessibilitySetValue(true as NSNumber, forAttribute: NSAccessibility.Attribute(rawValue: attr))
        }
        let w = PictureWindow.make(RootView(state: state, preview: p).environment(\.controlActiveState, .key))
        w.setContentSize(NSSize(width: WindowSize.width, height: 2600))
        settle(w)
        _ = w.contentView?.accessibilityChildren()
        settle(w)
        var seen: [(role: String, label: String, value: String, hint: String)] = []
        var nodes = 0, other = 0
        var kinds: [String] = []
        // SwiftUI's own elements answer the NSAccessibility selectors without
        // declaring the Swift protocol: ask by selector, as an assistive app does.
        func ask(_ o: NSObject, _ name: String) -> Any? {
            let sel = NSSelectorFromString(name)
            guard o.responds(to: sel) else { return nil }
            return o.perform(sel)?.takeUnretainedValue()
        }
        func walk(_ e: Any, _ depth: Int) {
            guard depth < 80, let o = e as? NSObject else { other += 1; return }
            nodes += 1
            let label = [ask(o, "accessibilityLabel"), ask(o, "accessibilityTitle")].compactMap { $0 as? String }.first { !$0.isEmpty } ?? ""
            let value = ask(o, "accessibilityValue").map { "\($0)" } ?? ""
            let role = (ask(o, "accessibilityRole") as? String) ?? (ask(o, "accessibilityRole") as? NSAccessibility.Role)?.rawValue ?? ""
            let kids = (ask(o, "accessibilityChildren") as? [Any]) ?? []
            if nodes < 25 { kinds.append("\(type(of: e)):\(role):\(kids.count)") }
            let hint = (ask(o, "accessibilityHelp") as? String) ?? ""
            if !label.isEmpty { seen.append((role, label, value, hint)) }
            for c in kids { walk(c, depth + 1) }
        }
        if let v = w.contentView { walk(v, 0) }
        w.contentViewController = nil
        func has(_ label: String, _ roles: [String], hint: String? = nil) -> Bool {
            seen.contains { $0.label == label && roles.contains($0.role) && (hint == nil || $0.hint == hint) }
        }
        var missing: [String] = []
        if !has(BatterySaver.title, ["AXCheckBox"], hint: "3 of 8 on") { missing.append("switch \"Battery saver\" with the hint \"3 of 8 on\"") }
        if !has("About \(BatterySaver.title)", ["AXButton"]) { missing.append("(i) \"About Battery saver\"") }
        if !has("Battery saver switches", ["AXDisclosureTriangle", "AXButton", "AXGroup", "AXOutline", "AXRow"]) { missing.append("disclosure \"Battery saver switches\"") }
        for c in BatterySaver.Child.allCases {
            if !has(c.title, ["AXCheckBox"]) { missing.append("switch \"\(c.title)\"") }
            if !has("About \(c.title)", ["AXButton"]) { missing.append("(i) \"About \(c.title)\"") }
        }
        if missing.isEmpty {
            note("page-5-battery-saver-open: VoiceOver labels ok (top switch, its hint, (i), disclosure, \(BatterySaver.Child.allCases.count) switches and their (i))")
        } else {
            note("page-5-battery-saver-open: VoiceOver labels missing: \(missing.joined(separator: ", "))", fail: true)
            let near = seen.filter { $0.label.contains("Battery") || $0.label.hasPrefix("About") }.map { "\($0.role) '\($0.label)' '\($0.value)' '\($0.hint)'" }
            note("  seen: \(near.prefix(30).joined(separator: "; ")) | \(nodes) nodes, \(other) not elements: \(kinds.joined(separator: " "))")
        }
    }

    private static func memoryPictures(_ state: AppState, _ config: VMConfig, _ usual: Preview) {
        let limits = ResourceLimits.mac
        let gpu = GPUMemory.file(for: config)
        defer {
            try? FileManager.default.removeItem(at: gpu)
            try? config.writeResources()
            state.config = config
        }
        // Made up; the peak is a 12 GB VM's at 5K with Chrome on the 16 GB Mac mini (2026-10-30).
        try? "in_use_mb=2150\npeak_mb=4619\nbudget_mb=12288\napps_mb=11264\nreserve_mb=1024\npressure=normal\nrefused=0\nlost=0\n"
            .write(to: gpu, atomically: true, encoding: .utf8)
        let mac = "this Mac \(limits.macMemoryGB) GB, Best \(limits.safeMemoryGB) GB, steppers 4-\(limits.memoryGB.upperBound) GB"
        guard let above = limits.aboveBestGB, let peak = GPUMemory.read(for: config) else {
            note("memory-above-best: \(mac): no value above Best, or no graphics file read: nothing drawn", fail: true)
            return
        }
        var c = config
        c.memoryMB = above * 1024
        try? c.writeResources()
        state.config = c
        var general = usual
        general.section = "general"
        let name = "window-26-memory-above-best"
        note("\(name): \(mac), the VM \(above) GB, graphics peak \(peak.peakMB) MB")
        // The card's rows (SettingsSections' column, WindowLayout).
        let left = WindowSize.sidebar + WindowLayout.contentInset + WindowLayout.rowInset
        let right = WindowLayout.width - WindowLayout.contentInset - WindowLayout.rowInset
        let top = Double(Look.headerHeight), bottom = smallHeight, tol = WindowLayout.tolerance
        window(name, state, general) { dark in
            let look = "\(name)\(dark ? "-dark" : "")"
            guard let f = LayoutProbe.frames["note-memory"] else {
                note("\(look): the memory warning is MISSING", fail: true)
                return
            }
            let inside = Double(f.minX) >= left - tol && Double(f.maxX) <= right + tol
                && Double(f.minY) >= top - tol && Double(f.maxY) <= bottom + tol
            note("\(look): memory warning x \(Int(f.minX.rounded()))-\(Int(f.maxX.rounded())) (card \(Int(left))-\(Int(right))), "
                 + "y \(Int(f.minY.rounded()))-\(Int(f.maxY.rounded())) (below the header \(Int(top)), window \(Int(bottom))), "
                 + (inside ? "inside" : "OUTSIDE"), fail: !inside)
        }
        sheet("popover-2-resources") { InfoText(text: GPUMemory.resourcesInfo(peak)) }

        // At Best: no warning.
        let best = Mac.tier(3)
        c.cpus = best.cpus
        c.memoryMB = best.memoryGB * 1024
        try? c.writeResources()
        state.config = c
        let atBest = "window-27-memory-at-best"
        window(atBest, state, general) { dark in
            let look = "\(atBest)\(dark ? "-dark" : "")"
            let shown = LayoutProbe.frames["note-memory"] != nil
            note("\(look): the VM \(best.memoryGB) GB (Best), memory warning " + (shown ? "SHOWN" : "none"), fail: shown)
        }
    }

    private static var dirURL = URL(fileURLWithPath: CommandLine.arguments.last ?? ".")

    // MARK: Made-up things

    /// Made-up devices: two remembered (one plugged in), one new, two macOS keeps.
    static let usbDevices: [USBDevice] = {
        typealias I = USBDevice.Interface
        return [
            USBDevice(id: USBDeviceID(vendor: 0x0483, product: 0x3748), name: "STM32 STLink", deviceClass: 0,
                      interfaces: [I(number: 0, interfaceClass: 0xff, users: [])], maker: "STMicroelectronics",
                      location: 0x0110_0000, address: 3),
            USBDevice(id: USBDeviceID(vendor: 0x0bda, product: 0x2838), name: "RTL2838UHIDIR", deviceClass: 0,
                      interfaces: [I(number: 0, interfaceClass: 0xff, users: [])], maker: "Realtek",
                      location: 0x0120_0000, address: 4),
            USBDevice(id: USBDeviceID(vendor: 0x1050, product: 0x0407), name: "YubiKey OTP+FIDO+CCID", deviceClass: 0,
                      interfaces: [I(number: 0, interfaceClass: 3, users: ["AppleUserUSBHostHIDDevice"])],
                      location: 0x0130_0000, address: 5),
            USBDevice(id: USBDeviceID(vendor: 0x0781, product: 0x5581), name: "Ultra", deviceClass: 0,
                      interfaces: [I(number: 0, interfaceClass: 8, users: ["IOUSBMassStorageInterfaceNub"])],
                      location: 0x0140_0000, address: 6),
        ]
    }()

    private static func usbPictures(folder: URL, into dir: URL) {
        let memory = USBMemory(devices: [
            .init(vendor: "0483", product: "3748", name: "STM32 STLink", maker: "STMicroelectronics", choice: .omarchy, since: "2026-10-07"),
            .init(vendor: "1d50", product: "6089", name: "HackRF One", maker: "Great Scott Gadgets", choice: .mac, since: "2026-10-07"),
        ])
        let before = USBListRows.make(memory: memory, devices: usbDevices, states: nil, vmName: "Omarchy")
        sheet("sheet-5-usb-before-start") { USBDeviceList(source: .picture(before, running: false), vmName: "Omarchy") {} }
        let running = USBListRows.make(memory: memory, devices: usbDevices,
                                       states: [0x0110_0000: .connected, 0x0120_0000: .onMac(remembered: false)], vmName: "Omarchy")
        sheet("sheet-6-usb-running") { USBDeviceList(source: .picture(running, running: true), vmName: "Omarchy", showsTitle: false) {} }
        sheet("sheet-7-usb-empty") { USBDeviceList(source: .picture(USBListRows(), running: false), vmName: "Omarchy") {} }
        // The question, as USBAlertAsker shows it (light and dark).
        let q = USBQuestion(device: usbDevices[0], vmName: "Omarchy", waiting: 0)
        for dark in [false, true] {
            let a = USBAlertAsker.alert(q)
            a.window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            a.layout()
            if let v = a.window.contentView {
                v.layoutSubtreeIfNeeded()
                RunLoop.main.run(until: Date().addingTimeInterval(0.2))
                WindowPicture.write(v, "usb-ask\(dark ? "-dark" : "")", into: dir)
            }
        }
        lines.append("usb-ask: \(q.title) [\(q.connect)] [\(q.keep)] [ ] \(q.always)")
    }

    /// A VM folder as a build leaves it: vm.env, a 64 GB sparse disk.img,
    /// efi-vars.fd, the ready mark.
    private static func makeVM(_ folder: URL, name: String = "Omarchy") -> VMConfig? {
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: folder.appendingPathComponent("logs"), withIntermediateDirectories: true)
            // Balanced on this Mac: the usual choice.
            let t = Mac.tier(1)
            try "NAME='\(name)'\nCPUS=\(t.cpus)\nMEM_MB=\(t.memoryGB * 1024)\nDISK_GB=64\nSSH_PORT=52222\nVM_USER=omarchy\n"
                .write(to: folder.appendingPathComponent("vm.env"), atomically: true, encoding: .utf8)
            fm.createFile(atPath: folder.appendingPathComponent("efi-vars.fd").path, contents: Data())
            fm.createFile(atPath: folder.appendingPathComponent("ready").path, contents: Data())
            let disk = folder.appendingPathComponent("disk.img")
            fm.createFile(atPath: disk.path, contents: Data(count: 8 << 20))
            guard truncate(disk.path, 64 << 30) == 0 else { return nil }
        } catch {
            return nil
        }
        return VMConfig.load(from: folder)
    }

    /// A downloaded app as Updater stages it, with this repo's CHANGELOG.md
    /// under the new version's title.
    private static func makeStagedApp(_ tmp: URL, version: String) -> Updater.Staged {
        let app = tmp.appendingPathComponent("staged/OmacVM.app")
        let res = app.appendingPathComponent("Contents/Resources/omacvm")
        try? FileManager.default.createDirectory(at: res, withIntermediateDirectories: true)
        let changelog = """
        # Changelog

        ## \(version)

        A new settings window: everything about a VM on one page.

        - OmacVM.app: **the VM's settings** in one window with a sidebar: General, Display, Input, Sharing & Devices, \
        Storage & Updates. Resources and the disk's size change in the window itself.
        - **Swipe out to macOS**: past the first or last workspace, a swipe goes on to the macOS Space beside the VM \
        (#342, by @epicoun).
        - **Closing the window** can keep the VM running or ask (#358, by @Vocllum).
        - The update banner says what is new, with `What's New` for the whole list.

        ## 3.0.18

        - Earlier things.
        """
        try? changelog.write(to: res.appendingPathComponent("CHANGELOG.md"), atomically: true, encoding: .utf8)
        return Updater.Staged(version: version, app: app, notes: URL(string: "https://github.com/gillesgoetsch/OmacVM/releases/tag/v\(version)"),
                              teams: [])
    }
}

extension RenderVMWindow {
    /// A downloaded 3.1.3 whose CHANGELOG.md has 3.1.3, 3.1.2 and 3.1.1 after
    /// the running 3.1.0, with intros and items as long as real ones.
    static func makeStagedAppThree(_ tmp: URL) -> Updater.Staged {
        let app = tmp.appendingPathComponent("staged-three/OmacVM.app")
        let res = app.appendingPathComponent("Contents/Resources/omacvm")
        try? FileManager.default.createDirectory(at: res, withIntermediateDirectories: true)
        let changelog = """
        # Changelog

        ## 3.1.3

        In OmacVM.app VMs, what the VM frees reaches the Mac when it is idle, and Brave, Vivaldi and Electron
        draw canvas and SVG paths on the GPU. Needs the app update (from the VM's next start); Update VM too
        for Brave, Vivaldi and Electron. UTM, Fusion and Parallels: nothing changes.

        - **What the VM frees reaches the Mac (OmacVM.app, #652).** At most every 15 minutes, while macOS's
          memory pressure is normal and the VM is quiet, it gives back the file cache it has not used lately
          and gathers its free memory into blocks it can hand back.
        - **Brave, Vivaldi and Electron draw on the GPU (#648).** Canvas and SVG paths no longer fall back
          to the CPU in Chromium browsers other than Chrome.
        - A Vulkan app that loses its graphics is counted, named and told, and ends alone instead of the VM.

        ## 3.1.2

        USB Devices… in the app menu while the VM runs, and a switch for Ghostty on the Mac's GPU
        (experimental, off by default). Needs the app update.

        - **USB Devices…** in the app menu: plug a device into the running VM or take it back without
          opening the settings (#640, by @Vocllum).
        - **Ghostty on the Mac's GPU** (experimental, under Graphics): Ghostty draws with Zink over Venus
          instead of the CPU.

        ## 3.1.1

        A new settings window: everything about a VM on one page.

        - OmacVM.app: **the VM's settings** in one window with a sidebar: General, Display, Input, Sharing & Devices, \
        Storage & Updates.
        - **Swipe out to macOS**: past the first or last workspace, a swipe goes on to the macOS Space beside the VM \
        (#342, by @epicoun).

        ## 3.1.0

        - Running now: not shown.
        """
        try? changelog.write(to: res.appendingPathComponent("CHANGELOG.md"), atomically: true, encoding: .utf8)
        return Updater.Staged(version: "3.1.3", app: app, notes: URL(string: "https://github.com/gillesgoetsch/OmacVM/releases/tag/v3.1.3"),
                              teams: [])
    }

    /// A downloaded 3.0.8 whose CHANGELOG.md has 8 versions after the running
    /// 3.0.0, 7 items each: more than What's New shows.
    static func makeStagedAppMany(_ tmp: URL) -> Updater.Staged {
        let app = tmp.appendingPathComponent("staged-many/OmacVM.app")
        let res = app.appendingPathComponent("Contents/Resources/omacvm")
        try? FileManager.default.createDirectory(at: res, withIntermediateDirectories: true)
        var changelog = "# Changelog\n"
        for v in (1...8).reversed() {
            changelog += "\n## 3.0.\(v)\n\nFixes for 3.0.\(v - 1).\n\n"
            changelog += (1...7).map { "- Fix \($0) of 3.0.\(v): a line about what changed for the VM." }.joined(separator: "\n") + "\n"
        }
        try? changelog.write(to: res.appendingPathComponent("CHANGELOG.md"), atomically: true, encoding: .utf8)
        return Updater.Staged(version: "3.0.8", app: app, notes: URL(string: "https://github.com/gillesgoetsch/OmacVM/releases/tag/v3.0.8"),
                              teams: [])
    }
}

/// An offscreen window that draws as the window in front would.
@MainActor
final class PictureWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }

    static func make<V: View>(_ root: V) -> NSWindow {
        let w = PictureWindow(contentRect: NSRect(x: 0, y: 0, width: WindowSize.width, height: RenderVMWindow.smallHeight),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        w.titleVisibility = .hidden
        w.titlebarAppearsTransparent = true
        let bar = NSToolbar(identifier: "OmacVM.picture")
        bar.allowsUserCustomization = false
        w.toolbar = bar
        w.toolbarStyle = .unified
        w.isReleasedWhenClosed = false
        let host = NSHostingController(rootView: root)
        host.sizingOptions = []
        w.contentViewController = host
        return w
    }
}

/// The app's own settings, put back as they were after the pictures.
@MainActor
private struct SavedDefaults {
    let app: [String: Any]

    init() {
        app = UserDefaults.standard.persistentDomain(forName: Bundle.main.bundleIdentifier ?? "") ?? [:]
    }

    func restore() {
        if let id = Bundle.main.bundleIdentifier { UserDefaults.standard.setPersistentDomain(app, forName: id) }
    }
}
