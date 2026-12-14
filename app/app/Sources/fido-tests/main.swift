// From try-omarchy (github.com/omacom/try-omarchy), MIT, (c) Try Omarchy contributors:
// macos/Tests/OmarchyVMHelperTests/FIDO*.swift (PR #406), as one runner without
// Xcode, for OmacVM's port; the host's state machine and its event-order
// property test are OmacVM's.
// The security key's Mac side (OmacVMFIDO), without a key or a VM:
//   cd app/app && swift run fido-tests
// Which keys a VM may have, the wire (src/fido/tests/fido-wire-vectors.json,
// the guest's tests read the same), the requests a key is left with, the
// host's rules (FIDOHostCore), the bridge on a real socket, and seeded random
// event orders against a model. Exit 0 when all pass. CI runs it.
import Darwin
import Foundation
import OmacVMFIDO

var failures = 0
func expect(_ ok: Bool, _ what: String, line: Int = #line) {
    if ok { print("ok   \(what)") } else { print("FAIL \(what) (line \(line))"); failures += 1 }
}
/// For loops: only a failure prints (the first few of each kind).
var quietFailures: [String: Int] = [:]
func check(_ ok: Bool, _ what: @autoclosure () -> String, line: Int = #line) {
    guard !ok else { return }
    failures += 1
    let key = "\(line)"
    quietFailures[key, default: 0] += 1
    if quietFailures[key]! <= 5 { print("FAIL \(what()) (line \(line))") }
}
func throwsError(_ body: () throws -> Void) -> Bool {
    do { try body() } catch { return true }
    return false
}

// MARK: Fixtures

struct Generator {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return state
    }
    mutating func int(_ n: Int) -> Int { Int((next() >> 33) % UInt64(n)) }
    mutating func chance(_ percent: Int) -> Bool { int(100) < percent }
    mutating func report() -> [UInt8] { (0..<64).map { _ in UInt8(truncatingIfNeeded: next() >> 32) } }
    mutating func bytes(_ n: Int) -> [UInt8] { (0..<n).map { _ in UInt8(truncatingIfNeeded: next() >> 40) } }
}

let seed: UInt64 = 0xf1d0_2026_1021
let ctaphid = Data([
    0x06, 0xd0, 0xf1, 0x09, 0x01, 0xa1, 0x01, 0x09, 0x20, 0x15, 0x00,
    0x26, 0xff, 0x00, 0x75, 0x08, 0x95, 0x40, 0x81, 0x02, 0x09, 0x21,
    0x15, 0x00, 0x26, 0xff, 0x00, 0x75, 0x08, 0x95, 0x40, 0x91, 0x02, 0xc0,
])
let nonce16 = [UInt8](0..<16)

func item(_ type: UInt8, _ tag: UInt8, _ value: UInt32, width: Int = 1) -> [UInt8] {
    let minimum = value > 0xffff ? 4 : value > 0xff ? 2 : 1
    let size = max(width, minimum)
    let code: UInt8 = size == 4 ? 3 : UInt8(size)
    return [(tag << 4) | (type << 2) | code] + (0..<size).map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) }
}

func descriptor(inputSize: UInt32 = 8, outputSize: UInt32 = 8, width: Int = 1, savedGlobals: Bool = false,
                nesting: Int = 0, reportID: UInt32? = nil) -> Data {
    var bytes = item(1, 0, 0xf1d0, width: width) + item(2, 0, 1, width: width) + [0xa1, 1]
    if savedGlobals { bytes += [0xa4] + item(1, 0, 7) + item(1, 7, 3) + item(1, 9, 2) + [0xb4] }
    for _ in 0..<nesting { bytes += item(2, 0, 0x20) + [0xa1, 0] }
    if let reportID { bytes += item(1, 8, reportID) }
    bytes += item(1, 1, 0) + item(1, 2, 1)
    bytes += item(2, 0, 0x20, width: width) + item(1, 7, inputSize, width: width)
        + item(1, 9, 512 / inputSize, width: width) + [0x81, 2]
    bytes += item(2, 0, 0x21, width: width) + item(1, 7, outputSize, width: width)
        + item(1, 9, 512 / outputSize, width: width) + [0x91, 2]
    bytes += [UInt8](repeating: 0xc0, count: nesting + 1)
    return Data(bytes)
}

func supports(_ d: Data, transport: String = "USB", page: Int = 0xf1d0, usage: Int = 1,
              input: Int = 64, output: Int = 64) -> Bool {
    FIDODevicePolicy.supports(transport: transport, usagePage: page, usage: usage,
                              inputBytes: input, outputBytes: output, descriptor: d)
}

func channelBytes(_ cid: UInt32) -> [UInt8] {
    [UInt8(cid >> 24), UInt8(truncatingIfNeeded: cid >> 16), UInt8(truncatingIfNeeded: cid >> 8), UInt8(truncatingIfNeeded: cid)]
}

func report(cid: UInt32 = 0x0102_0304, command: UInt8 = 0x90, size: Int = 1) -> [UInt8] {
    channelBytes(cid) + [command, UInt8(size >> 8), UInt8(size & 255)] + [UInt8](repeating: 0, count: 57)
}

func frames(_ bytes: [UInt8]) -> [FIDOFrame] {
    var reader = FIDOFrameReader()
    var out: [FIDOFrame] = []
    var offset = 0
    while offset < bytes.count {
        let end = min(bytes.count, offset + FIDOFrameReader.readLimit)
        out += (try? reader.feed(Array(bytes[offset..<end]))) ?? []
        offset = end
    }
    return out
}

/// A key the tests hand to FIDOHostCore: what it was sent, how often it was
/// closed; `onWrite` lets it answer (on the caller's thread, as IOKit would
/// on the bridge's run loop).
final class Key: FIDOReportDevice {
    let id: UInt64
    var writes: [[UInt8]] = []
    var attempts = 0
    var closes = 0
    var failWrites = false
    var unplugged = false
    var writesAfterUnplug = 0
    var received: (([UInt8]) -> Void)?
    var removed: (() -> Void)?
    var onWrite: (([UInt8]) -> Void)?

    init(id: UInt64 = 1) { self.id = id }

    func write(_ report: [UInt8]) throws {
        attempts += 1
        if unplugged { writesAfterUnplug += 1 }
        if failWrites { throw FIDOError("the test key takes no report") }
        writes.append(report)
        onWrite?(report)
    }

    func close() { closes += 1 }

    func unplug() {
        unplugged = true
        removed?()
    }
}

/// The Mac's keys for FIDOHostCore's `open`: the supported one with the
/// lowest ID, as HostFIDODevices.openFirst picks it.
final class Mac {
    struct Plugged { let identity: FIDODeviceIdentity; var refuses = false }
    var plugged: [Plugged] = []
    var opened: [Key] = []
    var calls = 0
    var refuse = false

    func plug(_ id: UInt64, supported: Bool = true, refuses: Bool = false) {
        plugged.append(Plugged(identity: FIDODeviceIdentity(registryID: id, name: "Key \(id)", isSupported: supported), refuses: refuses))
    }

    func unplug(_ id: UInt64) { plugged.removeAll { $0.identity.registryID == id } }

    func open(_ received: @escaping ([UInt8]) -> Void, _ removed: @escaping () -> Void) throws -> (FIDOReportDevice, FIDODeviceIdentity)? {
        calls += 1
        guard let chosen = FIDODevicePolicy.pick(plugged.map(\.identity)) else { return nil }
        if refuse || plugged.first(where: { $0.identity == chosen })?.refuses == true {
            throw FIDOError("macOS did not hand over the security key")
        }
        let key = Key(id: chosen.registryID)
        key.received = received
        key.removed = removed
        opened.append(key)
        return (key, chosen)
    }
}

let t0 = ContinuousClock.now
func at(_ seconds: Double) -> ContinuousClock.Instant { t0.advanced(by: .milliseconds(Int(seconds * 1000))) }

/// A core with a Mac, and what the VM read so far.
final class Host {
    let mac = Mac()
    var core: FIDOHostCore!
    var read: [FIDOFrame] = []
    var lastNonce: [UInt8] = []
    private var counter: UInt8 = 0

    init(keys: [UInt64] = [1]) {
        for id in keys { mac.plug(id) }
        core = FIDOHostCore(open: { [unowned self] r, g in try self.mac.open(r, g) }, nonce: { [unowned self] in
            self.counter &+= 1
            self.lastNonce = [UInt8](repeating: self.counter, count: 8)
            return self.lastNonce
        })
    }

    func send(_ frame: FIDOFrame, _ t: Double) throws { try core.receive(frame.bytes, at: at(t)) }

