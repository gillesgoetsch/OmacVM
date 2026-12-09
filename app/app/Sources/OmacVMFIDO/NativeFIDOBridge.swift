// From try-omarchy (github.com/omacom/try-omarchy), MIT, (c) Try Omarchy contributors:
// macos/Sources/OmarchyVMHelper/NativeFIDOBridge.swift (PR #406), for OmacVM's port.
import Darwin
import Foundation

/// The security key's port (org.omacvm.fido) for one connection to QEMU's
/// socket: FIDOHostCore with the socket and the key's run loop around it.
/// `run()` blocks on its own thread until QEMU closes the socket, `stop()`
/// or a broken channel; the key it holds goes back to macOS at its end.
/// `stop()` and `hostWillSleep()` may come from any thread: they only set a
/// flag that `run()` acts on, so the key is only touched on its thread.
public final class NativeFIDOBridge: @unchecked Sendable {
    private var descriptor: Int32
    private let core: FIDOHostCore
    private let now: () -> ContinuousClock.Instant
    private let lock = NSLock()
    private var stopped = false
    private var sleeping = false

    /// `descriptor`: the connected socket, owned from here on (closed at the
    /// end of `run()`, or here when it cannot be set up).
    public init(descriptor: Int32,
                now: @escaping () -> ContinuousClock.Instant = { ContinuousClock.now },
                open: @escaping FIDOHostCore.Open = HostFIDODevices.openFirst,
                log: @escaping (String) -> Void = { _ in }) throws {
        var noSignal: Int32 = 1
        let flags = fcntl(descriptor, F_GETFL)
        guard flags >= 0, fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) == 0,
              setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            Darwin.close(descriptor)
            throw FIDOError("cannot set up the security key's port")
        }
        self.descriptor = descriptor
        self.now = now
        core = FIDOHostCore(open: open, log: log)
    }

    deinit {
        if descriptor >= 0 { Darwin.close(descriptor) }
    }

    public func stop() {
        lock.lock()
        stopped = true
        lock.unlock()
    }

    /// The Mac is going to sleep: a key the VM holds goes back to macOS
    /// (its open requests cancelled) and the VM hears BYE.
    public func hostWillSleep() {
        lock.lock()
        sleeping = true
        lock.unlock()
    }

    private func flags() -> (stopped: Bool, sleeping: Bool) {
        lock.lock()
        defer {
            sleeping = false
            lock.unlock()
        }
        return (stopped, sleeping)
    }

    public func run() throws {
        defer { close() }
        var chunk = [UInt8](repeating: 0, count: FIDOFrameReader.readLimit)
        while true {
            let (stopped, sleeping) = flags()
            if stopped { return }
            if sleeping { try core.hostWillSleep() }
            try core.tick(at: now())
            let waiting = !core.output.bytes.isEmpty
            var event = pollfd(fd: descriptor, events: Int16(POLLIN | (waiting ? POLLOUT : 0)), revents: 0)
            // A held key's reports come through the run loop below: look
            // again soon while the VM has one.
            let result = Darwin.poll(&event, 1, core.hasSession ? 20 : 200)
            if result < 0 {
                if errno == EINTR { continue }
                throw FIDOError("cannot poll the security key's port")
            }
            if event.revents & Int16(POLLERR | POLLNVAL) != 0 { throw FIDOError("the security key's port failed") }
            if event.revents & Int16(POLLIN | POLLHUP) != 0 {
                let count = Darwin.read(descriptor, &chunk, chunk.count)
                if count == 0 {
                    try core.finish()
                    return
                }
                if count > 0 {
                    try core.receive(Array(chunk[0..<count]), at: now())
                } else if errno != EAGAIN, errno != EWOULDBLOCK, errno != EINTR {
                    throw FIDOError("cannot read the security key's port")
                }
            }
            if event.revents & Int16(POLLOUT) != 0, waiting {
                let count = core.output.bytes.withUnsafeBytes { Darwin.send(descriptor, $0.baseAddress, $0.count, 0) }
                if count > 0 {
                    core.consume(count)
                } else if count == 0 || (errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) {
                    throw FIDOError("cannot write the security key's port")
                }
            }
            CFRunLoopRunInMode(CFRunLoopMode.defaultMode, 0.001, false)
        }
    }

    private func close() {
        if let bye = core.shutdown() {
            _ = bye.withUnsafeBytes { Darwin.send(descriptor, $0.baseAddress, $0.count, 0) }
        }
        Darwin.close(descriptor)
        descriptor = -1
    }
}
