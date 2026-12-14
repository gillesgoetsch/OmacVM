// From try-omarchy (github.com/omacom/try-omarchy), MIT, (c) Try Omarchy contributors:
// macos/Sources/OmarchyVMHelper/FIDOProtocol.swift and NativeFIDOBridge.swift (PR #406),
// as one state machine without I/O; the key is found at every HELLO and the
// channel outlives a session (omacom/try-omarchy#500).
import Foundation

/// The Mac's side of the security key's channel, without I/O: what the port
/// read goes in (`receive`), the clock and the key's own events go in
/// (`tick`), and what the VM should read collects in `output`.
///
/// The VM asks for a key with HELLO when an app writes to its "Mac FIDO
/// key". Only then is a key looked for (the supported one with the lowest
/// registry ID) and taken from macOS; READY with the VM's nonce says it is
/// the VM's. No key, or macOS does not hand it over: BYE, and the channel
/// stays for the next HELLO. While the VM has the key its PINGs keep a
/// 10-second lease. The key goes back to macOS on the VM's BYE, a lapsed
/// lease, the Mac going to sleep, a report the key cannot take, or the
/// channel closing: first unlocking what the VM locked and cancelling and
/// resynchronising what it left open (FIDOPendingRequests), then closing.
/// A key that was unplugged is only closed. The Mac tells the VM with BYE
/// whenever it ends a session the VM did not end itself, once: REPORTs and
/// PINGs sent before the VM read it are dropped, as a second BYE could end
/// the VM's next HELLO.
///
/// Of the VM's REPORTs, only FIDO's own CTAPHID commands reach the key
/// (FIDOCommandPolicy); the rest get ERR_INVALID_CMD from here.
///
/// A HELLO within a second of the last one, while a session runs or after
/// one ended any other way than the VM's own BYE, gets BYE and opens
/// nothing: a VM that asks in a loop cannot make the Mac take and give back
/// a key in a loop. After the VM's own BYE a new HELLO is served at once.
///
/// One thread: the key's callbacks only queue, on the thread whose run loop
/// the key was scheduled on (the one calling these), and count from the
/// next call. A callback of a key given back is dropped.
public final class FIDOHostCore {
    /// Find and take a key: its reports and its loss go to the two
    /// callbacks. nil: no supported key is plugged in.
    public typealias Open = (_ received: @escaping ([UInt8]) -> Void,
                             _ removed: @escaping () -> Void) throws -> (FIDOReportDevice, FIDODeviceIdentity)?

    public static let lease = Duration.seconds(10)
    public static let helloGap = Duration.seconds(1)

    private enum DeviceEvent {
        case input([UInt8])
        case gone
    }

    private final class Session {
        let device: FIDOReportDevice
        let identity: FIDODeviceIdentity
        let generation: UInt64
        var pending = FIDOPendingRequests()
        var lease: ContinuousClock.Instant

        init(device: FIDOReportDevice, identity: FIDODeviceIdentity, generation: UInt64, lease: ContinuousClock.Instant) {
            self.device = device
            self.identity = identity
            self.generation = generation
            self.lease = lease
        }
    }

    private let open: Open
    private let nonce: () -> [UInt8]
    private let log: (String) -> Void
    private var reader = FIDOFrameReader()
    public private(set) var output = FIDOOutputBuffer()
    private var session: Session?
    private var generation: UInt64 = 0
    private var events: [(UInt64, DeviceEvent)] = []
    private var lastHello: ContinuousClock.Instant?
    private var lastEndedByVM = true
    private var lastLine: String?

    /// `nonce`: 8 bytes for the CTAPHID_INIT that resynchronises a channel
    /// when the key goes back. `log`: one line per change of hands, the
    /// same line not twice in a row.
    public init(open: @escaping Open,
                nonce: @escaping () -> [UInt8] = { (0..<8).map { _ in UInt8.random(in: .min ... .max) } },
                log: @escaping (String) -> Void = { _ in }) {
        self.open = open
        self.nonce = nonce
        self.log = log
    }

    public var hasSession: Bool { session != nil }

    /// Bytes the port read. Throws for what ends the channel: a frame that
    /// is not protocol 2, a message only the Mac sends, more output than the
    /// VM reads.
    public func receive(_ bytes: [UInt8], at now: ContinuousClock.Instant) throws {
        try deliver()
        for frame in try reader.feed(bytes) { try handle(frame, at: now) }
    }