    /// What the VM reads now.
    @discardableResult
    func drain() -> [FIDOFrame] {
        let new = frames(core.output.bytes)
        core.consume(core.output.bytes.count)
        read += new
        return new
    }
}

// MARK: Which keys a VM may have

expect(supports(ctaphid), "a CTAPHID key: USB, page 0xF1D0 usage 1, 64-byte reports")
for (transport, page, usage, input, output) in [
    ("Bluetooth", 0xf1d0, 1, 64, 64), ("USB", 1, 1, 64, 64),
    ("USB", 0xf1d0, 6, 64, 64), ("USB", 0xf1d0, 1, 65, 64), ("USB", 0xf1d0, 1, 64, 32),
] {
    expect(!supports(ctaphid, transport: transport, page: page, usage: usage, input: input, output: output),
           "not a key: \(transport) page \(page) usage \(usage) \(input)/\(output) bytes")
}
do {
    var numbered = ctaphid
    numbered.insert(contentsOf: [0x85, 1], at: 7)
    var keyboard = ctaphid
    keyboard.replaceSubrange(0..<5, with: [0x05, 1, 0x09, 6])
    var short = ctaphid
    short[17] = 32
    let bad = [Data(), numbered, keyboard, short, ctaphid.dropLast(), ctaphid + ctaphid, ctaphid + Data([0xfe]),
               Data(repeating: 0, count: 4097)]
    expect(bad.allSatisfy { !FIDODevicePolicy.supportsDescriptor($0) },
           "other layouts are refused: empty, report IDs, a keyboard, short reports, cut, doubled, long items, over 4 KiB")
}
do {
    var cases = 0
    for input: UInt32 in [1, 2, 4, 8, 16, 32] {
        for output: UInt32 in [1, 2, 4, 8, 16, 32] {
            for width in [1, 2, 4] {
                for saved in [false, true] {
                    for nesting in [0, 1, 7] {
                        check(supports(descriptor(inputSize: input, outputSize: output, width: width,
                                                  savedGlobals: saved, nesting: nesting)),
                              "descriptor \(input)/\(output) width \(width) saved \(saved) nesting \(nesting)")
                        cases += 1
                    }
                }
            }
        }
    }
    expect(cases == 648, "the CTAPHID layout in every field width, with saved globals and nested collections (\(cases))")
}
do {
    var cases = 0
    for size: UInt32 in [1, 2, 4, 8, 16, 32] {
        let d = descriptor(inputSize: size)
        for transport in ["", "usb", "Bluetooth", "Bluetooth Low Energy", "NFC", "I2C"] {
            check(!supports(d, transport: transport), "transport \(transport)"); cases += 1
        }
        for page in [0, 1, 7, 0xff00, 0xf1cf, 0xf1d1] { check(!supports(d, page: page), "page \(page)"); cases += 1 }
        for usage in [0, 2, 6, 0x20, 0x21] { check(!supports(d, usage: usage), "usage \(usage)"); cases += 1 }
        for bytes in [-1, 0, 1, 32, 63, 65, 128, 4096] {
            check(!supports(d, input: bytes), "input \(bytes)")
            check(!supports(d, output: bytes), "output \(bytes)")
            cases += 2
        }
    }
    expect(cases == 198, "a good descriptor does not make a key of the wrong transport, usage or report size (\(cases))")
}
do {
    let good = descriptor()
    var bad: [Data] = (0..<good.count).map { Data(good.prefix($0)) }
    bad += [0, 1, 255].map { descriptor(reportID: UInt32($0)) }
    bad += [good + good, good + Data([0xfe]), Data([0xb4]) + good, descriptor(nesting: 8)]
    for field: UInt8 in [0x75, 0x95] {
        for value: UInt8 in [0, 33, 63, 65, 255] {
            var changed = Array(good)
            if let offset = changed.firstIndex(of: field) { changed[offset + 1] = value }
            bad.append(Data(changed))
        }
    }
    for usage: UInt8 in [0, 1, 0x21, 0xff] {
        var changed = Array(good)
        let offset = changed.indices.first { $0 + 1 < changed.count && changed[$0] == 0x09 && changed[$0 + 1] == 0x20 }!
        changed[offset + 1] = usage
        bad.append(Data(changed))
    }
    let keyboard = Data([0x05, 1, 0x09, 6, 0xa1, 1, 0x75, 8, 0x95, 1, 0x81, 2, 0xc0])
    bad += [keyboard + good, good + keyboard, good.dropLast() + Data([0x05, 1, 0x09, 6, 0x75, 8, 0x95, 1, 0x81, 2, 0xc0])]
    var extendedUsage = Array(good)
    extendedUsage.replaceSubrange(3..<5, with: [0x0b, 1, 0, 0xd0, 0xf1])
    bad.append(Data(extendedUsage))
    for (index, d) in bad.enumerated() {
        let ok = supports(d)
        check(!ok, "bad descriptor \(index)")
        check(FIDODevicePolicy.pick([FIDODeviceIdentity(registryID: UInt64(index + 1), name: "", isSupported: ok)]) == nil,
              "bad descriptor \(index) is never picked")
    }
    var atLimit = Array(good.dropLast())
    while atLimit.count + 3 <= 4096 { atLimit += [0x15, 0] }
    atLimit += [0xc0]
    let overLimit = Array(atLimit.dropLast()) + [0x15, 0, 0xc0]
    expect(atLimit.count == 4096 && supports(Data(atLimit)) && !supports(Data(overLimit)),
           "\(bad.count) broken or foreign descriptors refused; 4096 bytes taken, 4097 not")
}
do {
    var g = Generator(seed: seed)
    var cases = 0
    for _ in 0..<128 {
        var pool = (0..<(1 + g.int(6))).map { _ in
            FIDODeviceIdentity(registryID: g.next() | 1, name: ["", "same", "YubiKey"][g.int(3)], isSupported: g.chance(70))
        }
        let lowest = pool.filter(\.isSupported).map(\.registryID).min()
        for _ in 0..<4 {
            check(FIDODevicePolicy.pick(pool)?.registryID == lowest, "pick: the lowest supported ID in any order")
            pool.shuffle(using: &g)
            cases += 1
        }
    }
    expect(cases == 512, "a HELLO gets the supported key with the lowest registry ID, whatever order IOKit lists them in (\(cases))")
    expect(FIDODevicePolicy.pick([]) == nil &&
           FIDODevicePolicy.pick([FIDODeviceIdentity(registryID: 1, name: "", isSupported: false)]) == nil,
           "no supported key: none picked")
}
extension Generator: RandomNumberGenerator {}

// MARK: The wire (protocol 2)

