// Tests of sensors.swift, built and run by src/tests/mac-sensors.sh. With
// --live it prints what this Mac says, every 2 s until Ctrl-C.
import Foundation

let sensors = MacSensors()
func json(_ o: [String: Any]) -> String { String(decoding: try! JSONSerialization.data(withJSONObject: o, options: .sortedKeys), as: UTF8.self) }
if CommandLine.arguments.contains("--live") {
  while true { print(json(sensors.read())); fflush(stdout); sleep(2) }
}

var failed = false
func check(_ what: String, _ ok: Bool) {
  print(ok ? "ok   \(what)" : "FAIL \(what)")
  if !ok { failed = true }
}
// user, system, idle, nice
check("a quarter of the ticks busy", MacSensors.load([100, 100, 100, 0], [115, 110, 175, 0]) == 0.25)
check("the kernel's counters wrapped", MacSensors.load([UInt32.max - 4, 0, UInt32.max - 4, 0], [5, 0, 25, 0]) == 0.25)
check("no time between two reads", MacSensors.load([1, 2, 3, 4], [1, 2, 3, 4]) == nil)
check("the GPU's mean, without the sensors of a part that is off", MacSensors.temperature([0, 50, -12, 60, 200]) == 55)
check("a GPU that is off has no temperature, not 0", MacSensors.temperature([0, 0]) == nil)

// This Mac. A runner that is a VM has neither SMC nor GPU counters, and leaves them out.
let first = sensors.read()
print("     \(json(first))")
func number(_ group: String, _ key: String) -> Double? { ((first[group] as? [String: Any])?[key] as? NSNumber)?.doubleValue }
check("the processors' load", (0...100).contains(number("cpu", "load") ?? -1))
check("the memory in use fits the Mac", (1...(number("memory", "total") ?? 0)).contains(number("memory", "used") ?? -1))
check("the GPU's load is a share or missing", number("gpu", "load").map { (0...100).contains($0) } ?? true)
check("the GPU's temperature is real or missing", number("gpu", "celsius").map { (11..<130).contains($0) } ?? true)
check("each fan below its top speed", (first["fans"] as? [[String: NSNumber]] ?? []).allSatisfy { $0["rpm"]!.doubleValue <= $0["max"]!.doubleValue * 1.1 })
check("the same answer within a second", json(sensors.read()) == json(first))
exit(failed ? 1 : 0)