    /// The port read end-of-file.
    public func finish() throws { try reader.finish() }

    /// The key's queued events, then the lease.
    public func tick(at now: ContinuousClock.Instant) throws {
        try deliver()
        if let s = session, now >= s.lease { try end(cancel: true, why: "the VM stopped renewing its lease") }
    }

    public func hostWillSleep() throws {
        try deliver()
        if session != nil { try end(cancel: true, why: "the Mac is going to sleep") }
    }

    /// The channel closed: the key goes back. The BYE to send if the VM had
    /// the key and nothing else waits to go (sent best-effort: a frame half
    /// sent must not be finished with other bytes).
    public func shutdown() -> [UInt8]? {
        // A key unplugged since the last call gets nothing written.
        let gone = events.contains { if case .gone = $0.1 { $0.0 == session?.generation } else { false } }
        events.removeAll()
        let had = session != nil
        release(cancel: !gone, why: gone ? "it was unplugged" : "the VM's channel closed")
        return had && output.bytes.isEmpty ? FIDOFrame.bye.bytes : nil
    }

    public func consume(_ count: Int) { output.consume(count) }

    private func handle(_ frame: FIDOFrame, at now: ContinuousClock.Instant) throws {
        switch frame {
        case .hello(let nonce):
            try hello(nonce, at: now)
        case .report(let report):
            guard let s = session else { return }
            // Only FIDO's own commands reach the key (FIDOCommandPolicy).
            if let refusal = FIDOCommandPolicy.refusal(report) {
                try output.append(.report(refusal))
                s.lease = now.advanced(by: Self.lease)
                return
            }
            do {
                try s.pending.sent(report)
                try s.device.write(report)
            } catch {
                try end(cancel: true, why: "\(error)")
                return
            }
            s.lease = now.advanced(by: Self.lease)
        case .ping:
            guard let s = session else { return }
            try output.append(.pong)
            s.lease = now.advanced(by: Self.lease)
        case .bye:
            guard session != nil else { return }
            release(cancel: true, why: "the VM let it go")
            lastEndedByVM = true
        case .ready, .pong:
            throw FIDOError("the VM sent a message only the Mac sends")
        }
    }

    private func hello(_ nonce: [UInt8], at now: ContinuousClock.Instant) throws {
        if let last = lastHello, now < last.advanced(by: Self.helloGap), session != nil || !lastEndedByVM {
            release(cancel: true, why: "the VM asked again within a second")
            lastEndedByVM = false
            try output.append(.bye)
            return
        }
        release(cancel: true, why: "the VM asked again")
        lastHello = now
        generation &+= 1
        let g = generation
        let opened: (FIDOReportDevice, FIDODeviceIdentity)?
        do {
            opened = try open({ [weak self] report in self?.events.append((g, .input(report))) },
                              { [weak self] in self?.events.append((g, .gone)) })
        } catch {
            say("not taken: \(error)")
            lastEndedByVM = false
            try output.append(.bye)
            return
        }
        guard let (device, identity) = opened else {
            say("none plugged into the Mac")
            lastEndedByVM = false
            try output.append(.bye)
            return
        }
        session = Session(device: device, identity: identity, generation: g, lease: now.advanced(by: Self.lease))
        say("\(identity.name) is the VM's")
        try output.append(.ready(nonce))
    }

    private func deliver() throws {
        while !events.isEmpty {
            let (g, event) = events.removeFirst()
            guard let s = session, s.generation == g else { continue }
            switch event {
            case .input(let report):
                guard report.count == 64 else {
                    try end(cancel: true, why: "it sent a report that is not CTAPHID's")
                    continue
                }
                s.pending.received(report)
                try output.append(.report(report))
            case .gone:
                try end(cancel: false, why: "it was unplugged")
            }
        }
    }

    /// The Mac ends the session: the key goes back and the VM hears BYE.
    private func end(cancel: Bool, why: String) throws {
        release(cancel: cancel, why: why)
        lastEndedByVM = false
        try output.append(.bye)
    }

    private func release(cancel: Bool, why: String) {
        guard let s = session else { return }
        session = nil
        if cancel {
            for report in s.pending.cancellationReports(nonce: nonce()) { try? s.device.write(report) }
        }
        s.device.close()
        say("\(s.identity.name) back to macOS: \(why)")
    }

    private func say(_ line: String) {
        guard line != lastLine else { return }
        lastLine = line
        log(line)
    }
}
