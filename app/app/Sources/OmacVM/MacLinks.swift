import Foundation

/// What of the Mac one VM may use, from its features: `omacvm apply` writes
/// them into the VM's folder (`features`: "bridge=on gestures=off ...").
/// A feature that is off gets nothing from the Mac: its port on the Mac's
/// 127.0.0.1 stays closed to this VM (patched libslirp) and the app does not
/// serve its virtio port. No file (a VM set up before this): everything, as
/// before. The fast network (vmnet) reaches the Mac directly: there only the
/// VM side keeps a feature that is off away from the Mac.
struct MacLinks: Equatable {
    var omanotch = true   // Omanotch, 127.0.0.1:47811
    var gestures = true   // OmacVM Gestures, 127.0.0.1:47830
    var bridge = true     // OmacVM Bridge, 127.0.0.1:47831
    var battery = true    // the app's battery port
    var camera = true     // the app's camera port
    /// Touch ID: off unless the file says touch-id=on (a feature that is off
    /// by default; VMs set up before it never had it). Only for the record:
    /// from 3.0.4 every VM gets the org.omacvm.auth port and its relay
    /// (Runner), and the Bridge answers "off" while it is off.
    var touchID = false
    /// The Mac's input methods (mac-ime): off unless the file says mac-ime=on.
    /// Only then does this start get the org.omacvm.ime port and QEMU's
    /// window code its socket (Runner, OmacVMFeatures' MacIME); turned on while the VM runs, it
    /// waits for the next start.
    var macIME = false
    /// Drag and drop (drag-drop): off unless the file says drag-drop=on. Only
    /// then does this start get the org.omacvm.drop port, the read-only drop
    /// share and QEMU's drop socket (Runner, OmacVMDrop). Not in `record`:
    /// its own qemu.log line says it ("drag and drop: ...").
    var dragDrop = false
    /// A USB security key (security-key): off unless the file says
    /// security-key=on. Only then does this start get the org.omacvm.fido port
    /// and the app's side of it (Runner, OmacVMFIDO); turned on while the VM
    /// runs, it waits for the next start.
    var securityKey = false

    init() {}

    /// From the file's text; a feature it does not name stays on.
    init(features text: String) {
        var on: [String: Bool] = [:]
        for word in text.split(whereSeparator: { $0 == " " || $0 == "\n" || $0 == "\t" }) {
            let kv = word.split(separator: "=", maxSplits: 1)
            if kv.count == 2 { on[String(kv[0])] = kv[1] == "on" }
        }
        omanotch = on["omanotch"] ?? true
        gestures = on["gestures"] ?? true
        bridge = on["bridge"] ?? true
        battery = on["battery"] ?? true
        camera = on["camera"] ?? true
        touchID = on["touch-id"] ?? false
        macIME = on["mac-ime"] ?? false
        dragDrop = on["drag-drop"] ?? false
        securityKey = on["security-key"] ?? false
    }

    static func load(folder: URL) -> MacLinks {
        guard let text = try? String(contentsOf: folder.appendingPathComponent("features"), encoding: .utf8) else {
            return MacLinks()
        }
        return MacLinks(features: text)
    }

    /// OMACVM_SLIRP_HOST_PORTS: empty means none.
    var hostPorts: String { hostPorts(test: TestIdentity.isOn) }

    /// The test identity's VMs reach its own Gestures and Bridge (47930,
    /// 47931) on the usual guest ports, and never the installed helpers.
    /// Omanotch goes to 47911, where only a test Omanotch listens (its
    /// `port` setting; src/omanotch/README.md), never the installed one.
    func hostPorts(test: Bool) -> String {
        let ports = test
            ? [(omanotch, "47811>47911"), (gestures, "47830>47930"), (bridge, "47831>47931")]
            : [(omanotch, "47811"), (gestures, "47830"), (bridge, "47831")]
        return ports.filter { $0.0 }.map { $0.1 }.joined(separator: ",")
    }

    /// For qemu.log, which omacvm check reads: "Omanotch on, Gestures off, ...".
    /// "Touch ID port on": this start has the port whatever the setting, so
    /// turning Touch ID on needs no restart (src/lib/app.sh app_links_stale;
    /// an older omacvm still reads "Touch ID on|off" as the port). "Mac input
    /// methods on": this start has the org.omacvm.ime port; "USB security key
    /// on" the org.omacvm.fido port.
    var record: String {
        [("Omanotch", omanotch), ("Gestures", gestures), ("Bridge", bridge), ("battery", battery), ("camera", camera),
         ("Touch ID", touchID), ("Touch ID port", true), ("Mac input methods", macIME), ("USB security key", securityKey)]
            .map { "\($0.0) \($0.1 ? "on" : "off")" }.joined(separator: ", ")
    }
}

/// OmacVM's test identity ("OmacVM Test", app/scripts/build-app.sh
/// --test-identity): its own Gestures and Bridge in Contents/Helpers, on
/// their own ports and folders. A test VM never reaches the installed helpers.
enum TestIdentity {
    static let isOn = isTest(Bundle.main.bundleIdentifier)
    /// org.omacvm.app.test, and a lane's copy of it re-signed as
    /// org.omacvm.app.test.<lane>: such a copy counted as the release app
    /// before, so it used the installed helpers' ports and the user's files.
    static func isTest(_ id: String?) -> Bool {
        guard let id else { return false }
        return id == "org.omacvm.app.test" || id.hasPrefix("org.omacvm.app.test.")
    }
    /// The Bridge's folder (token, relay key, relay socket).
    static let bridgeFolder = isOn ? "omacvm-test-bridge" : "omacvm-bridge"
    /// For the scripts the app runs: their Mac side starts the test helpers
    /// and keeps away from the installed ones (src/mac/install.sh).
    static func environment(_ base: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        var e = base
        if isOn { e["OMACVM_TEST_IDENTITY"] = "1" }
        return e
    }
}
