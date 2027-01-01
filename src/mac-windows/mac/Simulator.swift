// An iOS Simulator: its screen comes straight from CoreSimulator's framebuffer, and
// input goes in as its own HID messages (Input.swift). So it needs no window on the
// Mac, no Screen Recording and no Accessibility, and works over ssh.
import CoreVideo
import Foundation
import IOSurface

final class Simulator {
    static let developerDir: String = {
        let path = (try? run("/usr/bin/xcode-select", "-p")).map { String(decoding: $0, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) }
        return path ?? "/Applications/Xcode.app/Contents/Developer"
    }()

    let scale: Double // pixels per point
    let size: CGSize // in pixels, upright
    let input: SimulatorInput
    private let udid: String
    private let name: String
    private let device: MWSimDevice
    private let screen: MWSimDescriptor
    private let queue = DispatchQueue(label: "mac-windows.screen", qos: .userInteractive)
    private let lock = NSLock()
    private var surface: IOSurfaceRef?

    /// Starts the device when it does not run yet.
    init(_ udid: String) throws {
        let device = try Self.device(udid)
        let name = device.name ?? "The simulator"
        let started = try Self.start(device, udid, name)
        guard let io = device.io, let screen = Self.screen(of: io) else { throw WireError("\(name) has no screen.") }
        let type = device.deviceType.map { unsafeBitCast($0 as AnyObject, to: MWSimDeviceType.self) }
        (self.udid, self.name, self.device, self.screen) = (udid, name, device, screen)
        scale = Double(type?.mainScreenScale ?? 3)
        size = screen.displaySize
        let points = CGSize(width: size.width / scale, height: size.height / scale)
        var input = try SimulatorInput(device, points)
        if input.lost, started {
            // Nobody has an app open in there yet, so its input can start anew.
            try input.letGo()
            try run("/usr/bin/xcrun", "simctl", "spawn", udid, "launchctl", "kickstart", "-k", "user/foreground/com.apple.backboardd")
            input = try SimulatorInput(device, points)
        }
        if input.lost { throw WireError("Xcode's Device Hub has \(name) open on the Mac and takes its input. Shut it down there and open it again.") }
        self.input = input
        surface = Self.surface(screen.framebufferSurface)
    }

    func start(changed: @escaping () -> Void) {
        DispatchQueue.global().async { [device, name] in
            while device.stateString == "Booted" { sleep(1) }
            end("\(name) was shut down on the Mac.")
        }
        screen.registerScreenCallbacks(with: UUID(), callbackQueue: queue, frameCallback: changed, surfacesChangedCallback: { [self] new, _ in
            lock.withLock { surface = Self.surface(new) }
            changed()
        }, propertiesChangedCallback: { _ in })
    }

    func picture() -> CVPixelBuffer? {
        guard let surface = lock.withLock({ surface }) else { return nil }
        var buffer: Unmanaged<CVPixelBuffer>?
        CVPixelBufferCreateWithIOSurface(nil, surface, nil, &buffer)
        return buffer?.takeRetainedValue()
    }

    func copy(_ text: Data) { _ = try? run("/usr/bin/xcrun", "simctl", "pbcopy", udid, input: text) }
    func clipboard() -> Data? { try? run("/usr/bin/xcrun", "simctl", "pbpaste", udid) }

    /// How the device is turned, in quarter turns to the right.
    var turn: Int {
        // UIInterfaceOrientation, and 0 before the first turn.
        [2: 2, 3: 1, 4: 3][Self.properties(of: screen)?.uiOrientation ?? 0] ?? 0
    }

