import Darwin

/// What macOS says about QEMU's memory and its own compressor, for the VM's
/// give-back (MemoryGiveBack, ADR 0059). Read in GPUMemoryWatch's 5 s look
/// only; both are plain calls for the app's own child, no privileges.
enum HostMemory {
    /// QEMU's footprint (what Activity Monitor shows), its resident size
    /// (bytes), its CPU time (all threads, nanoseconds) and what macOS has
    /// compressed of it (bytes); nil once it has ended.
    static func process(_ pid: pid_t) -> (footprint: UInt64, resident: UInt64, cpu: UInt64, compressed: UInt64)? {
        var info = rusage_info_v4()
        let r = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
        }
        guard r == 0 else { return nil }
        // The CPU times are Mach absolute time units (on Apple silicon not nanoseconds).
        let ns = (info.ri_user_time &+ info.ri_system_time) &* UInt64(timebase.numer) / UInt64(max(timebase.denom, 1))
        return (info.ri_phys_footprint, info.ri_resident_size, ns, compressed(of: pid))
    }

    /// What macOS holds compressed of a process of this user, without its
    /// graphics; the most there can be when macOS does not say.
    private static func compressed(of pid: pid_t) -> UInt64 {
        var task = mach_port_name_t()
        guard task_name_for_pid(mach_task_self_, pid, &task) == KERN_SUCCESS else { return .max }
        defer { mach_port_deallocate(mach_task_self_, task) }
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.stride / MemoryLayout<integer_t>.stride)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(task, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return kr == KERN_SUCCESS ? info.compressed : .max
    }

    private static let timebase: mach_timebase_info_data_t = {
        var t = mach_timebase_info_data_t()
        mach_timebase_info(&t)
        return t
    }()

    /// macOS's memory pressure (kern.memorystatus_vm_pressure_level): 1 normal,
    /// 2 warn, 4 critical; 0 when it cannot be read.
    static func pressure() -> Int32 {
        var level: Int32 = 0
        var size = MemoryLayout<Int32>.size
        return sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0) == 0 ? level : 0
    }

    private static let host = mach_host_self()

    /// What macOS has compressed since it started (every process), bytes.
    static func compressed() -> UInt64? {
        var s = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.stride / MemoryLayout<integer_t>.stride)
        let kr = withUnsafeMutablePointer(to: &s) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { host_statistics64(host, HOST_VM_INFO64, $0, &count) }
        }
        guard kr == KERN_SUCCESS else { return nil }
        return s.compressions &* UInt64(vm_kernel_page_size)
    }
}