do {
    let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appendingPathComponent("../../../../src/fido/tests/fido-wire-vectors.json").standardizedFileURL
    struct Vector: Decodable {
        let kind: Int
        let payload_hex: String
        let wire_hex: String
    }
    func hex(_ s: String) -> [UInt8] {
        let chars = Array(s)
        return stride(from: 0, to: chars.count, by: 2).map { UInt8(String(chars[$0...($0 + 1)]), radix: 16)! }
    }
    if let data = try? Data(contentsOf: url), let vectors = try? JSONDecoder().decode([Vector].self, from: data) {
        var ok = 0
        for v in vectors {
            let payload = hex(v.payload_hex), wire = hex(v.wire_hex)
            let frame: FIDOFrame = [1: .hello(payload), 2: .ready(payload), 3: .report(payload), 4: .ping, 5: .pong][v.kind] ?? .bye
            var reader = FIDOFrameReader()
            if frame.bytes == wire, (try? reader.feed(wire)) == [frame], (try? reader.finish()) != nil { ok += 1 }
        }
        expect(vectors.count == 13 && ok == 13, "the 13 wire vectors the guest's tests use: written and read the same (\(ok))")
    } else {
        expect(false, "src/fido/tests/fido-wire-vectors.json readable at \(url.path)")
    }
}
do {
    let all: [FIDOFrame] = [.hello(nonce16), .ready(nonce16), .report(report()), .ping, .pong, .bye]
    expect(FIDOFrame.hello(nonce16).bytes == [0x7e, 0x54, 0x4f, 0x46, 0x44, 2, 1, 0, 16] + nonce16 + [0x7f],
           "HELLO: 0x7e, TOFD, version 2, kind 1, 16 bytes, 0x7f")
    let bytes = all.flatMap(\.bytes)
    var ok = true
    for split in 0...bytes.count {
        var reader = FIDOFrameReader()
        let first = (try? reader.feed(Array(bytes[..<split]))) ?? []
        let second = (try? reader.feed(Array(bytes[split...]))) ?? []
        ok = ok && first + second == all && (try? reader.finish()) != nil
    }
    expect(ok, "every frame survives every split")
}
do {
    let headers: [[UInt8]] = [
        [0, 0x4f, 0x46, 0x44, 1, 1, 0, 0], [0x54, 0x4f, 0x46, 0x44, 2, 1, 0, 0],
        [0x54, 0x4f, 0x46, 0x44, 1, 7, 0, 0], [0x54, 0x4f, 0x46, 0x44, 1, 3, 255, 255],
        [0x54, 0x4f, 0x46, 0x44, 1, 3, 0, 63], [0x54, 0x4f, 0x46, 0x44, 1, 1, 0, 1],
        [0x54, 0x4f, 0x46, 0x44, 1, 1, 0, 16],
    ]
    expect(headers.allSatisfy { h in var r = FIDOFrameReader(); return throwsError { _ = try r.feed(FIDOFrame.record(h)) } },
           "bad headers (protocol 1, a kind 7, a wrong length) fail before their payload")
    var truncated = FIDOFrameReader()
    _ = try? truncated.feed([0x7e])
    expect(throwsError { try truncated.finish() }, "end of file inside a frame fails")
    let escapes: [[UInt8]] = [[0x7e, 0x7d, 0], [0x7e, 0x7d, 0x7f], [0x7e, 0x7f],
                              [0x7e, 0x54, 0x4f, 0x46, 0x44, 2, 1, 0, 16] + [UInt8](repeating: 1, count: 17)]
    expect(escapes.allSatisfy { b in var r = FIDOFrameReader(); return throwsError { _ = try r.feed(b) } },
           "bad escapes, an empty record and a long payload fail")
    var stale = FIDOFrameReader()
    let fresh = (try? stale.feed([0x44, 0x7f, 0x7d, 0x5e, 0xaa]))?.isEmpty == true
        && (try? stale.feed(FIDOFrame.hello(nonce16).bytes)) == [.hello(nonce16)]
    expect(fresh, "bytes before a frame's start are skipped")
}
do {
    var ok = true
    for offset in stride(from: 0, to: 256, by: 64) {
        let r = (offset..<(offset + 64)).map(UInt8.init)
        let wire = FIDOFrame.report(r).bytes
        for cut in 0...wire.count {
            var reader = FIDOFrameReader()
            let a = (try? reader.feed(Array(wire.prefix(cut)))) ?? [.bye]
            let b = (try? reader.feed(Array(wire.dropFirst(cut)))) ?? [.bye]
            ok = ok && a + b == [.report(r)]
        }
    }
    expect(ok, "0x7d..0x7f inside a report are data, in every split")
    let r = FIDOFrame.report((0..<64).map { [UInt8(0x7d), 0x7e, 0x7f][$0 % 3] }).bytes
    let greeting = FIDOFrame.hello(Array(nonce16.reversed())).bytes
    var restarts = true
    for cut in 1..<r.count {
        for split in 0...greeting.count {
            var reader = FIDOFrameReader()
            _ = try? reader.feed(Array(r.prefix(cut)))
            let a = (try? reader.feed(Array(greeting.prefix(split)))) ?? [.bye]
            let b = (try? reader.feed(Array(greeting.dropFirst(split)))) ?? [.bye]
            restarts = restarts && a + b == [.hello(Array(nonce16.reversed()))] && (try? reader.finish()) != nil
        }
    }
    expect(restarts, "a new HELLO ends any unfinished frame, escapes included, in every split")
}
do {
    var g = Generator(seed: seed)
    var splits = 0, chunks = 0, ok = true
    for index in 0..<64 {
        let all: [FIDOFrame] = [.hello(nonce16), .ready(nonce16), .ping] + (0..<(1 + index % 8)).map { _ in .report(g.report()) } + [.pong, .bye]
        let wire = all.flatMap(\.bytes)
        if index < 16 {
            for cut in 0...wire.count {
                var reader = FIDOFrameReader()
                let a = (try? reader.feed(Array(wire.prefix(cut)))) ?? []
                let b = (try? reader.feed(Array(wire.dropFirst(cut)))) ?? []
                ok = ok && a + b == all
                splits += 1
            }
        }
        for _ in 0..<8 {
            var reader = FIDOFrameReader()
            var got: [FIDOFrame] = []
            var offset = 0
            while offset < wire.count {
                let size = min(wire.count - offset, 1 + g.int(97))
                got += (try? reader.feed(Array(wire[offset..<(offset + size)]))) ?? []
                offset += size
            }
            ok = ok && got == all && (try? reader.finish()) != nil
            chunks += 1
        }
    }
    expect(ok && splits > 5_840 && chunks == 512, "seeded streams: every report through \(splits) splits and \(chunks) random chunkings")
}
do {
    var cases = 0, ok = true
    let hello: [UInt8] = [0x54, 0x4f, 0x46, 0x44, 2, 1, 0, 16]
    func refused(_ h: [UInt8]) -> Bool { var r = FIDOFrameReader(); return throwsError { _ = try r.feed(FIDOFrame.record(h)) } }
    for offset in 0..<5 {
        for value in UInt8.min...UInt8.max where value != hello[offset] {
            var h = hello; h[offset] = value
            ok = ok && refused(h); cases += 1
        }
    }
    for kind in UInt8.min...UInt8.max where !(1...6).contains(kind) {
        var h = hello; h[5] = kind
        ok = ok && refused(h); cases += 1
    }
    for kind: UInt8 in 1...6 {
        let size: UInt8 = kind <= 2 ? 16 : kind == 3 ? 64 : 0
        let header: [UInt8] = [0x54, 0x4f, 0x46, 0x44, 2, kind, 0, size]
        for value in UInt8.min...UInt8.max {
            if value != 0 { var h = header; h[6] = value; ok = ok && refused(h); cases += 1 }
            if value != size { var h = header; h[7] = value; ok = ok && refused(h); cases += 1 }
        }
    }
    expect(ok && cases == 4_585, "every one-byte change of a header fails before a payload arrives (\(cases))")
}
do {
    var g = Generator(seed: seed)
    let all: [FIDOFrame] = [.hello(nonce16), .ready(nonce16), .ping, .report(g.report()), .report(g.report()), .pong, .bye]
    let wire = all.flatMap(\.bytes)
    var complete = Set([0]), size = 0, ok = true
    for f in all { size += f.bytes.count; complete.insert(size) }
    for cut in 0...wire.count {
        var reader = FIDOFrameReader()
        _ = try? reader.feed(Array(wire.prefix(cut)))
        ok = ok && (complete.contains(cut) ? (try? reader.finish()) != nil : throwsError { try reader.finish() })
    }
    expect(ok, "end of file: fine after whole frames, a failure inside one")
    var reader = FIDOFrameReader()
    let atLimit = (0..<407).flatMap { _ in FIDOFrame.ping.bytes } + FIDOFrame.hello(nonce16).bytes
    expect(atLimit.count == 4096 && (try? reader.feed(atLimit))?.count == 408 && throwsError { _ = try reader.feed(atLimit + [0x54]) },
           "one read: 4096 bytes taken, 4097 refused")
}
do {
    var g = Generator(seed: seed)
    let frame = FIDOFrame.report(g.report())
    let original = frame.bytes + FIDOFrame.ping.bytes
    var ok = true
    for cut in 0...original.count {
        var output = FIDOOutputBuffer()
        try? output.append(frame); try? output.append(.ping)
        output.consume(cut)
        try? output.append(.pong)
        ok = ok && output.bytes == Array(original.dropFirst(cut)) + FIDOFrame.pong.bytes
    }
    var full = FIDOOutputBuffer()
    for _ in 0..<(FIDOOutputBuffer.limit / FIDOFrame.ping.bytes.count) { try? full.append(.ping) }
    let before = full.bytes
    for extra in [FIDOFrame.ready(nonce16), frame, .bye] {
        ok = ok && throwsError { try full.append(extra) } && full.bytes == before
    }
    full.consume(frame.bytes.count)
    ok = ok && (try? full.append(frame)) != nil && full.bytes == Array(before.dropFirst(frame.bytes.count)) + frame.bytes
    expect(ok && FIDOOutputBuffer.limit == 16384, "the VM's queue: first in first out over partial reads, at most 16 KiB, a frame that does not fit is refused whole")
}

// MARK: What a key is left with

