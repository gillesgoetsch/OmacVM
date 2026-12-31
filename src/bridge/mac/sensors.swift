// The Mac's processors, GPU, power, memory and fans, which a VM cannot see:
// its own btop shows an idle machine while a page in it keeps the Mac's GPU
// busy and the fans loud. Reads only, needs no permission and no root, and
// runs only when someone asks (GET /sensors). Foundation and IOKit only, so a
// test builds it without the rest of the Bridge (src/tests/mac-sensors.sh).
import Foundation
import IOKit

/// AppleSMC's user client: the fans, the temperatures and the power of the Mac.
final class SMC {
  private struct Version { var major: UInt8 = 0, minor: UInt8 = 0, build: UInt8 = 0, reserved: UInt8 = 0, release: UInt16 = 0 }
  private struct Limits { var version: UInt16 = 0, length: UInt16 = 0, cpu: UInt32 = 0, gpu: UInt32 = 0, memory: UInt32 = 0 }
  private struct Info { var size: UInt32 = 0, type: UInt32 = 0, attributes: UInt8 = 0, pad: (UInt8, UInt8, UInt8) = (0, 0, 0) }
  /// The kernel's 80-byte SMCParamStruct.
  private struct Param {
    var key: UInt32 = 0, version = Version(), limits = Limits(), info = Info()
    var result: UInt8 = 0, status: UInt8 = 0, command: UInt8 = 0, index: UInt32 = 0
    var bytes: (UInt64, UInt64, UInt64, UInt64) = (0, 0, 0, 0)
  }
  private var connection: io_connect_t = 0

  init?() {
    let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
    guard service != 0 else { return nil }
    defer { IOObjectRelease(service) }
    guard MemoryLayout<Param>.stride == 80, IOServiceOpen(service, mach_task_self_, 0, &connection) == KERN_SUCCESS else { return nil }
  }
  deinit { IOServiceClose(connection) }

  static func code(_ name: String) -> UInt32 { name.utf8.reduce(0) { $0 << 8 | UInt32($1) } }

  private func call(_ command: UInt8, key: UInt32 = 0, index: UInt32 = 0, size: UInt32 = 0) -> Param? {
    var question = Param(), answer = Param(), length = MemoryLayout<Param>.stride
    question.key = key; question.command = command; question.index = index; question.info.size = size
    let status = IOConnectCallStructMethod(connection, 2, &question, length, &answer, &length)
    return status == KERN_SUCCESS && answer.result == 0 ? answer : nil
  }

  /// A key of one of the three types that the sensors here have; nil when this Mac has no such key.
  func value(_ key: UInt32) -> Double? {
    guard let info = call(9, key: key)?.info, let answer = call(5, key: key, size: info.size) else { return nil }
    return withUnsafeBytes(of: answer.bytes) { b in
      switch (info.type, info.size) {
      case (SMC.code("flt "), 4): return Double(b.loadUnaligned(as: Float32.self))
      case (SMC.code("ui8 "), 1): return Double(b[0])
      case (SMC.code("ui32"), 4): return Double(UInt32(bigEndian: b.loadUnaligned(as: UInt32.self)))
      default: return nil
      }
    }
  }
  func value(_ name: String) -> Double? { value(SMC.code(name)) }

  /// The keys that start with prefix. It asks for each key of the SMC, a few thousand.
  func keys(_ prefix: String) -> [UInt32] {
    let shift = UInt32(8 * (4 - prefix.utf8.count)), wanted = SMC.code(prefix)
    return (0..<UInt32(value("#KEY") ?? 0)).compactMap { i in call(8, index: i).flatMap { $0.key >> shift == wanted ? $0.key : nil } }
  }
}

/// macOS's private counters of the GPU: how long it was busy, and its energy.
/// Every function is looked up, so a macOS without them only leaves the two out.
final class GPUCounters {
  private typealias Copy = @convention(c) (CFString, CFString?, UInt64, UInt64, UInt64) -> Unmanaged<CFMutableDictionary>?
  private typealias Merge = @convention(c) (CFMutableDictionary, CFDictionary, CFTypeRef?) -> Void
  private typealias Subscribe = @convention(c) (UnsafeRawPointer?, CFMutableDictionary, UnsafeMutablePointer<Unmanaged<CFMutableDictionary>?>, UInt64, CFTypeRef?) -> UnsafeRawPointer?
  private typealias Sample = @convention(c) (UnsafeRawPointer, CFMutableDictionary, CFTypeRef?) -> Unmanaged<CFDictionary>?
  private typealias Delta = @convention(c) (CFDictionary, CFDictionary, CFTypeRef?) -> Unmanaged<CFDictionary>?
  private typealias Text = @convention(c) (CFDictionary) -> Unmanaged<CFString>?
  private typealias Integer = @convention(c) (CFDictionary, Int32) -> Int64
  private typealias Count = @convention(c) (CFDictionary) -> Int32
  private typealias StateName = @convention(c) (CFDictionary, Int32) -> Unmanaged<CFString>?

