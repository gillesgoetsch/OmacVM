// The Bridge's CLI runs (cli_run.swift) against stand-in programs: the answer
// is stdout alone, judged with the exit code; stderr is apart (#884: macOS
// kept a run from a VMware Fusion .vmx in ~/Documents, sed's error went into
// the JSON and the Bridge dropped every VM). Run by tests/run.sh.
import Foundation

var failed = 0
func expect(_ ok: Bool, _ what: String) {
  print((ok ? "ok   " : "FAIL ") + what)
  if !ok { failed += 1 }
}

let dir = FileManager.default.temporaryDirectory.appendingPathComponent("omacvm-cli-run-\(getpid())").path
try! FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(atPath: dir) }

/// A stand-in program: a bash script in its own file.
func program(_ name: String, _ body: String) -> String {
  let path = dir + "/" + name
  try! ("#!/bin/bash\n" + body + "\n").write(toFile: path, atomically: true, encoding: .utf8)
  chmod(path, 0o755)
  return path
}
let env = ["PATH": "/usr/bin:/bin", "HOME": dir]
let json = #"{"omacvm": "3.8.0", "vms": [{"name": "Omarchy", "type": "app", "state": "running"}]}"#
func vms(_ r: CLIRun?) -> Int? {
  guard let r, let o = (try? JSONSerialization.jsonObject(with: r.out)) as? [String: Any],
        let l = o["vms"] as? [[String: Any]] else { return nil }
  return l.count
}

// #884: the JSON on stdout, sed's warning on stderr, exit 0.
let warn = "sed: /Users/x/Documents/Virtual Machines.localized/U.vmwarevm/U.vmx: Operation not permitted"
var r = runProgram([program("warns", "echo '\(warn)' >&2\necho '\(json)'")], env: env, timeout: 10)
expect(r?.rc == 0 && vms(r) == 1, "a warning on stderr: exit 0 and the list from stdout")
expect(r?.errLine == warn, "... stderr apart, its first line for the log")
expect(r.map { !String(decoding: $0.out, as: UTF8.self).contains("sed:") } == true, "... none of it in stdout")

// Exit code and JSON together: an error's JSON is not a list.
r = runProgram([program("refuses", "echo '{\"error\": \"route-retired\"}'\nexit 3")], env: env, timeout: 10)
expect(r?.rc == 3 && vms(r) == nil, "exit 3 with its JSON: the code as it is, no list")

// A lot on stderr before the answer: read side by side, never stuck on a full pipe.
r = runProgram([program("chatty", "head -c 300000 /dev/zero | tr '\\0' x >&2\necho >&2\necho second >&2\necho '\(json)'")],
               env: env, timeout: 10)
expect(r?.rc == 0 && vms(r) == 1, "300 KB on stderr first: the list all the same")
expect(r.map { $0.err.count == CLIRun.errMax } == true, "... stderr kept to \(CLIRun.errMax) bytes")
expect(r.map { $0.errLine.count == CLIRun.errMax } == true, "... its first line is that text")

// stdin is /dev/null: a read ends at once.
r = runProgram([program("reads", "cat\necho '\(json)'")], env: env, timeout: 10)
expect(r?.rc == 0 && vms(r) == 1, "stdin is empty: a read does not wait")

// Ended by a signal: 128 + the signal, never 0.
r = runProgram([program("killed", "echo '\(json)'\nkill -TERM $$\nsleep 5")], env: env, timeout: 10)
expect(r?.rc == 128 + SIGTERM, "ended by SIGTERM: exit \(128 + SIGTERM), not 0 (got \(r.map { String($0.rc) } ?? "nil"))")

// Too slow: nil, and the run and its children are gone.
let pidFile = dir + "/child.pid"
let t0 = Date()
r = runProgram([program("slow", "sleep 30 &\necho $! > '\(pidFile)'\nwait")], env: env, timeout: 1)
let took = Date().timeIntervalSince(t0)
expect(r == nil && took < 5, "past its time: nil after about 1 s (\(String(format: "%.1f", took)) s)")
usleep(200_000)
let child = Int32((try? String(contentsOfFile: pidFile, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "") ?? 0
expect(child > 0 && kill(child, 0) != 0, "... its child killed with it (its own session)")

// No program: nil.
expect(runProgram([dir + "/missing"], env: env, timeout: 5) == nil, "a program that is not there: nil")

if failed > 0 { print("cli-run: \(failed) failed"); exit(1) }
print("cli-run: all ok")