do {
    let h = Host()
    try h.send(.hello(nonce16), 0)
    try h.send(.report(report()), 0.1)
    h.mac.opened[0].received?(report(command: 0xbb))
    try h.core.tick(at: at(0.1))
    try h.send(.bye, 0.2)
    let k = h.mac.opened[0]
    expect(k.closes == 1 && k.writes.map { $0[4] } == [0x90, 0x91, 0x86] && k.writes.allSatisfy { Array($0.prefix(4)) == [1, 2, 3, 4] }
           && k.writes.last.map { $0[6] == 8 && Array($0[7..<15]) == h.lastNonce } == true,
           "the VM's BYE with a CBOR request open: CANCEL, then INIT with a new nonce on its channel, then closed")
    expect(h.drain() == [.ready(nonce16), .report(report(command: 0xbb))], "the VM's own BYE gets no BYE back")
}
for unlocksFirst in [false, true] {
    let h = Host()
    try h.send(.hello(nonce16), 0)
    var lock = report(command: 0x84)
    lock[7] = 10
    try h.send(.report(lock), 0)
    h.mac.opened[0].received?(report(command: 0x84, size: 0))
    try h.core.tick(at: at(0))
    if unlocksFirst {
        try h.send(.report(report(command: 0x84, size: 0)), 0)
        h.mac.opened[0].received?(report(command: 0xbf, size: 1))
        try h.core.tick(at: at(0))
    }
    try h.send(.bye, 0)
    expect(h.mac.opened[0].writes.last == report(command: 0x84) && h.mac.opened[0].closes == 1,
           "a channel the VM locked is unlocked when the key goes back\(unlocksFirst ? ", also after its own unlock" : "")")
}
do {
    let h = Host()
    try h.send(.hello(nonce16), 0)
    for cid in UInt32(1)...20 {
        var lock = report(cid: cid, command: 0x84)
        lock[7] = 1
        try h.send(.report(lock), 0)
        h.mac.opened[0].received?(report(cid: cid, command: 0x84, size: 0))
        try h.core.tick(at: at(0))
    }
    try h.send(.bye, 0)
    let unlocks = h.mac.opened[0].writes.dropFirst(20).filter { $0[4] == 0x84 }
    expect(unlocks == (UInt32(5)...20).map { report(cid: $0, command: 0x84) } && !h.core.hasSession,
           "20 short locks: the last 16 are unlocked, the session was never ended for them")
}
do {
    let h = Host()
    try h.send(.hello(nonce16), 0)
    try h.send(.report(report()), 0)
    h.mac.opened[0].received?(report(size: 408))
    for index in 0..<6 {
        var c = report()
        c[4] = UInt8(index)
        h.mac.opened[0].received?(c)
    }
    try h.core.tick(at: at(0))
    _ = h.core.shutdown()
    expect(h.mac.opened[0].writes.count == 1 && h.mac.opened[0].closes == 1, "a whole answer in seven packets: nothing left to cancel")
}
do {
    var g = Generator(seed: seed)
    var cases = 0, ok = true
    for command: UInt8 in [0x90, 0x83, 0x81] {
        for size in [0, 1, 57, 58, 116, 117, 408, 7609] {
            let cid = UInt32(truncatingIfNeeded: g.next()) | 1
            for complete in (size > 57 ? [false, true] : [true]) {
                var p = FIDOPendingRequests()
                try p.sent(report(cid: cid, command: command))
                p.received(report(cid: cid ^ 0x8000_0000, command: 0xbf))
                p.received(report(cid: cid, command: 0xbb))
                p.received(report(cid: cid, command: 0x82))
                p.received(report(cid: cid, command: 0))
                p.received(report(cid: cid, command: command, size: size))
                let continuations = max(0, (size - 57 + 58) / 59)
                if continuations > 0 {
                    p.received(report(cid: cid, command: 1))
                    for sequence in 0..<(complete ? continuations : continuations - 1) {
                        p.received(report(cid: cid, command: UInt8(sequence)))
                    }
                }
                let left = p.cancellationReports(nonce: [UInt8](repeating: 7, count: 8)).map { $0[4] }
                let expected: [UInt8] = complete ? [] : command == 0x90 ? [0x91, 0x86] : [0x86]
                ok = ok && left == expected
                cases += 1
            }
        }
    }
    expect(ok && cases == 39, "answers of other channels, keepalives and wrong sequences do not finish a request; a whole answer does (\(cases))")
    var p = FIDOPendingRequests()
    for cid in UInt32(1)...16 { try p.sent(report(cid: cid)) }
    expect(throwsError { try p.sent(report(cid: 17)) } && (try? p.sent(report(cid: 3))) != nil,
           "at most 16 channels with open requests")
}

// MARK: The host's rules (FIDOHostCore)

