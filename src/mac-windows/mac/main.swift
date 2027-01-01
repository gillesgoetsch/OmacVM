// omacvm-mac-window UDID: shows a simulator of this Mac in a window of the VM. The VM
// starts it over ssh (serve) and talks to it on stdin and stdout.
//
// Exit status: 0 the person closed the window, 1 there is nothing to show and a note
// says why, 2 the connection is gone.
import Foundation
import IOKit.pwr_mgt

func now() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }

/// Runs a tool of the Mac and returns what it prints. What it complains about goes to
/// the VM's journal.
@discardableResult
func run(_ command: String, _ arguments: String..., setting: [String: String] = [:], input: Data = Data()) throws -> Data {
    let run = Process(), into = Pipe(), out = Pipe()
    run.executableURL = URL(fileURLWithPath: command)
    run.arguments = arguments
    run.environment = ProcessInfo.processInfo.environment.merging(setting) { $1 }
    (run.standardInput, run.standardOutput) = (into, out)
    try run.run()
    try into.fileHandleForWriting.write(contentsOf: input)
    try into.fileHandleForWriting.close()
    let data = out.fileHandleForReading.readDataToEndOfFile()
    run.waitUntilExit()
    guard run.terminationStatus == 0 else { throw WireError("\(arguments.prefix(2).joined(separator: " ")) failed on the Mac") }
    return data
}

/// Returns true once the person closed the window, and false when the connection is gone.
func stream(_ simulator: Simulator, over wire: Wire) throws -> Bool {
    let input = simulator.input, streamer = Streamer(simulator, wire)
    var turn = simulator.turn
    var used: UInt64 = 0, awake = IOPMAssertionID(0)

    /// Says what the window shows, also when the device turned.
    func greet() {
        input.turn(to: turn)
        streamer.turn(to: turn)
        let (width, height) = turn % 2 == 0 ? (simulator.size.width, simulator.size.height) : (simulator.size.height, simulator.size.width)
        wire.send(.hello, Data(of: UInt32(width)), Data(of: UInt32(height)), Data(of: Float32(simulator.scale)))
    }
    greet()
    simulator.start(changed: streamer.changed)

    return try wire.readAll { type, fields in
        switch type {
        case .size:
            let (width, height) = (Int(try fields.next(UInt32.self)), Int(try fields.next(UInt32.self)))
            guard (64...8192).contains(width), (64...8192).contains(height) else { throw WireError("no window is \(width)x\(height)") }
            streamer.resize(width: width, height: height)
        case .ack: streamer.acknowledge(try fields.next())
        case .touch:
            input.touch(x: try fields.next(in: 0...1), y: try fields.next(in: 0...1), phase: try fields.next(), fingers: try fields.next())
        case .scroll:
            input.scroll(x: try fields.next(in: 0...1), y: try fields.next(in: 0...1), dx: try fields.next(in: -1...1), dy: try fields.next(in: -1...1),
                         kind: try fields.next())
        case .key:
            let (usage, modifiers, down) = (try fields.next(UInt32.self), try fields.next(UInt8.self), try fields.next(UInt8.self) != 0)
            input.key(usage: usage, modifiers: modifiers, down: down)
            // Cmd+C and Cmd+X: the app takes a moment to copy.
            if down, modifiers == 8, usage == 0x06 || usage == 0x1B {
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) {
                    if let text = simulator.clipboard(), !text.isEmpty { wire.send(.clipboard, text) }
                }
            }
        case .clipboard: input.after { [data = fields.data] in simulator.copy(data) }
        case .ping: wire.send(.pong)
        case .action:
            switch String(decoding: fields.data, as: UTF8.self) {
            case "close": return false
            case "left", "right":
                turn = (turn + (fields.data.first == UInt8(ascii: "l") ? 3 : 1)) % 4
                simulator.turn(to: turn)
                greet()
            case let button: input.press(button)
            }
        }
        // Keeps the Mac from falling asleep while somebody uses it from the VM.
        if type != .ping, type != .ack, used == 0 || now() - used > 30 * NSEC_PER_SEC {
            used = now()
            IOPMAssertionDeclareUserActivity("omacvm mac-windows" as CFString, kIOPMUserActiveRemote, &awake)
        }
        return true
    }
}

guard CommandLine.arguments.count == 2 else { end("usage: omacvm-mac-window UDID") }
do {
    let wire = Wire()
    exit(try stream(Simulator(CommandLine.arguments[1]), over: wire) ? 0 : 2)
} catch { end("\(error)") }
