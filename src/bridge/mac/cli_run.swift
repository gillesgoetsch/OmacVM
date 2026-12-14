// Running the omacvm CLI from the Bridge: a fixed argv, no shell, its own
// session, stdout and stderr apart. Only POSIX here, so
// tests/cli_run/main.swift runs it against a stand-in program.
import Foundation

/// posix_spawn with a fixed argv: stdin /dev/null, stdout to `out`, stderr to
/// `err` (nil: to `out` too), every other descriptor closed, its own session.
/// `app`: run it through OmacVM.app's executable (appRunner), which answers
/// for it.
func spawn(_ argv: [String], env: [String: String], out: Int32, err: Int32? = nil, app: String? = nil) -> pid_t? {
  let argv = app.map { [$0, "--control-run"] + argv } ?? argv
  var fa: posix_spawn_file_actions_t?
  var attr: posix_spawnattr_t?
  posix_spawn_file_actions_init(&fa); defer { posix_spawn_file_actions_destroy(&fa) }
  posix_spawnattr_init(&attr); defer { posix_spawnattr_destroy(&attr) }
  posix_spawn_file_actions_addopen(&fa, 0, "/dev/null", O_RDONLY, 0)
  posix_spawn_file_actions_adddup2(&fa, out, 1)
  posix_spawn_file_actions_adddup2(&fa, err ?? out, 2)
  var none = sigset_t(), all = sigset_t()
  sigemptyset(&none); sigfillset(&all)
  posix_spawnattr_setsigmask(&attr, &none)
  posix_spawnattr_setsigdefault(&attr, &all)
  posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF))
  // The CLI answers for itself, not as part of the Bridge app: otherwise
  // macOS counts its ssh to the VM as the Bridge reaching the local network
  // (Local Network privacy) and refuses it. Terminal does the same for its
  // shells. Missing on a macOS without it: spawned as before. Through the
  // app (`app`), the app answers for it (control_policy.swift appRunnerPath).
  if let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_spawnattrs_setdisclaim") {
    typealias Disclaim = @convention(c) (UnsafeMutablePointer<posix_spawnattr_t?>, Int32) -> Int32
    _ = unsafeBitCast(sym, to: Disclaim.self)(&attr, 1)
  }
  let cargv = argv.map { strdup($0) } + [nil]
  let cenv = env.map { strdup("\($0.key)=\($0.value)") } + [nil]
  defer { cargv.forEach { free($0) }; cenv.forEach { free($0) } }
  var pid = pid_t()
  return posix_spawn(&pid, argv[0], &fa, &attr, cargv, cenv) == 0 ? pid : nil
}

/// A finished run: its exit code (128 + the signal when one ended it), its
/// stdout (the answer, at most `CLIRun.outMax`) and its stderr (at most
/// `CLIRun.errMax`). The answer is judged by the exit code and stdout alone:
/// a warning on stderr (a file macOS kept from the run, #884) never breaks it.
struct CLIRun {
  static let outMax = 4 << 20
  static let errMax = 16 << 10
  let rc: Int32
  let out: Data
  let err: Data

  /// stderr's first line that has text, for the log (empty: none).
  var errLine: String {
    String(decoding: err, as: UTF8.self).split(whereSeparator: \.isNewline)
      .lazy.map { $0.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty } ?? ""
  }
}

/// A read-only run: stdout and stderr read side by side (a full stderr pipe
/// never stops the run), or nil after `timeout` (then killed with its
/// session) or when it could not start.
func runProgram(_ argv: [String], env: [String: String], timeout: Double, app: String? = nil) -> CLIRun? {
  var o: [Int32] = [0, 0], e: [Int32] = [0, 0]
  guard pipe(&o) == 0 else { return nil }
  guard pipe(&e) == 0 else { close(o[0]); close(o[1]); return nil }
  guard let pid = spawn(argv, env: env, out: o[1], err: e[1], app: app) else {
    for fd in o + e { close(fd) }
    return nil
  }
  close(o[1]); close(e[1])
  var out = Data(), err = Data(), buf = [UInt8](repeating: 0, count: 65536)
  let deadline = Date().addingTimeInterval(timeout)
  // poll skips a negative descriptor: one that reached its end.
  var fds = [pollfd(fd: o[0], events: Int16(POLLIN), revents: 0), pollfd(fd: e[0], events: Int16(POLLIN), revents: 0)]
  var timedOut = false, stop = false
  reading: while fds[0].fd >= 0 || fds[1].fd >= 0 {
    let left = Int32(max(0, deadline.timeIntervalSinceNow) * 1000)
    if left == 0 { timedOut = true; break }
    let ready = poll(&fds, 2, left)
    if ready < 0 && errno == EINTR { continue }
    if ready <= 0 { timedOut = ready == 0; stop = true; break }
    for i in 0..<2 where fds[i].fd >= 0 && fds[i].revents != 0 {
      let n = read(fds[i].fd, &buf, buf.count)
      if n < 0 && errno == EINTR { continue }
      if n <= 0 { close(fds[i].fd); fds[i].fd = -1; continue }
      if i == 0 {
        out.append(contentsOf: buf[0..<n])
        if out.count >= CLIRun.outMax { stop = true; break reading }   // too much: no answer
      } else if err.count < CLIRun.errMax {
        err.append(contentsOf: buf[0..<min(n, CLIRun.errMax - err.count)])
      }
    }
  }
  if stop || timedOut || Date() >= deadline { kill(-pid, SIGKILL) }
  for f in fds where f.fd >= 0 { close(f.fd) }
  var status: Int32 = 0
  while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
  guard !timedOut, Date() < deadline else { return nil }
  let signal = status & 0x7f
  return CLIRun(rc: signal == 0 ? (status >> 8) & 0xff : 128 + signal, out: out, err: err)
}