do {
    for frame in [FIDOFrame.ping, .report(report()), .bye] {
        let h = Host()
        try h.send(frame, 0)
        expect(h.mac.calls == 0 && h.drain() == [],
               "\(frame == .ping ? "PING" : frame == .bye ? "BYE" : "REPORT") before HELLO: dropped, no key looked for")
    }
    for frame in [FIDOFrame.ready(nonce16), .pong] {
        let h = Host()
        expect(throwsError { try h.send(frame, 0) } && h.mac.calls == 0, "\(frame == .pong ? "PONG" : "READY") from the VM ends the channel, no key looked for")
    }
}
do {
    let h = Host(keys: [9, 4, 7])
    h.mac.plug(2, supported: false)
    try h.send(.hello(nonce16), 0)
    try h.send(.ping, 0.2)
    try h.send(.report(report()), 0.4)
    expect(h.mac.calls == 1 && h.mac.opened.map(\.id) == [4] && h.drain() == [.ready(nonce16), .pong]
           && h.mac.opened[0].writes == [report()], "HELLO: the supported key with the lowest ID, READY with the VM's nonce; PING, PONG; a REPORT goes to the key")
    try h.send(.hello(nonce16), 0.6)
    expect(h.mac.calls == 1 && h.mac.opened[0].closes == 1 && h.mac.opened[0].writes.map { $0[4] } == [0x90, 0x91, 0x86]
           && h.drain() == [.bye] && !h.core.hasSession,
           "a HELLO again within a second: the key goes back with its request cancelled, BYE, nothing taken")
    try h.send(.hello(Array(nonce16.reversed())), 1.1)
    expect(h.mac.calls == 2 && h.mac.opened.count == 2 && h.drain() == [.ready(Array(nonce16.reversed()))],
           "a second after the last HELLO it took: served again")
}
do {
    let h = Host(keys: [])
    try h.send(.hello(nonce16), 0)
    expect(h.mac.calls == 1 && h.drain() == [.bye] && !h.core.hasSession, "no key plugged in: BYE, the channel stays")
    h.mac.plug(3)
    try h.send(.hello(nonce16), 0.6)
    expect(h.mac.calls == 1 && h.drain() == [.bye], "asked again within a second after that: BYE, no search")
    try h.send(.hello(nonce16), 1.0)
    expect(h.mac.calls == 2 && h.drain() == [.ready(nonce16)], "a key plugged in later: the next HELLO takes it")
}
do {
    let h = Host()
    h.mac.refuse = true
    try h.send(.hello(nonce16), 0)
    h.mac.refuse = false
    expect(h.drain() == [.bye] && h.mac.opened.isEmpty, "macOS does not hand the key over: BYE")
    try h.send(.hello(nonce16), 1.2)
    expect(h.drain() == [.ready(nonce16)], "the channel stays for the next HELLO")
}
do {
    let h = Host(keys: [5, 8])
    try h.send(.hello(nonce16), 0)
    try h.send(.bye, 0.1)
    h.mac.unplug(5)
    try h.send(.hello(nonce16), 0.2)
    expect(h.mac.opened.map(\.id) == [5, 8] && h.drain() == [.ready(nonce16), .ready(nonce16)],
           "after the VM's own BYE a HELLO is served at once, and the keys are looked for again")
}
do {
    let h = Host()
    try h.send(.hello(nonce16), 0)
    try h.send(.report(report()), 0.1)
    let k = h.mac.opened[0]
    h.mac.unplug(1)
    k.unplug()
    try h.core.tick(at: at(0.2))
    expect(k.writes == [report()] && k.writesAfterUnplug == 0 && k.closes == 1 && h.drain() == [.ready(nonce16), .bye],
           "a key unplugged with a request open: closed, nothing written to it, BYE")
    try h.send(.report(report()), 0.3)
    try h.send(.ping, 0.3)
    expect(h.drain() == [] && k.writesAfterUnplug == 0, "a REPORT and a PING after that: dropped, no second BYE")
    h.mac.plug(6)
    try h.send(.hello(nonce16), 0.4)
    expect(h.drain() == [.bye], "the same second: BYE")
    try h.send(.hello(nonce16), 1.1)
    expect(h.mac.opened.last?.id == 6 && h.drain() == [.ready(nonce16)], "plugged in again: the next HELLO takes it")
    k.received?(report())
    try h.core.tick(at: at(1.2))
    expect(h.drain() == [], "a report of a key given back is dropped")
}
do {
    let h = Host()
    try h.send(.hello(nonce16), 0)
    try h.send(.report(report()), 0)
    h.mac.opened[0].unplug()
    let bye = h.core.shutdown()
    expect(h.mac.opened[0].writesAfterUnplug == 0 && h.mac.opened[0].closes == 1 && bye == nil,
           "the channel closes right after an unplug: nothing written to the key")
}
do {
    let h = Host()
    try h.send(.hello(nonce16), 0)
    try h.send(.report(report()), 1)
    try h.send(.ping, 5)
    try h.core.tick(at: at(14.9))
    let held = h.core.hasSession
    try h.core.tick(at: at(15))
    let k = h.mac.opened[0]
    expect(held && !h.core.hasSession && k.closes == 1 && k.writes.map { $0[4] } == [0x90, 0x91, 0x86]
           && h.drain() == [.ready(nonce16), .pong, .bye], "a PING keeps the lease 10 s; without one the key goes back, cancelled, and the VM hears BYE")
}
do {
    let h = Host()
    try h.send(.hello(nonce16), 0)
    try h.core.hostWillSleep()
    try h.core.hostWillSleep()
    try h.send(.ping, 0.1)
    try h.send(.report(report()), 0.1)
    expect(h.mac.opened[0].closes == 1 && h.mac.opened[0].writes.isEmpty && h.drain() == [.ready(nonce16), .bye],
           "the Mac going to sleep: the key goes back, BYE, once; the VM's late PING and REPORT get no second BYE")
}
for length in [0, 1, 63, 65] {
    let h = Host()
    try h.send(.hello(nonce16), 0)
    h.mac.opened[0].received?([UInt8](repeating: 0, count: length))
    try h.core.tick(at: at(0))
    expect(h.mac.opened[0].closes == 1 && h.drain() == [.ready(nonce16), .bye], "a \(length)-byte report from the key: it goes back, BYE, the channel stays")
}
do {
    let h = Host()
    try h.send(.hello(nonce16), 0)
    h.mac.opened[0].failWrites = true
    try h.send(.report(report()), 0)
    expect(h.mac.opened[0].closes == 1 && h.drain() == [.ready(nonce16), .bye], "the key takes no report: it goes back, BYE")
}
do {
    let h = Host()
    try h.send(.hello(nonce16), 0)
    for cid in UInt32(1)...17 { try h.send(.report(report(cid: cid)), 0) }
    expect(h.mac.opened[0].closes == 1 && h.mac.opened[0].writes.count == 16 + 32 && h.drain() == [.ready(nonce16), .bye],
           "a 17th open channel: the 16 are cancelled, the key goes back, BYE")
}
do {
    let h = Host()
    try h.send(.hello(nonce16), 0)
    for _ in 0..<300 { h.mac.opened[0].received?(report(command: 0xbb)) }
    expect(throwsError { try h.core.tick(at: at(0)) } && h.core.output.bytes.count <= FIDOOutputBuffer.limit, "a VM that reads nothing: the channel ends at 16 KiB")
    _ = h.core.shutdown()
    expect(h.mac.opened[0].closes == 1, "and the key goes back")
}
do {
    let h = Host()
    expect(h.core.shutdown() == nil && h.mac.calls == 0, "closing without a session: nothing sent")
    try h.send(.hello(nonce16), 0)
    h.drain()
    expect(h.core.shutdown() == FIDOFrame.bye.bytes && h.mac.opened[0].closes == 1, "closing with a session: BYE, the key back")
    let h2 = Host()
    try h2.send(.hello(nonce16), 0)
    expect(h2.core.shutdown() == nil && h2.mac.opened[0].closes == 1, "closing with output still queued: no BYE glued to it")
}
do {
    let r = [1, 2, 3, 4, 0x90, 0, 57] + [UInt8](repeating: 0xaa, count: 57)
    let wire = FIDOFrame.report(r).bytes
    var ok = true
    for cut in 1..<wire.count {
        let h = Host()
        try h.send(.hello(nonce16), 0)
        try h.core.receive(Array(wire.prefix(cut)), at: at(0.5))
        try h.send(.hello(nonce16), 2)
        ok = ok && h.mac.opened[0].writes.isEmpty && h.mac.opened[0].closes == 1 && h.mac.opened.count == 2 && h.core.hasSession
    }
    expect(ok, "a VM restarted mid-REPORT: the old report never reaches the key, a new session starts")
}

// MARK: The bridge on a real socket (NativeFIDOBridge)

final class Clock: @unchecked Sendable {
    private let lock = NSLock()
    private var offset = Duration.zero
    func now() -> ContinuousClock.Instant { lock.lock(); defer { lock.unlock() }; return t0.advanced(by: offset) }
    func advance(_ d: Duration) { lock.lock(); offset += d; lock.unlock() }
}

/// The VM's end of a socket pair, and the bridge on a thread of its own.
final class Wire {
    let vm: Int32
    let bridge: NativeFIDOBridge
    let clock: Clock
    let mac: Mac
    private var reader = FIDOFrameReader()
    private let done = DispatchSemaphore(value: 0)
    var error: Error?

    init(keys: [UInt64] = [1], echo: Bool = false) throws {
        var fds: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else { throw FIDOError("socketpair") }
        let mac = Mac(), clock = Clock()
        for id in keys { mac.plug(id) }
        vm = fds[0]
        self.mac = mac
        self.clock = clock
        bridge = try NativeFIDOBridge(descriptor: fds[1], now: { clock.now() }, open: { r, g in
            let opened = try mac.open(r, g)
            if echo, let key = mac.opened.last {
                // The key answers on the bridge's thread, as IOKit's run loop
                // calls back; a CTAPHID_LOCK with 0x7f seconds "unplugs" it.
                key.onWrite = { report in report[4] == 0x84 && report[7] == 0x7f ? key.unplug() : key.received?(report) }
            }
            return opened
        })
    }

    deinit { Darwin.close(vm) }

    func start() {
        let bridge = self.bridge
        Thread.detachNewThread { [self] in
            do { try bridge.run() } catch { self.error = error }
            done.signal()
        }
    }

    func send(_ frames: [FIDOFrame]) { send(bytes: frames.flatMap(\.bytes)) }

    func send(bytes: [UInt8]) {
        _ = bytes.withUnsafeBytes { Darwin.write(vm, $0.baseAddress, $0.count) }
    }

    /// Frames read until `count` came or `seconds` passed.
    func read(_ count: Int, seconds: Double = 3) -> [FIDOFrame] {
        var got: [FIDOFrame] = []
        let end = Date().addingTimeInterval(seconds)
        var buffer = [UInt8](repeating: 0, count: 4096)
        while got.count < count, Date() < end {
            var p = pollfd(fd: vm, events: Int16(POLLIN), revents: 0)
            guard Darwin.poll(&p, 1, 50) > 0 else { continue }
            let n = Darwin.read(vm, &buffer, buffer.count)
            if n <= 0 { break }
            got += (try? reader.feed(Array(buffer[0..<n]))) ?? []
        }
        return got
    }

    func ended(seconds: Double = 3) -> Bool { done.wait(timeout: .now() + seconds) == .success }
}

do {
    let w = try Wire()
    w.bridge.stop()
    w.start()
    expect(w.ended() && w.mac.calls == 0 && w.error == nil, "socket: stopped before a HELLO, no key looked for")
}
do {
    let w = try Wire(echo: true)
    w.start()
    let packet = report()
    w.send([.hello(nonce16), .report(packet)])
    let first = w.read(2)
    w.send([.ping])
    let pong = w.read(1)
    Darwin.shutdown(w.vm, SHUT_WR)
    let ended = w.ended()
    let last = w.read(1, seconds: 0.5)
    let key = w.mac.opened.first
    expect(first == [.ready(nonce16), .report(packet)] && pong == [.pong] && ended && w.error == nil && last == [.bye]
           && key?.writes == [packet] && key?.closes == 1,
           "socket: HELLO, READY, a report and its answer, PONG; QEMU closes: the key back, BYE")
}
do {
    let w = try Wire()
    w.start()
    w.send([.hello(nonce16)])
    let ready = w.read(1)
    w.bridge.hostWillSleep()
    let bye = w.read(1)
    w.clock.advance(.milliseconds(1100))
    w.send([.hello(nonce16)])
    let again = w.read(1)
    w.clock.advance(.seconds(11))
    let lease = w.read(1)
    w.bridge.stop()
    let ended = w.ended()
    expect(ready == [.ready(nonce16)] && bye == [.bye] && again == [.ready(nonce16)] && lease == [.bye] && ended
           && w.mac.opened.map(\.closes) == [1, 1] && w.error == nil,
           "socket: the Mac's sleep from another thread and a lapsed lease give the key back with BYE; stop() from another thread ends it")
}
do {
    let w = try Wire(echo: true)
    w.start()
    w.send([.hello(nonce16)])
    _ = w.read(1)
    var unplug = report(command: 0x84)
    unplug[7] = 0x7f
    w.send([.report(unplug)])
    let bye = w.read(1)
    w.mac.unplug(1)
    w.mac.plug(2)
    w.clock.advance(.milliseconds(1100))
    w.send([.hello(nonce16)])
    let again = w.read(1)
    w.send(bytes: FIDOFrame.record([0x54, 0x4f, 0x46, 0x44, 1, 1, 0, 0]))
    let ended = w.ended()
    let first = w.mac.opened.first
    expect(bye == [.bye] && first?.writesAfterUnplug == 0 && first?.closes == 1 && again == [.ready(nonce16)]
           && w.mac.opened.last?.id == 2, "socket: a key unplugged mid-session: BYE, the channel stays, the next key is taken")
    expect(ended && w.error != nil && w.mac.opened.last?.closes == 1, "socket: a broken frame ends the bridge, the key back")
}

