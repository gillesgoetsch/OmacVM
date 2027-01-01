// Touches, keys and buttons for one simulator, as SimulatorKit's own HID messages.
//
// The layout of the touch message is adapted from idb (Meta Platforms, MIT) and
// OpenDeviceHub (Samuel Abada, MIT); see THIRD_PARTY_NOTICES.md.
import Foundation

final class SimulatorInput {
    private typealias Mouse = @convention(c) (UnsafeMutablePointer<CGPoint>, UnsafeMutablePointer<CGPoint>?, UInt32, UInt, CGSize, UInt32) -> UnsafeMutableRawPointer?
    private typealias Keyboard = @convention(c) (UInt32, UInt32) -> UnsafeMutableRawPointer?
    private typealias Button = @convention(c) (Int32, Int32, Int32) -> UnsafeMutableRawPointer?

    /// The simulator ignores us, until it starts anew.
    private(set) var lost = false
    private let device: MWSimDevice
    private let client: MWSimHIDClient
    private let mouse: Mouse
    private let keyboard: Keyboard
    private let button: Button
    private let points: CGSize // of the screen, upright
    private let queue = DispatchQueue(label: "mac-windows.input", qos: .userInteractive)
    private let sending = DispatchGroup()
    private var refused = false // a message since `keep` looked
    private var turn = 0 // quarter turns to the right that the person sees it with
    private var held: UInt8 = 0
    private var edge: UInt32 = 0
    private var finger: CGPoint? // that scrolls
    private var drags = 0

    init(_ device: MWSimDevice, _ points: CGSize) throws {
        // Xcode 27 moved SimulatorKit out of the developer folder.
        let xcode = URL(fileURLWithPath: Simulator.developerDir)
        let paths = [xcode.deletingLastPathComponent().path + "/SharedFrameworks", xcode.path + "/Library/PrivateFrameworks"]
        guard let kit = paths.lazy.compactMap({ dlopen($0 + "/SimulatorKit.framework/SimulatorKit", RTLD_NOW) }).first,
              let mouse = dlsym(kit, "IndigoHIDMessageForMouseNSEvent"),
              let keyboard = dlsym(kit, "IndigoHIDMessageForKeyboardArbitrary"),
              let button = dlsym(kit, "IndigoHIDMessageForButton"),
              let kind = dlsym(kit, "IndigoHIDGetKeyboardType"),
              let client = Self.makeClient(device) else { throw WireError("OmacVM can't send input with this version of Xcode.") }
        self.mouse = unsafeBitCast(mouse, to: Mouse.self)
        self.keyboard = unsafeBitCast(keyboard, to: Keyboard.self)
        self.button = unsafeBitCast(button, to: Button.self)
        (self.device, self.client, self.points) = (device, client, points)
        typealias Kind = @convention(c) () -> UInt8
        try? device.setHardwareKeyboardEnabled(true, keyboardType: unsafeBitCast(kind, to: Kind.self)())
        lost = !keep()
    }

    private static let theirs = "com.apple.coredevice.dtuhidd.active", kept = "org.omacvm.mac-windows.input"

    /// Xcode's Device Hub has an input service of its own. Once that starts, the
    /// simulator cuts off ours unless it has used them, and iOS 27.3 never brings them
    /// back. So each gets an event that does nothing. Returns whether that was in time.
    private func keep() -> Bool {
        func state(_ name: String) -> UInt64 {
            var state: UInt64 = 0
            try? device.darwinNotificationGetState(&state, name: name)
            return state
        }
        if state(Self.kept) == 1 { return true }
        for _ in 0..<100 {
            refused = false
            touch(CGPoint(x: 0.5, y: 0.5), down: false)
            send(keyboard(0xE1, 2))
            send(button(0, 2, 0x33))
            sending.wait()
            guard refused else { break }
            usleep(100_000) // it still starts
        }
        guard state(Self.theirs) == 0 else { return false }
        if !refused { try? device.darwinNotificationSetState(1, name: Self.kept) }
        return true
    }