  private let sample: Sample, delta: Delta, name: Text, unit: Text, integer: Integer
  private let states: Count, stateName: StateName, residency: Integer
  private let subscription: UnsafeRawPointer, channels: CFMutableDictionary

  init?() {
    guard let library = dlopen("/usr/lib/libIOReport.dylib", RTLD_LAZY) else { return nil }
    func find<T>(_ symbol: String, _: T.Type) -> T? { dlsym(library, "IOReport" + symbol).map { unsafeBitCast($0, to: T.self) } }
    guard let copy = find("CopyChannelsInGroup", Copy.self), let merge = find("MergeChannels", Merge.self),
          let subscribe = find("CreateSubscription", Subscribe.self), let sample = find("CreateSamples", Sample.self),
          let delta = find("CreateSamplesDelta", Delta.self), let name = find("ChannelGetChannelName", Text.self),
          let unit = find("ChannelGetUnitLabel", Text.self), let integer = find("SimpleGetIntegerValue", Integer.self),
          let states = find("StateGetCount", Count.self), let stateName = find("StateGetNameForIndex", StateName.self),
          let residency = find("StateGetResidency", Integer.self),
          let channels = copy("GPU Stats" as CFString, "GPU Performance States" as CFString, 0, 0, 0)?.takeRetainedValue(),
          let energy = copy("Energy Model" as CFString, nil, 0, 0, 0)?.takeRetainedValue() else { return nil }
    merge(channels, energy, nil)
    var subscribed: Unmanaged<CFMutableDictionary>?
    guard let subscription = subscribe(nil, channels, &subscribed, 0, nil) else { return nil }
    subscribed?.release()
    self.sample = sample; self.delta = delta; self.name = name; self.unit = unit; self.integer = integer
    self.states = states; self.stateName = stateName; self.residency = residency
    self.subscription = subscription; self.channels = channels
  }

  func read() -> CFDictionary? { sample(subscription, channels, nil)?.takeRetainedValue() }

  /// The share of the time that the GPU was not idle, 0 to 1, and its energy in joules, between two reads.
  func between(_ from: CFDictionary, _ to: CFDictionary) -> (busy: Double?, joules: Double?) {
    guard let change = delta(from, to, nil)?.takeRetainedValue() as? [String: Any],
          let list = change["IOReportChannels"] as? [NSDictionary] else { return (nil, nil) }
    var busy: Double?, joules: Double?
    for channel in list {
      switch name(channel)?.takeUnretainedValue() as String? {
      case "GPUPH":
        var active = 0.0, all = 0.0
        for i in 0..<states(channel) {
          let time = Double(residency(channel, i))
          all += time
          if !["IDLE", "OFF", "DOWN"].contains(stateName(channel, i)?.takeUnretainedValue() as String? ?? "") { active += time }
        }
        if all > 0 { busy = active / all }
      case "GPU Energy":
        let scale = ["mJ": 1e-3, "uJ": 1e-6, "nJ": 1e-9][(unit(channel)?.takeUnretainedValue() as String? ?? "").trimmingCharacters(in: .whitespaces)]
        joules = scale.map { $0 * Double(integer(channel, 0)) }
      default: break
      }
    }
    return (busy, joules)
  }
}

/// What GET /sensors answers. A Mac without a sensor leaves its key out: a
/// MacBook Air has no "fans", and a GPU that macOS switched off no "celsius".
final class MacSensors {
  private struct Reading { let at: TimeInterval, ticks: [UInt32], gpu: CFDictionary? }
  private let lock = NSLock()
  private lazy var smc = SMC()
  private lazy var gpu = GPUCounters()
  private lazy var gpuTemperatures = smc?.keys("Tg") ?? []
  private var last: Reading?
  private var answer: [String: Any] = [:]