    /// Turns the device. Its own framebuffer stays upright. The layout of the message
    /// is from idb.
    func turn(to quarters: Int) {
        let port = device.lookup("PurpleWorkspacePort", error: nil)
        guard port != 0 else { return note("The simulator can't be turned yet.") }
        var message = [UInt32](repeating: 0, count: 28)
        message[0] = UInt32(MACH_MSG_TYPE_COPY_SEND)
        message[1] = 108 // bytes
        message[2] = port
        message[5] = 0x7B // a GSEvent
        message[6] = 50 | 0x20000 // the device was turned, says the host
        message[18] = 4 // bytes that follow
        message[19] = [1, 4, 2, 3][quarters] // UIDeviceOrientation
        _ = message.withUnsafeMutableBytes {
            mach_msg($0.baseAddress!.assumingMemoryBound(to: mach_msg_header_t.self), MACH_SEND_MSG | MACH_SEND_TIMEOUT, 108, 0, 0, 1000, 0)
        }
    }

    private static func device(_ udid: String) throws -> MWSimDevice {
        guard dlopen("/Library/Developer/PrivateFrameworks/CoreSimulator.framework/CoreSimulator", RTLD_NOW) != nil,
              let contextClass = NSClassFromString("SimServiceContext") else { throw WireError("Xcode's simulators are not installed on the Mac.") }
        let shared = unsafeBitCast(contextClass as AnyObject, to: MWSimServiceContextClass.self)
        let context = unsafeBitCast(try shared.sharedServiceContext(forDeveloperDir: developerDir) as AnyObject, to: MWSimServiceContext.self)
        let set = unsafeBitCast(try context.defaultDeviceSet() as AnyObject, to: MWSimDeviceSet.self)
        for element in set.devices ?? [] {
            let device = unsafeBitCast(element as AnyObject, to: MWSimDevice.self)
            if device.udid?.uuidString == udid { return device }
        }
        throw WireError("The Mac has no simulator \(udid).")
    }

    /// Boots a device and marks it, so that serve shuts it down later. One that runs
    /// already stays whose it is, and returns false.
    private static func start(_ device: MWSimDevice, _ udid: String, _ name: String) throws -> Bool {
        for _ in 0..<60 where device.stateString == "Shutting Down" { usleep(500_000) }
        if device.stateString == "Booted" { return false }
        note("Starting \(name)…")
        try run("/usr/bin/xcrun", "simctl", "boot", udid, setting: ["SIMCTL_CHILD_OMACVM": "1"])
        for _ in 0..<120 where device.stateString != "Booted" { usleep(500_000) }
        guard device.stateString == "Booted" else { throw WireError("\(name) did not start in time.") }
        return true
    }

    /// The first screen of the device itself, not a port for an external display.
    /// An iPhone that folds has two, and this is the outer one.
    private static func screen(of io: Any) -> MWSimDescriptor? {
        (unsafeBitCast(io as AnyObject, to: MWSimDeviceIO.self).ioPorts ?? []).compactMap { element -> MWSimDescriptor? in
            let port = unsafeBitCast(element as AnyObject, to: MWSimDeviceIOPort.self)
            guard let object = port.descriptor as AnyObject?, let wanted = NSProtocolFromString("SimScreen"), object.conforms(to: wanted) else { return nil }
            let descriptor = unsafeBitCast(object, to: MWSimDescriptor.self)
            guard let state = descriptor.state as AnyObject?, state.responds(to: NSSelectorFromString("displayClass")) else { return nil }
            return unsafeBitCast(state, to: MWSimDisplayState.self).displayClass == 0 ? descriptor : nil
        }.min { (properties(of: $0)?.screenID ?? .max) < (properties(of: $1)?.screenID ?? .max) }
    }

    private static func properties(of screen: MWSimDescriptor) -> MWSimScreenProperties? {
        (screen.screenProperties as AnyObject?).map { unsafeBitCast($0, to: MWSimScreenProperties.self) }
    }

    private static func surface(_ value: Any?) -> IOSurfaceRef? {
        guard let value, CFGetTypeID(value as AnyObject) == IOSurfaceGetTypeID() else { return nil }
        return unsafeBitCast(value as AnyObject, to: IOSurfaceRef.self)
    }
}