    /// Makes a simulator whose input starts anew ignore that service.
    func letGo() throws { try device.darwinNotificationSetState(0, name: Self.theirs) }

    private static func makeClient(_ device: MWSimDevice) -> MWSimHIDClient? {
        guard let type = NSClassFromString("SimulatorKit.SimDeviceLegacyHIDClient") else { return nil }
        // Swift can't call an initializer that it does not know, so the runtime does.
        let make = NSSelectorFromString("initWithDevice:error:")
        guard let alloc = class_getClassMethod(type, NSSelectorFromString("alloc")), let start = class_getInstanceMethod(type, make) else { return nil }
        typealias Alloc = @convention(c) (AnyObject, Selector) -> Unmanaged<AnyObject>?
        typealias Start = @convention(c) (Unmanaged<AnyObject>, Selector, AnyObject, UnsafeMutablePointer<Unmanaged<NSError>?>?) -> Unmanaged<AnyObject>?
        guard let raw = unsafeBitCast(method_getImplementation(alloc), to: Alloc.self)(type as AnyObject, NSSelectorFromString("alloc")),
              let ready = unsafeBitCast(method_getImplementation(start), to: Start.self)(raw, make, device as AnyObject, nil) else { return nil }
        return unsafeBitCast(ready.takeRetainedValue(), to: MWSimHIDClient.self)
    }

    // MARK: From the VM

    /// Runs after the input so far.
    func after(_ run: @escaping () -> Void) { queue.async(execute: run) }

    func turn(to quarters: Int) { queue.async { self.turn = quarters } }

    /// The second finger of a pinch is across the middle from the first one.
    func touch(x: Double, y: Double, phase: UInt8, fingers: UInt8) {
        queue.async { [self] in
            lift()
            // A finger that comes from below the screen is the swipe to the Home
            // Screen. The pointer can't start there, so the home bar counts.
            if phase == 0 { edge = fingers == 1 && y > 0.975 ? [3, 4, 2, 1][turn] : 0 }
            let point = upright(CGPoint(x: x, y: y))
            touch(point, fingers == 2 ? CGPoint(x: 1 - point.x, y: 1 - point.y) : nil, down: phase != 2, edge: edge)
        }
    }

    /// iOS takes no scroll events here, so a scroll is a finger that drags. It lifts when
    /// the scrolling ends, and iOS adds its own momentum when it was still moving.
    func scroll(x: Double, y: Double, dx: Double, dy: Double, kind: UInt8) {
        queue.async { [self] in
            let from = CGPoint(x: x, y: y)
            switch kind {
            case 0: drag(from, dx, dy)
            case 1: lift()
            default: // a notch of a mouse wheel, which a finger can't jump
                for i in 0..<8 { queue.asyncAfter(deadline: .now() + .milliseconds(i * 8)) { [self] in drag(from, dx / 8, dy / 8) } }
            }
        }
    }

    func key(usage: UInt32, modifiers: UInt8, down: Bool) {
        guard (0x04...0x73).contains(usage) else { return }
        queue.async { [self] in
            if down { hold(modifiers) }
            send(keyboard(usage, down ? 1 : 2))
            if !down { hold(0) }
        }
    }

    func press(_ name: String) {
        guard let source: Int32 = ["home": 0, "lock": 1][name] else { return }
        queue.async { [self] in
            send(button(source, 1, 0x33))
            queue.asyncAfter(deadline: .now() + 0.08) { [self] in send(button(source, 2, 0x33)) }
        }
    }

    // MARK: To the device

    /// A point that the person sees, on the device as it is built.
    private func upright(_ point: CGPoint) -> CGPoint {
        switch turn {
        case 1: CGPoint(x: point.y, y: 1 - point.x)
        case 2: CGPoint(x: 1 - point.x, y: 1 - point.y)
        case 3: CGPoint(x: 1 - point.y, y: point.x)
        default: point
        }
    }