  /// The loads and the GPU's watts are the mean since the answer before, or
  /// over half a second when that is long ago (macOS adds to the energy about
  /// ten times a second). Two VMs, or one that asks without a pause, get the
  /// same answer for a second.
  func read() -> [String: Any] {
    lock.lock(); defer { lock.unlock() }
    let now = ProcessInfo.processInfo.systemUptime
    if let last, now - last.at < 1 { return answer }
    let from: Reading
    if let last, now - last.at <= 10 { from = last } else {
      from = reading()
      usleep(500_000)
    }
    let to = reading()
    last = to
    answer = describe(from, to)
    return answer
  }

  private func reading() -> Reading {
    Reading(at: ProcessInfo.processInfo.systemUptime, ticks: MacSensors.ticks(), gpu: gpu?.read())
  }

  private func describe(_ from: Reading, _ to: Reading) -> [String: Any] {
    var all: [String: Any] = [:]
    if let load = MacSensors.load(from.ticks, to.ticks) { all["cpu"] = ["load": MacSensors.round(load * 100, 0)] }
    var graphics: [String: Any] = [:]
    if let gpu, let a = from.gpu, let b = to.gpu {
      let (busy, joules) = gpu.between(a, b)
      if let busy { graphics["load"] = MacSensors.round(busy * 100, 0) }
      if let joules { graphics["watts"] = MacSensors.round(joules / (to.at - from.at), 2) }
    }
    if let celsius = MacSensors.temperature(gpuTemperatures.compactMap { smc?.value($0) }) { graphics["celsius"] = MacSensors.round(celsius, 0) }
    if !graphics.isEmpty { all["gpu"] = graphics }
    if let memory = MacSensors.memory() { all["memory"] = memory }
    if let watts = smc?.value("PSTR"), watts > 0 { all["watts"] = MacSensors.round(watts, 1) }
    let fans = (0..<Int(smc?.value("FNum") ?? 0)).compactMap { i -> [String: Any]? in
      guard let rpm = smc?.value("F\(i)Ac"), let max = smc?.value("F\(i)Mx"), max > 0 else { return nil }
      return ["rpm": MacSensors.round(rpm, 0), "max": MacSensors.round(max, 0)]
    }
    if !fans.isEmpty { all["fans"] = fans }
    return all
  }

  /// The mean of the GPU's sensors. One of a part that is switched off reads 0 or less.
  static func temperature(_ sensors: [Double]) -> Double? {
    let real = sensors.filter { $0 > 10 && $0 < 130 }
    return real.isEmpty ? nil : real.reduce(0, +) / Double(real.count)
  }

  /// The busy share of all cores between two reads of the kernel's counters (user, system, idle, nice), which wrap.
  static func load(_ from: [UInt32], _ to: [UInt32]) -> Double? {
    guard from.count == 4, to.count == 4 else { return nil }
    let ticks = zip(from, to).map { Double($1 &- $0) }, all = ticks.reduce(0, +)
    return all > 0 ? 1 - ticks[Int(CPU_STATE_IDLE)] / all : nil
  }

  private static func ticks() -> [UInt32] {
    var info = host_cpu_load_info(), count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info>.size / MemoryLayout<integer_t>.size)
    let status = withUnsafeMutablePointer(to: &info) {
      $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { host_statistics(host, HOST_CPU_LOAD_INFO, $0, &count) }
    }
    let t = info.cpu_ticks
    return status == KERN_SUCCESS ? [t.0, t.1, t.2, t.3] : []
  }

  /// Bytes, as Activity Monitor counts Memory Used: apps, wired and compressed.
  private static func memory() -> [String: Any]? {
    var info = vm_statistics64(), count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
    let status = withUnsafeMutablePointer(to: &info) {
      $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { host_statistics64(host, HOST_VM_INFO64, $0, &count) }
    }
    guard status == KERN_SUCCESS else { return nil }
    let pages = Int(info.internal_page_count) - Int(info.purgeable_count) + Int(info.wire_count) + Int(info.compressor_page_count)
    return ["used": max(0, pages) * Int(vm_kernel_page_size), "total": Int(ProcessInfo.processInfo.physicalMemory)]
  }

  private static let host = mach_host_self()   // one send right for the whole run
  private static func round(_ v: Double, _ digits: Int) -> NSDecimalNumber { NSDecimalNumber(string: String(format: "%.\(digits)f", v)) }
}