// MARK: Random event orders against a model

func name(_ f: FIDOFrame) -> String {
    switch f {
    case .hello: "HELLO"
    case .ready: "READY"
    case .report(let r): String(format: "REPORT %02x", r[4])
    case .ping: "PING"
    case .pong: "PONG"
    case .bye: "BYE"
    }
}

/// The open requests of a key, written from CTAPHID's rules apart from
/// FIDOPendingRequests: a request (an initialization packet with a command)
/// opens its channel, CTAPHID_INIT forgets it, a reply's packets count its
/// bytes until all came, an ERROR ends it; at most 16 channels, the last 16
/// locks.
struct ModelRequests {
    struct Open { var command: UInt8; var total: Int?; var got = 0; var next: UInt8 = 0 }
    var open: [UInt32: Open] = [:]
    var locked: [UInt32] = []

    static func cid(_ r: [UInt8]) -> UInt32 { r.prefix(4).reduce(0) { $0 << 8 | UInt32($1) } }

    /// false: one channel too many.
    mutating func sent(_ r: [UInt8]) -> Bool {
        let command = r[4], cid = Self.cid(r)
        guard command >= 0x80 else { return true }
        if command == 0x86 { open[cid] = nil; return true }
        if cid == 0 || cid == .max || command == 0x91 { return true }
        if command == 0x84, r[5] == 0, r[6] == 1, r[7] > 0 { locked = Array((locked.filter { $0 != cid } + [cid]).suffix(16)) }
        if open[cid] == nil, open.count == 16 { return false }
        open[cid] = Open(command: command, total: nil)
        return true
    }

    mutating func received(_ r: [UInt8]) {
        let cid = Self.cid(r)
        guard var o = open[cid] else { return }
        if r[4] == 0xbb { return }
        if r[4] == 0xbf { open[cid] = nil; return }
        if r[4] >= 0x80 {
            guard r[4] == o.command else { return }
            let total = Int(r[5]) * 256 + Int(r[6])
            o = Open(command: o.command, total: total, got: min(57, total), next: 0)
        } else {
            guard let total = o.total, r[4] == o.next else { return }
            o.got = min(total, o.got + 59)
            o.next &+= 1
        }
        open[cid] = o.got >= (o.total ?? .max) ? nil : o
    }

    func cancellation(_ nonce: [UInt8]) -> [[UInt8]] {
        var out: [[UInt8]] = []
        for cid in locked {
            out.append(channelBytes(cid) + [0x84, 0, 1, 0] + [UInt8](repeating: 0, count: 56))
        }
        for cid in open.keys.sorted() {
            if open[cid]!.command == 0x90 {
                out.append(channelBytes(cid) + [0x91, 0, 0] + [UInt8](repeating: 0, count: 57))
            }
            let resync: [UInt8] = channelBytes(cid) + [0x86, 0, 8] + nonce
            out.append(resync + [UInt8](repeating: 0, count: 49))
        }
        return out
    }
}

enum Step: CustomStringConvertible {
    case hello([UInt8]), report([UInt8]), ping, bye, garbage, eof
    case tick, sleep, input([UInt8]), badInput(Int), flood(Int), staleInput, unplugActive, unplugIdle, plug, failWrites, drain

    var description: String {
        switch self {
        case .hello: "HELLO"
        case .report(let r): String(format: "REPORT %08x %02x", ModelRequests.cid(r), r[4])
        case .ping: "PING"
        case .bye: "BYE"
        case .garbage: "a protocol 1 frame"
        case .eof: "QEMU's socket closes"
        case .tick: "tick"
        case .sleep: "the Mac sleeps"
        case .input(let r): String(format: "key report %08x %02x", ModelRequests.cid(r), r[4])
        case .badInput(let n): "key report of \(n) bytes"
        case .flood(let n): "\(n) key reports at once"
        case .staleInput: "a key given back calls"
        case .unplugActive: "the VM's key unplugged"
        case .unplugIdle: "another key unplugged"
        case .plug: "a key plugged in"
        case .failWrites: "the VM's key fails"
        case .drain: "the VM reads"
        }
    }
}

