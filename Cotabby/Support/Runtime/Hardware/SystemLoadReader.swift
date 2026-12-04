import Darwin
import Foundation

/// File overview:
/// Reads the whole Mac's memory and CPU counters from the kernel into one `SystemLoadSample`:
/// `host_statistics64(HOST_VM_INFO64)` for the page counts and the cumulative compression and
/// swap-out counters, `sysctl vm.swapusage` for the swap files, and
/// `host_statistics(HOST_CPU_LOAD_INFO)` for the CPU ticks.
///
/// Kept in `Support/` beside `SystemResourceSampler` and `GPUStatisticsReader`: it only answers
/// "what is true right now", and `SystemLoadMonitor` owns the cadence. The mapping from the kernel
/// structs to the sample is a separate pure function so the arithmetic is tested without a kernel.
///
/// Why aggregate CPU ticks and not `getloadavg`: the load average counts threads waiting on disk as
/// well as threads running, so on a Mac that is swapping it rises with the swapping (the overloaded
/// capture read 96 on 18 cores) and would double-count the memory signal. The idle share of the
/// summed tick counters says only whether the cores are saturated, and one `host_statistics` call
/// for the whole machine is cheaper than `host_processor_info`, which allocates a per-core array the
/// caller must `vm_deallocate`.
///
/// Every call here is a syscall that can take a moment on a Mac under memory pressure, so callers
/// run it off the main actor.
nonisolated enum SystemLoadReader {
    /// `mach_host_self()` hands out a send right to the host port each time it is called; taking
    /// one for the process lifetime (instead of one per sample, never released) keeps the port's
    /// reference count from growing every 15 seconds.
    private static let host: host_t = mach_host_self()

    /// One reading, or nil when the VM statistics or the page size cannot be read (the sample would
    /// be meaningless without them). Swap and CPU are optional parts: their absence leaves those
    /// signals out instead of failing the reading.
    static func read(at timestamp: Date = Date()) -> SystemLoadSample? {
        guard let vm = vmStatistics(), let pageSize = pageSize() else { return nil }
        var reading = sample(
            vm: vm,
            swap: swapUsage(),
            pageSize: pageSize,
            physicalMemory: ProcessInfo.processInfo.physicalMemory,
            timestamp: timestamp
        )
        reading.cpuTicks = cpuTicks()
        return reading
    }

    /// Pure mapping from the kernel's memory structs to the sample (the CPU ticks are added by
    /// `read`). Page counts are `natural_t` (32-bit) numbers of pages; they are widened before
    /// multiplying so a 128 GB Mac cannot overflow.
    static func sample(
        vm: vm_statistics64,
        swap: xsw_usage?,
        pageSize: UInt64,
        physicalMemory: UInt64,
        timestamp: Date
    ) -> SystemLoadSample {
        let free = UInt64(vm.free_count)
        let speculative = UInt64(vm.speculative_count)
        return SystemLoadSample(
            timestamp: timestamp,
            physicalMemoryBytes: physicalMemory,
            pageSizeBytes: pageSize,
            // `free_count` includes the speculative pages; `vm_stat` subtracts them the same way.
            freeBytes: (free > speculative ? free - speculative : 0) * pageSize,
            speculativeBytes: speculative * pageSize,
            purgeableBytes: UInt64(vm.purgeable_count) * pageSize,
            fileBackedBytes: UInt64(vm.external_page_count) * pageSize,
            compressorOccupiedBytes: UInt64(vm.compressor_page_count) * pageSize,
            swapUsedBytes: swap?.xsu_used ?? 0,
            swapTotalBytes: swap?.xsu_total ?? 0,
            cumulativeCompressions: vm.compressions,
            cumulativeSwapouts: vm.swapouts,
            cpuTicks: nil
        )
    }

    // MARK: - Kernel reads

    private static func vmStatistics() -> vm_statistics64? {
        var stats = vm_statistics64()
        // `HOST_VM_INFO64_COUNT` is a C macro Swift does not import: the struct's size in
        // `integer_t` units. The kernel writes at most `count` units, so passing exactly the
        // struct's capacity keeps it inside our storage.
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
        // `host_statistics64` takes the struct as an untyped `integer_t` array; the rebind hands it
        // our typed storage for the duration of the call only.
        let result = withUnsafeMutablePointer(to: &stats) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { rebound in
                host_statistics64(host, HOST_VM_INFO64, rebound, &count)
            }
        }
        return result == KERN_SUCCESS ? stats : nil
    }

    private static func cpuTicks() -> SystemLoadSample.CPUTicks? {
        var load = host_cpu_load_info()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info>.size / MemoryLayout<integer_t>.size)
        // Same rebind as above. The result is a fixed struct in our own memory: unlike
        // `host_processor_info`, nothing is allocated for us to `vm_deallocate`.
        let result = withUnsafeMutablePointer(to: &load) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { rebound in
                host_statistics(host, HOST_CPU_LOAD_INFO, rebound, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        // `cpu_ticks` is a C array imported as a tuple, indexed by CPU_STATE_USER (0), SYSTEM (1),
        // IDLE (2) and NICE (3). The counters are 32-bit and wrap; `SystemLoadMeasurement`
        // subtracts them with wrapping arithmetic, so the sums here wrap the same way.
        let ticks = load.cpu_ticks
        return SystemLoadSample.CPUTicks(busy: ticks.0 &+ ticks.1 &+ ticks.3, idle: ticks.2)
    }

    private static func swapUsage() -> xsw_usage? {
        var usage = xsw_usage()
        var size = MemoryLayout<xsw_usage>.size
        // `sysctlbyname` copies at most `size` bytes into our struct and reports the real size back;
        // a different size means a layout this code does not know, so the reading is dropped.
        guard sysctlbyname("vm.swapusage", &usage, &size, nil, 0) == 0,
              size == MemoryLayout<xsw_usage>.size else { return nil }
        return usage
    }

    private static func pageSize() -> UInt64? {
        // The page size the VM counters are in: 16 KB on Apple silicon. `host_page_size` answers
        // for this host the same way `vm_stat` does.
        var size: vm_size_t = 0
        guard host_page_size(host, &size) == KERN_SUCCESS, size > 0 else { return nil }
        return UInt64(size)
    }
}
