import Foundation

/// A USB security key on the Mac for the VM (feature security-key,
/// experimental, off by default; docs/security-key.md; from try-omarchy).
/// Only a VM whose record says security-key=on gets the port org.omacvm.fido
/// and the app's side of it (OmacVMFIDO); every other VM starts exactly as
/// before. The key stays the Mac's until an app in the VM asks for it.
public enum SecurityKey {
    public static let feature = "security-key"
    public static let portName = "org.omacvm.fido"
    /// After org.omacvm.drop (10) on vser0: a port moves no PCI device.
    public static let portNumber = 11

    /// Switched in the window while the VM is stopped: PendingSwitch, as Mac input.
    public static let switchState = PendingSwitch(feature: feature, defaultOn: false)

    public static func isOn(features text: String?) -> Bool { switchState.isOn(features: text) }

    /// QEMU's arguments for the port (`socket` already quoted for QEMU's
    /// option syntax). The app connects to the socket once QEMU runs.
    public static func arguments(socket: String) -> [String] {
        ["-chardev", "socket,id=fido0,path=\(socket),server=on,wait=off",
         "-device", "virtserialport,bus=vser0.0,nr=\(portNumber),chardev=fido0,name=\(portName)"]
    }

    /// The settings row: the same rules as Mac input's (MacIME.row).
    public static func row(record: String?, pending text: String?, running: Bool, busy: Bool, cli: Bool) -> MacIME.Row {
        let p = switchState.pending(text)
        let on = p ?? isOn(features: record)
        if busy { return MacIME.Row(on: on, enabled: false, note: nil) }
        if !running { return MacIME.Row(on: on, enabled: true, note: nil) }
        return MacIME.Row(on: on, enabled: cli, note: p == nil ? nil : "Being set up in the VM for this start.")
    }

    /// The (i) text of the window's row.
    public static let info = "Experimental. Use a USB security key (YubiKey, SoloKey, Titan) plugged into the Mac for passkeys and two-factor sign-ins in the VM's browsers. The key stays with macOS until an app in the VM asks for it, and goes back a moment after that app is done, or when the Mac sleeps. Touch the key when it blinks. Keys on Bluetooth or NFC stay with macOS. Needs a restart of the VM."
}
