// From try-omarchy (github.com/omacom/try-omarchy), MIT, (c) Try Omarchy contributors:
// macos/Sources/OmarchyVMHelper/HostFIDODevices.swift (PR #406), the policy apart
// from IOKit; a key is found again at every HELLO instead of being chosen once.
import Foundation

/// Which HID interfaces count as a security key a VM may have: USB, FIDO's
/// usage (page 0xF1D0, usage 1) and exactly the CTAPHID layout of one
/// application collection with 64-byte input and output reports and no
/// report ID. Anything else stays with macOS, whatever its vendor.
public enum FIDODevicePolicy {
    public static func supports(transport: String, usagePage: Int, usage: Int,
                                inputBytes: Int, outputBytes: Int, descriptor: Data) -> Bool {
        transport == "USB" && usagePage == 0xf1d0 && usage == 1
            && inputBytes == 64 && outputBytes == 64 && supportsDescriptor(descriptor)
    }

    public static func supportsDescriptor(_ descriptor: Data) -> Bool {
        struct Globals {
            var page: UInt32 = 0
            var size: UInt32 = 0
            var count: UInt32 = 0
        }
        let bytes = Array(descriptor)
        guard !bytes.isEmpty, bytes.count <= 4096 else { return false }
        var globals = Globals()
        var stack: [Globals] = []
        var usage: UInt32?
        var depth = 0
        var collections = 0
        var inputBits = 0
        var outputBits = 0
        var offset = 0
        while offset < bytes.count {
            let prefix = bytes[offset]
            offset += 1
            guard prefix != 0xfe else { return false }
            let size = [0, 1, 2, 4][Int(prefix & 3)]
            guard offset + size <= bytes.count else { return false }
            let value = bytes[offset..<(offset + size)].enumerated().reduce(UInt32(0)) {
                $0 | (UInt32($1.element) << ($1.offset * 8))
            }
            offset += size
            let type = (prefix >> 2) & 3
            let tag = prefix >> 4
            if type == 1 {
                switch tag {
                case 0: globals.page = value
                case 7: globals.size = value
                case 8: return false
                case 9: globals.count = value
                case 10:
                    guard stack.count < 8 else { return false }
                    stack.append(globals)
                case 11:
                    guard let previous = stack.popLast() else { return false }
                    globals = previous
                default: break
                }
            } else if type == 2 {
                guard tag == 0 else { return false }
                usage = value
            } else if type == 0 {
                switch tag {
                case 10:
                    if depth == 0 {
                        guard value == 1, collections == 0,
                              globals.page == 0xf1d0, usage == 1 else { return false }
                        collections += 1
                    } else if value == 1 {
                        return false
                    }
                    depth += 1
                    guard depth <= 8 else { return false }
                case 12:
                    guard depth > 0 else { return false }
                    depth -= 1
                case 8, 9:
                    guard depth > 0, globals.page == 0xf1d0,
                          usage == (tag == 8 ? 0x20 : 0x21),
                          globals.size > 0, globals.size <= 32,
                          globals.count > 0, globals.count <= 512 else { return false }
                    let bits = Int(globals.size * globals.count)
                    if tag == 8 { inputBits += bits } else { outputBits += bits }
                    guard inputBits <= 512, outputBits <= 512 else { return false }
                default: return false
                }
                usage = nil
            } else {
                return false
            }
        }
        return depth == 0 && stack.isEmpty && collections == 1 && inputBits == 512 && outputBits == 512
    }

    /// The key a HELLO gets: of the supported ones plugged in now, the one
    /// with the lowest IORegistry entry ID (the same key each time while the
    /// same keys are plugged in, whatever order IOKit lists them in).
    public static func pick(_ devices: [FIDODeviceIdentity]) -> FIDODeviceIdentity? {
        devices.filter(\.isSupported).min { $0.registryID < $1.registryID }
    }
}

public struct FIDODeviceIdentity: Equatable, Sendable {
    public let registryID: UInt64
    public let name: String
    public let isSupported: Bool

    public init(registryID: UInt64, name: String, isSupported: Bool) {
        self.registryID = registryID
        self.name = name
        self.isSupported = isSupported
    }
}
