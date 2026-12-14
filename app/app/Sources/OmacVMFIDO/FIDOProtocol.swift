// From try-omarchy (github.com/omacom/try-omarchy), MIT, (c) Try Omarchy contributors:
// macos/Sources/OmarchyVMHelper/FIDOProtocol.swift (PR #406), for OmacVM's port.
import Foundation

/// Why the security key's channel or a session ended.
public struct FIDOError: Error, Equatable, CustomStringConvertible, Sendable {
    public let description: String
    public init(_ description: String) { self.description = description }
}

/// One message on the port org.omacvm.fido (protocol 2), as both sides frame
/// it: 0x7e, the escaped record, 0x7f; 0x7d..0x7f inside are 0x7d and the
/// byte XOR 0x20. The record is "TOFD", version 2, the kind 1...6 and the
/// payload's length (2 bytes, big-endian): HELLO and READY carry a 16-byte
/// nonce, REPORT one 64-byte CTAPHID report, PING, PONG and BYE nothing.
public enum FIDOFrame: Equatable, Sendable {
    case hello([UInt8])
    case ready([UInt8])
    case report([UInt8])
    case ping
    case pong
    case bye

    public var bytes: [UInt8] {
        let kind: UInt8
        var payload: [UInt8] = []
        switch self {
        case .hello(let nonce): kind = 1; payload = nonce
        case .ready(let nonce): kind = 2; payload = nonce
        case .report(let report): kind = 3; payload = report
        case .ping: kind = 4
        case .pong: kind = 5
        case .bye: kind = 6
        }
        return Self.record([0x54, 0x4f, 0x46, 0x44, 2, kind, 0, UInt8(payload.count)] + payload)
    }

    public static func record(_ bytes: [UInt8]) -> [UInt8] {
        [0x7e] + bytes.flatMap { (0x7d...0x7f).contains($0) ? [0x7d, $0 ^ 0x20] : [$0] } + [0x7f]
    }
}

/// Frames from the port's bytes, in any split. A header that cannot be one
/// of the six fails before its payload is read; 0x7e starts over, so a peer
/// that restarted mid-frame cannot finish an old record with new bytes.
public struct FIDOFrameReader: Sendable {
    public static let readLimit = 4096
    private var buffer: [UInt8] = []
    private var started = false
    private var escaped = false

    public init() {}

    public mutating func feed(_ bytes: [UInt8]) throws -> [FIDOFrame] {
        guard bytes.count <= Self.readLimit else { throw FIDOError("FIDO read exceeds 4 KiB") }
        var frames: [FIDOFrame] = []
        for byte in bytes {
            if byte == 0x7e {
                buffer.removeAll(keepingCapacity: true)
                started = true
                escaped = false
                continue
            }
            guard started else { continue }
            if byte == 0x7f {
                guard !escaped, buffer.count >= 8, buffer.count == 8 + Int(buffer[7]) else {
                    throw FIDOError("incomplete FIDO record")
                }
                switch buffer[5] {
                case 1: frames.append(.hello(Array(buffer.dropFirst(8))))
                case 2: frames.append(.ready(Array(buffer.dropFirst(8))))
                case 3: frames.append(.report(Array(buffer.dropFirst(8))))
                case 4: frames.append(.ping)
                case 5: frames.append(.pong)
                default: frames.append(.bye)
                }
                buffer.removeAll(keepingCapacity: true)
                started = false
                continue
            }
            if byte == 0x7d, !escaped {
                escaped = true
                continue
            }
            if escaped {
                guard (0x5d...0x5f).contains(byte) else { throw FIDOError("invalid FIDO escape") }
            }
            buffer.append(escaped ? byte ^ 0x20 : byte)
            escaped = false
            if buffer.count >= 8 {
                let kind = buffer[5]
                let size = kind <= 2 ? 16 : kind == 3 ? 64 : 0
                guard Array(buffer.prefix(5)) == [0x54, 0x4f, 0x46, 0x44, 2],
                      (1...6).contains(kind), buffer[6] == 0, Int(buffer[7]) == size,
                      buffer.count <= 8 + size else { throw FIDOError("invalid FIDO frame") }
            }
        }
        return frames
    }

    public func finish() throws {
        guard !started else { throw FIDOError("FIDO peer disconnected mid-frame") }
    }
}

/// What waits to go to the VM, bounded: a VM that stops reading cannot make
/// the Mac hold more than 16 KiB. A frame that does not fit is refused whole.
public struct FIDOOutputBuffer: Sendable {
    public static let limit = 64 * 256
    public private(set) var bytes: [UInt8] = []

    public init() {}

    public mutating func append(_ frame: FIDOFrame) throws {
        let message = frame.bytes
        guard bytes.count + message.count <= Self.limit else {
            throw FIDOError("FIDO peer is not draining its reports")
        }
        bytes.append(contentsOf: message)
    }

