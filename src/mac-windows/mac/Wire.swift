// The stream between the Mac helper and the window in the VM, over the stdin and
// stdout of ssh. ssh logs in and encrypts, so nothing here listens on a port.
//
// Both ways: type (4 bytes), length (4 bytes), payload. Numbers are little-endian,
// coordinates are fractions of the picture (0 to 1). guest/wire.h has the same list.
import Darwin
import Foundation

enum ToGuest: UInt32 {
    case hello = 1 // width, height, pixels per point (Float32)
    case frame = 2 // sequence number, then one HEVC access unit (Annex B)
    case clipboard = 3 // UTF-8
    case pong = 4
}

enum FromGuest: UInt32 {
    case size = 1 // width, height: the pixels that the picture gets
    case ack = 2 // sequence number of a frame that the VM has shown
    case touch = 3 // x, y, phase (0 down, 1 move, 2 up), fingers
    case scroll = 4 // x, y, dx, dy, kind (0 a trackpad, 1 its fingers left it, 2 a mouse wheel)
    case key = 5 // HID usage, modifiers (1 shift, 2 control, 4 option, 8 command), down
    case clipboard = 6 // UTF-8, before the Cmd+V that pastes it
    case ping = 7 // once a second
    case action = 8 // UTF-8: home, lock, left, right, close
}

struct WireError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

/// The window shows these lines, and the VM's journal has them too.
func note(_ message: String) {
    FileHandle.standardError.write(Data("mac-windows: \(message)\n".utf8))
}

/// There is nothing left to show.
func end(_ reason: String) -> Never {
    note(reason)
    exit(1)
}

/// Reads fields off a payload that the VM sent, and never past its end.
struct Fields {
    let data: Data
    private var at = 0
    init(_ data: Data) { self.data = data }

    mutating func next<T: BitwiseCopyable>(_: T.Type = T.self) throws -> T {
        let size = MemoryLayout<T>.size
        guard at + size <= data.count else { throw WireError("a message is too short") }
        defer { at += size }
        return data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: at, as: T.self) }
    }

    /// A number between the limits. NaN is none.
    mutating func next(in limits: ClosedRange<Double>) throws -> Double {
        let value = Double(try next(Float32.self))
        guard value.isFinite else { throw WireError("a coordinate is not a number") }
        return min(max(value, limits.lowerBound), limits.upperBound)
    }
}

final class Wire: @unchecked Sendable {
    /// The VM is untrusted: its longest message is a clipboard.
    private static let longestMessage = 4 << 20
    /// The VM pings once a second, so after this it is asleep or gone.
    private static let silence: Int32 = 15_000 // ms

    private let output: Int32
    private let lock = NSLock()
    private var gone = false

    /// Takes stdout away from everything else in this process, as a stray
    /// print of a framework would break the stream.
    init() {
        output = dup(1)
        dup2(2, 1)
        _ = fcntl(output, F_SETFL, fcntl(output, F_GETFL) | O_NONBLOCK)
        signal(SIGPIPE, SIG_IGN)
    }

    func send(_ type: ToGuest, _ parts: Data...) {
        let length = parts.reduce(0) { $0 + $1.count }
        lock.withLock {
            write(Data(of: type.rawValue) + Data(of: UInt32(length)))
            parts.forEach(write)
        }
    }

    private func write(_ data: Data) {
        data.withUnsafeBytes { bytes in
            var rest = bytes[...]
            while !rest.isEmpty, !gone {
                let n = Darwin.write(output, UnsafeRawBufferPointer(rebasing: rest).baseAddress, rest.count)
                if n >= 0 { rest = rest.dropFirst(n); continue }
                if errno == EINTR { continue }
                // Not for longer, as a VM that is asleep must not hold up the reader, which answers pings.
                var ready = pollfd(fd: output, events: Int16(POLLOUT), revents: 0)
                gone = errno != EAGAIN || poll(&ready, 1, Self.silence) == 0
            }
        }
    }

    /// Hands each message to `handle` until that returns false. Returns false
    /// itself when the VM is gone before.
    func readAll(_ handle: (FromGuest, inout Fields) throws -> Bool) throws -> Bool {
        while let data = read(8) {
            var head = Fields(data)
            let type = try head.next(UInt32.self), length = Int(try head.next(UInt32.self))
            guard let type = FromGuest(rawValue: type) else { throw WireError("unknown message \(type)") }
            guard length <= Self.longestMessage else { throw WireError("a message of \(length) bytes is too long") }
            guard let body = read(length) else { return false }
            var fields = Fields(body)
            if try !handle(type, &fields) { return true }
        }
        return false
    }

    private func read(_ count: Int) -> Data? {
        var data = Data(count: count), at = 0
        while at < count {
            var ready = pollfd(fd: 0, events: Int16(POLLIN), revents: 0)
            if poll(&ready, 1, Self.silence) == 0 { return nil }
            let n = data.withUnsafeMutableBytes { Darwin.read(0, $0.baseAddress! + at, count - at) }
            // sshd may give us one socket for both ways, which doesn't wait then either.
            if n < 0, errno == EINTR || errno == EAGAIN { continue }
            if n <= 0 { return nil }
            at += n
        }
        return data
    }
}

extension Data {
    /// The bytes of a number.
    init<T: BitwiseCopyable>(of value: T) { self = Swift.withUnsafeBytes(of: value) { Data($0) } }
}
