// From try-omarchy (github.com/omacom/try-omarchy), MIT, (c) Try Omarchy contributors:
// macos/Sources/OmarchyVMHelper/HostFIDODevices.swift (PR #406), for OmacVM's port.
import Foundation
import IOKit.hid

/// The security keys plugged into the Mac, through IOKit.
public enum HostFIDODevices {
    /// The key a HELLO gets (FIDODevicePolicy.pick), taken from macOS
    /// (kIOHIDOptionsTypeSeizeDevice) until closed. nil: no supported key is
    /// plugged in. Its callbacks come on the calling thread's run loop: run
    /// it (CFRunLoopRunInMode) to get the key's reports and its removal (or
    /// a failed read). A report that is not one whole 64-byte input report
    /// comes as an empty array.
    public static func openFirst(received: @escaping ([UInt8]) -> Void,
                                 removed: @escaping () -> Void) throws -> (FIDOReportDevice, FIDODeviceIdentity)? {
        let available = devices().compactMap { device in identity(device).map { (device, $0) } }
        guard let chosen = FIDODevicePolicy.pick(available.map(\.1)),
              let device = available.first(where: { $0.1 == chosen })?.0 else { return nil }
        return (try MacFIDODevice(device: device, received: received, removed: removed), chosen)
    }

    private static func devices() -> [IOHIDDevice] {
        let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        IOHIDManagerSetDeviceMatching(manager, [
            kIOHIDDeviceUsagePageKey: 0xf1d0,
            kIOHIDDeviceUsageKey: 1,
            kIOHIDTransportKey: "USB",
        ] as CFDictionary)
        return (IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice>).map(Array.init) ?? []
    }

    private static func identity(_ device: IOHIDDevice) -> FIDODeviceIdentity? {
        var id: UInt64 = 0
        guard IORegistryEntryGetRegistryEntryID(IOHIDDeviceGetService(device), &id) == KERN_SUCCESS,
              id != 0 else { return nil }
        func integer(_ key: String) -> Int { (IOHIDDeviceGetProperty(device, key as CFString) as? NSNumber)?.intValue ?? 0 }
        let supported = FIDODevicePolicy.supports(
            transport: IOHIDDeviceGetProperty(device, kIOHIDTransportKey as CFString) as? String ?? "",
            usagePage: integer(kIOHIDPrimaryUsagePageKey), usage: integer(kIOHIDPrimaryUsageKey),
            inputBytes: integer(kIOHIDMaxInputReportSizeKey), outputBytes: integer(kIOHIDMaxOutputReportSizeKey),
            descriptor: IOHIDDeviceGetProperty(device, kIOHIDReportDescriptorKey as CFString) as? Data ?? Data()
        )
        return FIDODeviceIdentity(registryID: id,
                                  name: IOHIDDeviceGetProperty(device, kIOHIDProductKey as CFString) as? String ?? "USB security key",
                                  isSupported: supported)
    }
}

private final class MacFIDODevice: FIDOReportDevice {
    private var device: IOHIDDevice?
    private let buffer: UnsafeMutablePointer<UInt8>
    private let received: ([UInt8]) -> Void
    private let removed: () -> Void

    init(device: IOHIDDevice, received: @escaping ([UInt8]) -> Void, removed: @escaping () -> Void) throws {
        // Opened before the buffer exists: a refusal throws before the object
        // is whole, so deinit (which frees the buffer) never runs for it.
        guard IOHIDDeviceOpen(device, IOOptionBits(kIOHIDOptionsTypeSeizeDevice)) == kIOReturnSuccess else {
            throw FIDOError("macOS did not hand over the security key")
        }
        self.device = device
        self.received = received
        self.removed = removed
        buffer = .allocate(capacity: 64)
        buffer.initialize(repeating: 0, count: 64)
        let context = Unmanaged.passUnretained(self).toOpaque()
        IOHIDDeviceRegisterInputReportCallback(device, buffer, 64, { context, result, _, type, id, report, count in
            guard let context else { return }
            let owner = Unmanaged<MacFIDODevice>.fromOpaque(context).takeUnretainedValue()
            // A failed read: the key is going away (unplugged, asleep); no
            // report can reach it any more.
            guard result == kIOReturnSuccess else { owner.removed(); return }
            guard type == kIOHIDReportTypeInput, id == 0, count == 64 else { owner.received([]); return }
            owner.received(Array(UnsafeBufferPointer(start: report, count: 64)))
        }, context)
        IOHIDDeviceRegisterRemovalCallback(device, { context, _, _ in
            guard let context else { return }
            Unmanaged<MacFIDODevice>.fromOpaque(context).takeUnretainedValue().removed()
        }, context)
        IOHIDDeviceScheduleWithRunLoop(device, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)
    }

    deinit {
        close()
        buffer.deallocate()
    }

    func write(_ report: [UInt8]) throws {
        guard let device, report.count == 64 else { throw FIDOError("the security key is closed") }
        let result = report.withUnsafeBufferPointer {
            IOHIDDeviceSetReport(device, kIOHIDReportTypeOutput, 0, $0.baseAddress!, $0.count)
        }
        guard result == kIOReturnSuccess else { throw FIDOError("the security key took no report") }
    }

    func close() {
        guard let opened = device else { return }
        device = nil
        IOHIDDeviceRegisterInputReportCallback(opened, buffer, 64, nil, nil)
        IOHIDDeviceRegisterRemovalCallback(opened, nil, nil)
        IOHIDDeviceUnscheduleFromRunLoop(opened, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)
        IOHIDDeviceClose(opened, IOOptionBits(kIOHIDOptionsTypeSeizeDevice))
    }
}