// Each sequence: one Mac with 0-2 keys (some not CTAPHID, some macOS will
// not hand over), the VM and the keys doing things in a random order, the
// clock moving between them. A model written from the rules says what the
// VM reads and what each key gets; besides that, whatever the order: a key
// is only looked for for a HELLO, and not twice within a second unless the
// VM's own BYE ended the last session; at most one key is taken and each is
// closed once; an unplugged key gets nothing written; the VM never reads a
// REPORT or PONG outside a session; the queue stays within 16 KiB.
do {
    let sequences = 400, length = 160
    var steps = 0, sessions = 0, unplugs = 0, overflows = 0, tooSoon = 0, givenBack = 0, channelEnds = 0, searches = 0
    for sequence in 0..<sequences {
        var r = Generator(seed: seed &+ UInt64(sequence))
        let mac = Mac()
        for _ in 0..<r.int(3) { mac.plug(r.next() % 64 + 1, supported: r.chance(85), refuses: r.chance(5)) }
        var inHello = false
        var coreNonces: UInt8 = 0, modelNonces: UInt8 = 0
        func makeCore() -> FIDOHostCore {
            FIDOHostCore(open: { rcv, gone in
                check(inHello, "seq \(sequence): a key looked for outside a HELLO")
                return try mac.open(rcv, gone)
            }, nonce: {
                coreNonces &+= 1
                return [UInt8](repeating: coreNonces, count: 8)
            })
        }
        var core = makeCore()
        // The model.
        var key: Key?
        var lease = at(0)
        var lastHello: ContinuousClock.Instant?
        var endedByVM = true
        var requests = ModelRequests()
        // What the VM saw, and the searches as they happened.
        var vmSession = false
        var lastSearch: ContinuousClock.Instant?
        var lastSearchEndedByVM = false
        var now = at(0)
        let channels: [UInt32] = [1, 2, 3, 0x0102_0304, 0, .max] + (10..<28).map { UInt32($0) }
        func guestReport() -> [UInt8] {
            let cid = channels[r.int(r.chance(15) ? channels.count : 4)]
            var p = report(cid: cid, command: [0x90, 0x90, 0x90, 0x86, 0x84, 0x91, 0x83, 0x81, 0x10][r.int(9)], size: r.int(3))
            if p[4] == 0x84 { p[5] = 0; p[6] = 1; p[7] = UInt8(r.int(3)) }
            return p
        }
        func keyReport() -> [UInt8] {
            let open = requests.open
            let cid = open.isEmpty || r.chance(20) ? channels[r.int(4)] : open.keys.sorted()[r.int(open.count)]
            let pending = open[cid]
            let command: UInt8 = r.chance(15) ? 0xbb : r.chance(5) ? 0xbf
                : pending?.total != nil && r.chance(70) ? pending!.next : pending?.command ?? 0x90
            return report(cid: cid, command: command, size: [0, 1, 57, 58, 116, 117, 200][r.int(7)])
        }
        for _ in 0..<length {
            now = now.advanced(by: r.chance(4) ? .seconds(11) : r.chance(10) ? .milliseconds(1100) : .milliseconds(r.int(400)))
            let step: Step = switch r.int(100) {
            case 0..<14: .hello(r.bytes(16))
            case 14..<34: .report(guestReport())
            case 34..<42: .ping
            case 42..<48: .bye
            case 48..<49: .garbage
            case 49..<50: .eof
            case 50..<58: .tick
            case 58..<60: .sleep
            case 60..<74: .input(keyReport())
            case 74..<76: .badInput([0, 1, 63, 65][r.int(4)])
            case 76..<78: .flood(50 + r.int(300))
            case 78..<80: .staleInput
            case 80..<83: .unplugActive
            case 83..<85: .unplugIdle
            case 85..<88: .plug
            case 88..<89: .failWrites
            default: .drain
            }
            steps += 1
            let place = "seq \(sequence) step \(steps % length): \(step)"
            let keys = mac.opened
            let before = keys.map { ($0.writes.count, $0.closes) }
            let keyOpen = keys.contains { $0.closes == 0 }
            let calls = mac.calls
            let queued = core.output.bytes.count
            var size = queued
            var writes: [ObjectIdentifier: [[UInt8]]] = [:]
            var closed: Set<ObjectIdentifier> = []
            var out: [FIDOFrame] = []
            var overflow = false
            var searched = false
            var channelEnd = false

            /// The model queues a frame for the VM; false: past 16 KiB, the channel ends there.
            func send(_ f: FIDOFrame) -> Bool {
                guard size + f.bytes.count <= FIDOOutputBuffer.limit else { overflow = true; return false }
                out.append(f)
                size += f.bytes.count
                return true
            }
            func release(cancel: Bool) {
                guard let k = key else { return }
                closed.insert(ObjectIdentifier(k))
                if cancel {
                    modelNonces &+= 1
                    if !k.failWrites { writes[ObjectIdentifier(k), default: []] += requests.cancellation([UInt8](repeating: modelNonces, count: 8)) }
                }
                key = nil
                givenBack += 1
            }
            func end(cancel: Bool) {
                release(cancel: cancel)
                endedByVM = false
                _ = send(.bye)
            }
            func leaseCheck() { if key != nil, now >= lease { end(cancel: true) } }

            do {
                switch step {
                case .hello(let n):
                    if let last = lastHello, now < last.advanced(by: .seconds(1)), key != nil || !endedByVM {
                        release(cancel: true)
                        endedByVM = false
                        _ = send(.bye)
                        tooSoon += 1
                    } else {
                        release(cancel: true)
                        lastHello = now
                        searched = true
                        let chosen = FIDODevicePolicy.pick(mac.plugged.map(\.identity))
                        if let c = chosen, mac.plugged.first(where: { $0.identity == c })?.refuses == false {
                            requests = ModelRequests()
                            lease = now.advanced(by: .seconds(10))
                            _ = send(.ready(n))
                        } else {
                            endedByVM = false
                            _ = send(.bye)
                        }
                    }
                    vmSession = false
                    inHello = true
                    defer {
                        inHello = false
                        // The key taken now is the model's, also when READY did not fit.
                        if mac.opened.count > keys.count { key = mac.opened.last; sessions += 1 }
                    }
                    try core.receive(FIDOFrame.hello(n).bytes, at: now)
                case .report(let p):
                    if let k = key {
                        if !requests.sent(p) || k.failWrites {
                            end(cancel: true)
                        } else {
                            writes[ObjectIdentifier(k)] = [p]
                            lease = now.advanced(by: .seconds(10))
                        }
                    }
                    try core.receive(FIDOFrame.report(p).bytes, at: now)
                case .ping:
                    if key != nil, send(.pong) { lease = now.advanced(by: .seconds(10)) }
                    try core.receive(FIDOFrame.ping.bytes, at: now)
                case .bye:
                    if key != nil {
                        release(cancel: true)
                        endedByVM = true
                    }
                    vmSession = false
                    try core.receive(FIDOFrame.bye.bytes, at: now)
                case .garbage:
                    overflow = true
                    try core.receive(FIDOFrame.record([0x54, 0x4f, 0x46, 0x44, 1, 1, 0, 0]), at: now)
                case .eof:
                    channelEnd = true
                    try core.finish()
                case .tick:
                    leaseCheck()
                    try core.tick(at: now)
                case .sleep:
                    if key != nil { end(cancel: true) }
                    try core.hostWillSleep()
                case .input(let p):
                    guard let k = key else { continue }
                    requests.received(p)
                    if send(.report(p)) { leaseCheck() }
                    k.received?(p)
                    try core.tick(at: now)
                case .badInput(let n):
                    guard let k = key else { continue }
                    end(cancel: true)
                    k.received?([UInt8](repeating: 0, count: n))
                    try core.tick(at: now)
                case .flood(let n):
                    guard let k = key else { continue }
                    for _ in 0..<n {
                        let p = keyReport()
                        k.received?(p)
                        if !overflow {
                            requests.received(p)
                            _ = send(.report(p))
                        }
                    }
                    if !overflow { leaseCheck() }
                    try core.tick(at: now)
                case .staleInput:
                    guard let old = mac.opened.last(where: { $0.closes > 0 }) else { continue }
                    leaseCheck()
                    old.received?(report())
                    old.removed?()
                    try core.tick(at: now)
                case .unplugActive:
                    guard let k = key else { continue }
                    mac.unplug(k.id)
                    end(cancel: false)
                    unplugs += 1
                    k.unplug()
                    try core.tick(at: now)
                case .unplugIdle:
                    guard let p = mac.plugged.first(where: { $0.identity.registryID != key?.id }) else { continue }
                    mac.unplug(p.identity.registryID)
                case .plug:
                    mac.plug(r.next() % 64 + 1, supported: r.chance(85), refuses: r.chance(5))
                case .failWrites:
                    key?.failWrites = true
                case .drain:
                    core.consume(r.int(core.output.bytes.count + 1))
                }
                check(!overflow, "\(place): the channel should have ended")
            } catch {
                check(overflow, "\(place): the channel ended: \(error)")
                channelEnd = true
                if case .flood = step { overflows += 1 }
            }
            check(mac.calls - calls == (searched ? 1 : 0), "\(place): \(mac.calls - calls) searches, the model says \(searched ? 1 : 0)")
            if mac.calls > calls {
                if let last = lastSearch, now < last.advanced(by: .seconds(1)) {
                    check(lastSearchEndedByVM, "\(place): a second search within a second, the last session not ended by the VM")
                }
                lastSearch = now
                lastSearchEndedByVM = false
                searches += 1
            }
            if case .bye = step, keyOpen, !mac.opened.contains(where: { $0.closes == 0 }) {
                lastSearchEndedByVM = true
            }
            /// What the VM reads, in order: a REPORT or PONG only between
            /// READY and the end of that session.
            func watch(_ fresh: [FIDOFrame]) {
                for f in fresh {
                    switch f {
                    case .ready: vmSession = true
                    case .bye: vmSession = false
                    case .report, .pong: check(vmSession, "\(place): \(name(f)) outside a session")
                    default: check(false, "\(place): the Mac sent \(name(f))")
                    }
                }
            }
            if channelEnd {
                // QEMU's socket closed or broke: the key goes back, BYE only
                // when it fits alone.
                let had = key != nil
                check(core.hasSession == had, "\(place): session \(core.hasSession), the model says \(had)")
                let empty = core.output.bytes.isEmpty
                let fresh = frames(Array(core.output.bytes.dropFirst(queued)))
                check(fresh == out, "\(place): before the end the VM got \(fresh.map(name)), the model says \(out.map(name))")
                watch(fresh)
                if let k = key { release(cancel: !k.unplugged) }
                let bye = core.shutdown()
                check(bye == (had && empty ? FIDOFrame.bye.bytes : nil), "\(place): BYE at the close only with a session and nothing queued")
                core = makeCore()
                lastHello = nil
                endedByVM = true
                lastSearch = nil
                vmSession = false
                channelEnds += 1
            } else {
                var fresh = frames(Array(core.output.bytes.dropFirst(min(queued, core.output.bytes.count))))
                if case .drain = step { fresh = [] }
                check(fresh == out, "\(place): the VM got \(fresh.map(name)), the model says \(out.map(name))")
                watch(fresh)
                check(core.hasSession == (key != nil), "\(place): session \(core.hasSession), the model says \(key != nil)")
            }
            for (index, k) in mac.opened.enumerated() {
                let id = ObjectIdentifier(k)
                let (w0, c0) = index < before.count ? before[index] : (0, 0)
                let got = Array(k.writes.dropFirst(w0))
                check(k.closes <= 1, "\(place): key \(k.id) closed \(k.closes) times")
                check(k.writesAfterUnplug == 0, "\(place): key \(k.id) written to after it was unplugged")
                check((k.closes > c0) == closed.contains(id), "\(place): key \(k.id) closed \(k.closes > c0), the model says \(closed.contains(id))")
                check(got == (writes[id] ?? []),
                      "\(place): key \(k.id) got \(got.map { String(format: "%02x", $0[4]) }), the model says \((writes[id] ?? []).map { String(format: "%02x", $0[4]) })")
            }
            check(coreNonces == modelNonces, "\(place): \(coreNonces) cancellations, the model says \(modelNonces)")
            check(mac.opened.filter { $0.closes == 0 }.count <= 1, "\(place): more than one key taken")
            check(core.output.bytes.count <= FIDOOutputBuffer.limit, "\(place): the VM's queue over 16 KiB")
        }
        _ = core.shutdown()
        check(mac.opened.allSatisfy { $0.closes == 1 }, "seq \(sequence): a key not given back")
    }
    expect(failures == 0 && sessions > 1000 && unplugs > 100 && overflows > 10 && tooSoon > 100,
           "random event orders: \(sequences) sequences, \(steps) steps, \(searches) searches, \(sessions) sessions, \(givenBack) given back, \(unplugs) unplugged, \(tooSoon) HELLOs too soon, \(overflows) floods past 16 KiB, \(channelEnds) channel ends")
}

