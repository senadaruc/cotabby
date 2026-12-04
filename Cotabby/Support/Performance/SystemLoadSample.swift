import Foundation

/// File overview:
/// What the rest of the Mac is doing to memory and CPU, as plain values: one raw `SystemLoadSample`
/// per reading, the `SystemLoadMeasurement` derived from two consecutive samples, and the
/// `SystemLoadLevel` steps the performance tuner reacts to.
///
/// Why plain values: the kernel counters come from Mach and sysctl calls (`SystemLoadReader`), but
/// everything that decides something from them, the classification, the hysteresis, the model
/// fallback, is pure. Keeping the numbers in a value with no syscalls behind it lets the tests replay
/// the exact state measured on an overloaded Mac (`SystemLoadFixtures`) without needing one.
///
/// Why a rate needs two samples: the kernel only keeps cumulative counters (pages compressed and
/// swapped out since boot, CPU ticks since boot). A Mac that thrashed for an hour last week and a
/// Mac thrashing right now show the same totals; only the change between two readings says what is
/// happening now. So `SystemLoadMeasurement` takes the current sample and the previous one.

/// How hard the rest of the Mac is pushing, in the steps Cotabby reacts to. Ordered: a later case is
/// a heavier load, so `max` and `min` over readings pick the heavier or lighter step.
nonisolated enum SystemLoadLevel: Int, Comparable, CaseIterable, Sendable {
    /// Nothing to react to.
    case normal
    /// CPU saturated or memory getting tight: keep the model, hold back on extra work.
    case busy
    /// Memory is short: also run a smaller local model.
    case memoryShort
    /// Memory is full: unload the local models and use Apple Intelligence.
    case memorySevere

    static func < (lhs: SystemLoadLevel, rhs: SystemLoadLevel) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    /// The value written to the structured logs (`level`, `previous_level`).
    var logLabel: String {
        switch self {
        case .normal: return "normal"
        case .busy: return "busy"
        case .memoryShort: return "memory-short"
        case .memorySevere: return "memory-severe"
        }
    }
}

/// One reading of the machine-wide counters. Byte figures are already multiplied by the page size;
/// the cumulative counters stay in pages (and CPU ticks) because only their differences are used.
nonisolated struct SystemLoadSample: Equatable, Sendable {
    /// Cumulative CPU time since boot across every core, in scheduler ticks. `UInt32` because that
    /// is what the kernel keeps (`natural_t`), and it wraps: 18 cores at 100 ticks a second wrap
    /// it in about four weeks of uptime, so differences use wrapping subtraction.
    struct CPUTicks: Equatable, Sendable {
        /// User + system + nice ticks.
        var busy: UInt32
        var idle: UInt32
    }

    /// When the reading was taken. Rates divide by the time between two samples.
    var timestamp: Date
    var physicalMemoryBytes: UInt64
    var pageSizeBytes: UInt64
    /// Pages nobody uses, without the speculative ones (the kernel's `free_count` includes those;
    /// `vm_stat` subtracts them the same way).
    var freeBytes: UInt64
    /// Read-ahead file pages nobody asked for yet; the first to be reused.
    var speculativeBytes: UInt64
    /// Volatile purgeable memory (caches apps marked as disposable); dropped without swapping.
    var purgeableBytes: UInt64
    /// Pages backed by files (mapped code, the file cache). They can be dropped and read back
    /// instead of compressed, but part of them is hot code, so only a share counts as available.
    var fileBackedBytes: UInt64
    /// Physical memory the compressor occupies (its compressed pages), the "Compressed" figure in
    /// Activity Monitor.
    var compressorOccupiedBytes: UInt64
    var swapUsedBytes: UInt64
    var swapTotalBytes: UInt64
    /// Pages the compressor has compressed since boot.
    var cumulativeCompressions: UInt64
    /// Pages written to swap since boot.
    var cumulativeSwapouts: UInt64
    /// Nil when the CPU counters could not be read; the CPU signal is then left out.
    var cpuTicks: CPUTicks?
}