    public mutating func consume(_ count: Int) {
        bytes.removeFirst(count)
    }
}

/// The CTAPHID commands a VM may start on a key: FIDO's own (PING, MSG,
/// LOCK, INIT, WINK, CBOR, CANCEL). Anything else, a maker's own commands
/// (0xC0...0xFF: a YubiKey's or Nitrokey's settings and firmware updates,
/// for one) included, never reaches the key: the VM gets CTAPHID's
/// ERR_INVALID_CMD on that channel, as from a key that does not know it.
/// Continuation packets carry no command and pass.
public enum FIDOCommandPolicy {
    public static let allowed: Set<UInt8> = [0x81, 0x83, 0x84, 0x86, 0x88, 0x90, 0x91]

    /// nil: the report may go to the key; else the answer for the VM.
    public static func refusal(_ report: [UInt8]) -> [UInt8]? {
        guard report.count == 64, report[4] & 0x80 != 0, !allowed.contains(report[4]) else { return nil }
        return Array(report.prefix(4)) + [0xbf, 0, 1, 0x01] + [UInt8](repeating: 0, count: 56)
    }
}

/// A key the Mac holds for a VM: 64-byte output reports in, closed once.
public protocol FIDOReportDevice: AnyObject {
    func write(_ report: [UInt8]) throws
    func close()
}

/// The CTAPHID requests a VM has open on a key, so letting the key go
/// leaves it as macOS should find it: channels the VM locked are unlocked
/// (CTAPHID_LOCK 0), a CBOR request still running is cancelled
/// (CTAPHID_CANCEL), and every open channel is synchronised again
/// (CTAPHID_INIT on it). A response that completed forgets its request.
public struct FIDOPendingRequests: Sendable {
    private struct Pending: Sendable {
        let command: UInt8
        var remaining: Int?
        var sequence: UInt8 = 0
    }

    private var requests: [UInt32: Pending] = [:]
    private var locks: [UInt32] = []

    public init() {}

    public mutating func sent(_ report: [UInt8]) throws {
        guard report.count == 64 else { throw FIDOError("invalid FIDO report size") }
        guard report[4] & 0x80 != 0 else { return }
        let cid = Self.channel(report)
        let command = report[4]
        if command == 0x86 { requests.removeValue(forKey: cid); return }
        guard cid != 0, cid != UInt32.max, command != 0x91 else { return }
        if command == 0x84, report[5] == 0, report[6] == 1, report[7] != 0 {
            locks.removeAll { $0 == cid }
            locks.append(cid)
            if locks.count > 16 { locks.removeFirst() }
        }
        guard requests[cid] != nil || requests.count < 16 else {
            throw FIDOError("too many outstanding FIDO channels")
        }
        requests[cid] = Pending(command: command)
    }

    public mutating func received(_ report: [UInt8]) {
        let cid = Self.channel(report)
        guard var pending = requests[cid] else { return }
        if report[4] == 0xbb { return }
        if report[4] == 0xbf {
            requests.removeValue(forKey: cid)
            return
        }
        if report[4] & 0x80 != 0 {
            guard report[4] == pending.command else { return }
            pending.remaining = max(0, Int(report[5]) * 256 + Int(report[6]) - 57)
            pending.sequence = 0
        } else {
            guard let remaining = pending.remaining, report[4] == pending.sequence else { return }
            pending.remaining = max(0, remaining - 59)
            pending.sequence &+= 1
        }
        if pending.remaining == 0 {
            requests.removeValue(forKey: cid)
        } else {
            requests[cid] = pending
        }
    }

    public func cancellationReports(nonce: [UInt8]) -> [[UInt8]] {
        precondition(nonce.count == 8)
        let unlocks = locks.map { Self.bytes($0) + [0x84, 0, 1, 0] + [UInt8](repeating: 0, count: 56) }
        return unlocks + requests.keys.sorted().flatMap { cid -> [[UInt8]] in
            let channel = Self.bytes(cid)
            var messages: [[UInt8]] = []
            if requests[cid]?.command == 0x90 {
                messages.append(channel + [0x91, 0, 0] + [UInt8](repeating: 0, count: 57))
            }
            messages.append(channel + [0x86, 0, 8] + nonce + [UInt8](repeating: 0, count: 49))
            return messages
        }
    }

    private static func bytes(_ cid: UInt32) -> [UInt8] {
        [UInt8(cid >> 24), UInt8(truncatingIfNeeded: cid >> 16), UInt8(truncatingIfNeeded: cid >> 8), UInt8(truncatingIfNeeded: cid)]
    }

    private static func channel(_ report: [UInt8]) -> UInt32 {
        report.prefix(4).reduce(0) { ($0 << 8) | UInt32($1) }
    }
}