// MARK: Only FIDO's commands reach a key (FIDOCommandPolicy)

do {
    var passed: [UInt8] = [], ok = true
    for command in UInt8.min...UInt8.max {
        let r = report(cid: 0x0a0b_0c0d, command: command, size: 3)
        if let answer = FIDOCommandPolicy.refusal(r) {
            ok = ok && command & 0x80 != 0 && answer.count == 64 && Array(answer.prefix(8)) == [0x0a, 0x0b, 0x0c, 0x0d, 0xbf, 0, 1, 0x01]
                && answer.dropFirst(8).allSatisfy { $0 == 0 }
        } else if command & 0x80 != 0 {
            passed.append(command)
        }
    }
    expect(ok && passed == [0x81, 0x83, 0x84, 0x86, 0x88, 0x90, 0x91],
           "of the 128 commands only PING, MSG, LOCK, INIT, WINK, CBOR and CANCEL pass; the rest get ERR_INVALID_CMD on their channel")
    expect(FIDOCommandPolicy.refusal(report(command: 0x05)) == nil && FIDOCommandPolicy.refusal([0xc0]) == nil,
           "continuation packets pass (no command in them); a short report is not the policy's (the core refuses it)")
}
do {
    let h = Host()
    try h.send(.hello(nonce16), 0)
    h.drain()
    let vendor = report(cid: 0x1111_2222, command: 0xc0, size: 2)   // a maker's own command (YubiKey's settings)
    try h.send(.report(vendor), 9)
    try h.send(.report(report(cid: 0x1111_2222, command: 0x00)), 9.1)   // its continuation: harmless
    try h.send(.report(report(command: 0x90)), 9.2)
    let read = h.drain()
    let key = h.mac.opened[0]
    expect(key.writes.map { $0[4] } == [0x00, 0x90] && read == [.report(FIDOCommandPolicy.refusal(vendor)!)],
           "a maker's command in a session: the key never gets it, the VM reads ERR_INVALID_CMD; FIDO's commands go on")
    let l = Host()
    try l.send(.hello(nonce16), 0)
    try l.send(.report(vendor), 9)
    try l.core.tick(at: at(18.5))
    expect(l.core.hasSession && l.mac.opened[0].writes.isEmpty, "a refused command renews the lease like any report")
}

// MARK: Random bytes into every parser (seeded; nothing may crash or grow)

do {
    var g = Generator(seed: seed ^ 0xf022)
    var frameCount = 0, refusedStreams = 0, ok = true
    for round in 0..<3000 {
        var reader = FIDOFrameReader()
        // Mostly noise, sometimes with the frame markers and a real header mixed in.
        let header: [UInt8] = [0x7e, 0x54, 0x4f, 0x46, 0x44, 2, UInt8(1 + g.int(6)), 0, UInt8([0, 16, 64][g.int(3)])]
        var stream: [UInt8] = []
        while stream.count < 1 + g.int(600) {
            switch g.int(6) {
            case 0: stream += header
            case 1: stream.append([0x7d, 0x7e, 0x7f][g.int(3)])
            default: stream += g.bytes(1 + g.int(40))
            }
        }
        var offset = 0
        streamLoop: while offset < stream.count {
            let size = min(stream.count - offset, 1 + g.int(round % 2 == 0 ? 8 : 4096))
            do {
                for f in try reader.feed(Array(stream[offset..<(offset + size)])) {
                    frameCount += 1
                    switch f {
                    case .hello(let n), .ready(let n): ok = ok && n.count == 16
                    case .report(let r): ok = ok && r.count == 64
                    case .ping, .pong, .bye: break
                    }
                }
            } catch {
                refusedStreams += 1
                break streamLoop
            }
            offset += size
        }
        _ = try? reader.finish()
    }
    expect(ok && refusedStreams > 1000, "3000 random streams into the frame reader: no crash, only whole frames (\(frameCount)), \(refusedStreams) refused")
}
do {
    var g = Generator(seed: seed ^ 0xde5c)
    var accepted = 0, ok = true
    let valid = Array(ctaphid)
    for round in 0..<20000 {
        var d: [UInt8]
        if round % 2 == 0 {
            d = g.bytes(g.int(80))
        } else {
            d = valid
            for _ in 0..<(1 + g.int(4)) {
                switch g.int(3) {
                case 0: d[g.int(d.count)] = UInt8(truncatingIfNeeded: g.next() >> 40)
                case 1: d.insert(UInt8(truncatingIfNeeded: g.next() >> 40), at: g.int(d.count + 1))
                default: if d.count > 1 { d.remove(at: g.int(d.count)) }
                }
            }
        }
        if FIDODevicePolicy.supportsDescriptor(Data(d)) {
            accepted += 1
            // Whatever it accepts names FIDO's page and one application collection.
            ok = ok && d.contains(0xa1) && d.contains(0xc0) && d.contains(0xf1)
        }
    }
    expect(ok && FIDODevicePolicy.supportsDescriptor(ctaphid),
           "20000 random and mutated report descriptors: no crash; \(accepted) of the mutations still CTAPHID's layout")
}
do {
    var g = Generator(seed: seed ^ 0x9e9d)
    var ok = true, refused = 0
    for _ in 0..<500 {
        var p = FIDOPendingRequests()
        for _ in 0..<200 {
            var r = g.report()
            if g.chance(30) { r[0] = 0; r[1] = 0; r[2] = 0; r[3] = UInt8(g.int(20)) }   // few channels: requests pile up
            if g.chance(50) {
                if (try? p.sent(r)) == nil { refused += 1 }
            } else {
                p.received(r)
            }
        }
        let out = p.cancellationReports(nonce: [UInt8](repeating: 7, count: 8))
        ok = ok && out.count <= 16 + 2 * 16 && out.allSatisfy { $0.count == 64 && FIDOCommandPolicy.refusal($0) == nil }
    }
    expect(ok && refused > 0, "random reports both ways into the open-request list: at most 16 locks and 16 channels to clean up (\(refused) refused past 16)")
}
do {
    var g = Generator(seed: seed ^ 0x40c0)
    var ok = true, frames = 0
    for _ in 0..<300 {
        let h = Host(keys: [1])
        var now = 0.0
        for _ in 0..<80 {
            now += Double(g.int(1500)) / 1000
            let f: FIDOFrame
            switch g.int(10) {
            case 0: f = .hello(g.bytes(16))
            case 1: f = .ping
            case 2: f = .bye
            default:
                var r = g.report()
                if g.chance(50) { r[4] = r[4] | 0x80 }
                f = .report(r)
            }
            do {
                // Noise around the frame now and then; the channel may end.
                try h.core.receive((g.chance(10) ? g.bytes(g.int(9)) : []) + f.bytes, at: at(now))
                frames += 1
            } catch { break }
            try? h.core.tick(at: at(now))
            ok = ok && h.core.output.bytes.count <= FIDOOutputBuffer.limit
            if g.chance(60) { h.drain() }
        }
        _ = h.core.shutdown()
        for key in h.mac.opened {
            // What reached a key: FIDO's own commands and continuation packets only, and it was given back.
            ok = ok && key.closes == 1 && key.writes.allSatisfy { $0.count == 64 && FIDOCommandPolicy.refusal($0) == nil }
        }
    }
    expect(ok && frames > 10000, "random frames into the host's rules: \(frames) taken, no crash, nothing but FIDO's commands reached a key, every key given back")
}

if failures > 0 { print("\(failures) failed"); exit(1) }
print("all passed")