/// What one sample (and, for the rates, the one before it) says about the machine right now.
nonisolated struct SystemLoadMeasurement: Equatable, Sendable {
    /// Share of the file-backed pages counted as available. Conservative on purpose: some of them are
    /// the running apps' own code, which would only be read back in at once. Initial value, to be
    /// calibrated from real captures.
    static let fileBackedReclaimableShare = 0.5
    /// A rate measured over a longer gap than this (the Mac slept, sampling was paused) averages an
    /// unknown past into the present, so it is left out rather than trusted.
    static let maximumRateIntervalSeconds: TimeInterval = 120

    /// Memory that could be handed to a new allocation without compressing or swapping anything:
    /// free + speculative + purgeable + a share of file-backed pages.
    var availableBytes: UInt64
    /// Share of physical memory the compressor occupies (0-1).
    var compressorShare: Double
    /// Bytes compressed per second since the previous sample; nil without a usable previous one.
    var compressionBytesPerSecond: Double?
    /// Bytes written to swap per second since the previous sample; nil without a usable one.
    var swapoutBytesPerSecond: Double?
    /// Share of CPU time spent idle across all cores since the previous sample (0-1); nil without
    /// a usable previous sample or CPU counters.
    var cpuIdleShare: Double?
    /// Share of the swap files in use (0-1), for the logs only: after days of uptime it records the
    /// past, not the present, so no decision rests on it.
    var swapUsedShare: Double?

    init(
        availableBytes: UInt64,
        compressorShare: Double,
        compressionBytesPerSecond: Double?,
        swapoutBytesPerSecond: Double?,
        cpuIdleShare: Double?,
        swapUsedShare: Double? = nil
    ) {
        self.availableBytes = availableBytes
        self.compressorShare = compressorShare
        self.compressionBytesPerSecond = compressionBytesPerSecond
        self.swapoutBytesPerSecond = swapoutBytesPerSecond
        self.cpuIdleShare = cpuIdleShare
        self.swapUsedShare = swapUsedShare
    }

    /// Derives the measurement from `current`, with rates against `previous` when it is usable: in
    /// the past, not older than `maximumRateIntervalSeconds`, and with counters that did not go
    /// backwards (they only reset at boot, so a decrease means the previous sample is not
    /// comparable).
    init(current: SystemLoadSample, previous: SystemLoadSample?) {
        let fileBacked = Double(current.fileBackedBytes) * Self.fileBackedReclaimableShare
        availableBytes = current.freeBytes &+ current.speculativeBytes &+ current.purgeableBytes &+ UInt64(fileBacked)
        compressorShare = current.physicalMemoryBytes > 0
            ? Double(current.compressorOccupiedBytes) / Double(current.physicalMemoryBytes) : 0
        swapUsedShare = current.swapTotalBytes > 0
            ? Double(current.swapUsedBytes) / Double(current.swapTotalBytes) : nil

        guard let previous else {
            compressionBytesPerSecond = nil
            swapoutBytesPerSecond = nil
            cpuIdleShare = nil
            return
        }
        let elapsed = current.timestamp.timeIntervalSince(previous.timestamp)
        guard elapsed > 0, elapsed <= Self.maximumRateIntervalSeconds else {
            compressionBytesPerSecond = nil
            swapoutBytesPerSecond = nil
            cpuIdleShare = nil
            return
        }
        compressionBytesPerSecond = Self.rate(
            from: previous.cumulativeCompressions, to: current.cumulativeCompressions,
            pageSize: current.pageSizeBytes, seconds: elapsed
        )
        swapoutBytesPerSecond = Self.rate(
            from: previous.cumulativeSwapouts, to: current.cumulativeSwapouts,
            pageSize: current.pageSizeBytes, seconds: elapsed
        )
        if let now = current.cpuTicks, let before = previous.cpuTicks {
            // Wrapping subtraction: the 32-bit tick counters roll over on a long uptime, and the
            // difference across one wrap is still right modulo 2^32.
            let busy = Double(now.busy &- before.busy)
            let idle = Double(now.idle &- before.idle)
            cpuIdleShare = busy + idle > 0 ? idle / (busy + idle) : nil
        } else {
            cpuIdleShare = nil
        }
    }

    private static func rate(from before: UInt64, to now: UInt64, pageSize: UInt64, seconds: TimeInterval) -> Double? {
        guard now >= before else { return nil }
        return Double(now - before) * Double(pageSize) / seconds
    }
}