    private func drag(_ from: CGPoint, _ dx: Double, _ dy: Double) {
        guard dx != 0 || dy != 0 else { return }
        var at = finger ?? hold(from, dx, dy)
        at.x += dx
        at.y += dy
        // Not onto the bars at the edges. It lifts and takes hold on the other side.
        if !(0.07...0.92).contains(at.x) || !(0.07...0.92).contains(at.y) {
            lift()
            at = hold(CGPoint(x: dx > 0 ? 0.1 : dx < 0 ? 0.9 : at.x, y: dy > 0 ? 0.15 : dy < 0 ? 0.85 : at.y), dx, dy)
        }
        finger = at
        touch(upright(at), down: true)
        // A mouse wheel never says that it stopped.
        drags += 1
        queue.asyncAfter(deadline: .now() + 0.15) { [self, drags] in if drags == self.drags { lift() } }
    }

    /// Puts the scrolling finger down and past the 10 points that iOS ignores, so that
    /// the first event already scrolls and a small scroll is never a tap.
    private func hold(_ point: CGPoint, _ dx: Double, _ dy: Double) -> CGPoint {
        var at = CGPoint(x: min(max(point.x, 0.1), 0.9), y: min(max(point.y, 0.12), 0.88))
        touch(upright(at), down: true)
        let (width, height) = turn % 2 == 0 ? (points.width, points.height) : (points.height, points.width)
        if abs(dy) * height >= abs(dx) * width { at.y += copysign(10 / height, dy) } else { at.x += copysign(10 / width, dx) }
        touch(upright(at), down: true)
        return at
    }

    private func lift() {
        if let finger { touch(upright(finger), down: false) }
        finger = nil
    }

    private func hold(_ modifiers: UInt8) {
        for (bit, usage) in [(UInt8(1), UInt32(0xE1)), (2, 0xE0), (4, 0xE2), (8, 0xE3)] where (held ^ modifiers) & bit != 0 {
            send(keyboard(usage, modifiers & bit != 0 ? 1 : 2))
        }
        held = modifiers
    }

    private func send(_ message: UnsafeMutableRawPointer?) {
        guard let message else { return }
        sending.enter()
        client.send(withMessage: message, freeWhenDone: true, completionQueue: queue) { [self] error in
            if error != nil { refused = true }
            sending.leave()
        }
    }

    private func touch(_ point: CGPoint, _ second: CGPoint? = nil, down: Bool, edge: UInt32 = 0) {
        var first = point
        var other = second ?? .zero
        let made = second == nil
            ? mouse(&first, nil, 0x32, down ? 1 : 2, CGSize(width: 1, height: 1), edge)
            : mouse(&first, &other, 0x32, down ? 1 : 2, CGSize(width: 1, height: 1), edge)
        guard let made else { return }
        func put(_ point: CGPoint, _ offset: Int) {
            made.storeBytes(of: Double(point.x), toByteOffset: offset, as: Double.self)
            made.storeBytes(of: Double(point.y), toByteOffset: offset + 8, as: Double.self)
        }
        put(point, 0x3C)
        if let second {
            // The first finger is in there twice, and the device reads the copy.
            put(point, 0xDC)
            put(second, 0x17C)
            send(made)
            return
        }
        // SimulatorKit builds only messages with two fingers. One finger needs an
        // envelope of its own: a header, and the contact in it twice.
        guard let one = calloc(1, 320) else { free(made); return }
        one.storeBytes(of: 144, toByteOffset: 0x18, as: UInt32.self) // size of a contact's record
        one.storeBytes(of: 2, toByteOffset: 0x1C, as: UInt8.self) // a touch
        one.storeBytes(of: 11, toByteOffset: 0x20, as: UInt32.self) // from the digitizer
        one.storeBytes(of: mach_absolute_time(), toByteOffset: 0x24, as: UInt64.self)
        memcpy(one + 0x30, made + 0x30, 112)
        memcpy(one + 0xB0, one + 0x20, 144)
        one.storeBytes(of: 1, toByteOffset: 0xC0, as: UInt32.self)
        one.storeBytes(of: 2, toByteOffset: 0xC4, as: UInt32.self)
        free(made)
        send(one)
    }
}
