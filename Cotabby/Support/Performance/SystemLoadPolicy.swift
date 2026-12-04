import Foundation

/// File overview:
/// Turns measurements of the whole Mac into the load level Cotabby acts on, in two pure steps:
/// `SystemLoadPolicy.classify` reads one measurement, and `SystemLoadTracker` turns the stream of
/// those readings into a level that steps down promptly on sustained evidence and steps back up
/// only after minutes of calm.
///
/// Why measured and not asked: macOS's own memory-pressure signal (the `DispatchSource` event and
/// `kern.memorystatus_vm_pressure_level`) read NORMAL on a Mac with 359 MB unused, 39% of RAM in
/// the compressor and 2,700 pages compressed a second. The kernel calls that normal because it can
/// still compress; the user calls it slow. So the policy reads what the kernel is doing, not what it
/// reports.
///
/// Which signals, and why:
/// - The compression and swap-out RATES say memory is being fought over now. They are the main
///   evidence for the memory steps.
/// - The compressor's share of RAM says how much room is left to fight with. A big compressor that
///   has stopped growing is history (it shrinks only as pages are touched again), so on its own it
///   only counts as busy.
/// - Available memory (free, speculative, purgeable, half the file cache) against what the selected
///   model still needs to load says whether loading it now would push the Mac into compressing. It
///   gates stepping back up to a bigger model, so a model is not reloaded into a Mac that cannot
///   hold it.
/// - Swap USED is deliberately not a signal: after days of uptime it records the past.
/// - CPU idle share says the cores are saturated. CPU only ever makes the Mac busy: a slower
///   suggestion is the cost, and swapping models would not give the cores back.
///
/// Every threshold below is an initial value, set from one overloaded capture and one healthy one,
/// to be calibrated from real captures (`stage == "system-load"` in the structured logs records the
/// measurement behind each change).
nonisolated enum SystemLoadPolicy {
    struct Classification: Equatable, Sendable {
        var level: SystemLoadLevel
        /// Which signal decided, with its numbers, for the logs.
        var reason: String
    }

    private static let mebibyte = 1_048_576.0

    // MARK: Memory full

    /// With this share of RAM already compressed, there is little left to compress into.
    static let severeCompressorShare = 0.30
    /// Compression at this rate with that compressor means the Mac is thrashing now (about 1,500
    /// 16 KB pages a second; the overloaded capture compressed 2,700).
    static let severeCompressionBytesPerSecond = 24 * mebibyte
    /// Swapping out at this rate is thrashing whatever the compressor holds.
    static let severeSwapoutBytesPerSecond = 24 * mebibyte

    // MARK: Memory short

    /// The compressor share above which steady compression, or a model that does not fit in what is
    /// available, makes memory short.
    static let shortCompressorShare = 0.20
    /// Steady compression rate that, with that compressor, makes memory short (about 500 pages/s).
    static let shortCompressionBytesPerSecond = 8 * mebibyte
    /// Any sustained swapping at this rate makes memory short.
    static let shortSwapoutBytesPerSecond = 4 * mebibyte

    // MARK: Busy

    /// A quarter of RAM compressed: memory is getting tight even if nothing is moving right now.
    static let busyCompressorShare = 0.25
    /// Compression at this rate (about 128 pages/s) is the start of memory pressure.
    static let busyCompressionBytesPerSecond = 2 * mebibyte
    /// Less than this available means the next allocation anywhere will compress something.
    static let busyAvailableBytes: UInt64 = 1 << 30
    /// Below this idle share across all cores the CPU is saturated (80% or more in use).
    static let busyCPUIdleShare = 0.20

    /// Classifies one measurement. `modelNeedBytes` is what the user's selected local model still
    /// needs to load on top of what Cotabby already holds (zero when it is loaded, or when no local
    /// model is in use); it is what makes a tight Mac "short" rather than merely busy.
    static func classify(_ measurement: SystemLoadMeasurement, modelNeedBytes: UInt64) -> Classification {
        let compressor = measurement.compressorShare
        let compression = measurement.compressionBytesPerSecond ?? 0
        let swapout = measurement.swapoutBytesPerSecond ?? 0
        let available = measurement.availableBytes
        let facts = describe(measurement)

        if swapout >= severeSwapoutBytesPerSecond {
            return Classification(level: .memorySevere, reason: "swapping out \(megabytes(swapout))/s; \(facts)")
        }
        if compressor >= severeCompressorShare, compression >= severeCompressionBytesPerSecond {
            return Classification(level: .memorySevere, reason: "compressing \(megabytes(compression))/s; \(facts)")
        }

        if swapout >= shortSwapoutBytesPerSecond {
            return Classification(level: .memoryShort, reason: "swapping out \(megabytes(swapout))/s; \(facts)")
        }
        if compressor >= shortCompressorShare, compression >= shortCompressionBytesPerSecond {
            return Classification(level: .memoryShort, reason: "compressing \(megabytes(compression))/s; \(facts)")
        }
        if compressor >= shortCompressorShare, modelNeedBytes > 0, available < modelNeedBytes {
            return Classification(
                level: .memoryShort,
                reason: "the model needs \(megabytes(Double(modelNeedBytes))) more; \(facts)"
            )
        }

        if let idle = measurement.cpuIdleShare, idle < busyCPUIdleShare {
            return Classification(level: .busy, reason: "CPU \(percent(1 - idle)) in use; \(facts)")
        }
        if compressor >= busyCompressorShare {
            return Classification(level: .busy, reason: "large compressor; \(facts)")
        }
        if compression >= busyCompressionBytesPerSecond {
            return Classification(level: .busy, reason: "compressing \(megabytes(compression))/s; \(facts)")
        }
        if available < busyAvailableBytes {
            return Classification(level: .busy, reason: "little memory available; \(facts)")
        }
        return Classification(level: .normal, reason: facts)
    }

    private static func describe(_ measurement: SystemLoadMeasurement) -> String {
        var parts = [
            "\(megabytes(Double(measurement.availableBytes))) available",
            "\(percent(measurement.compressorShare)) of memory compressed"
        ]
        if let idle = measurement.cpuIdleShare {
            parts.append("CPU \(percent(idle)) idle")
        }
        return parts.joined(separator: ", ")
    }

    private static func megabytes(_ bytes: Double) -> String {
        "\(Int((bytes / mebibyte).rounded())) MB"
    }

    private static func percent(_ share: Double) -> String {
        "\(Int((share * 100).rounded()))%"
    }
}

/// Turns a stream of classified readings into the level Cotabby acts on, with hysteresis.
///
/// Stepping down (to a heavier load) is prompt but never on one reading: the level follows the
/// lighter of the last `stepDownReadings` readings, so one spike (a build's link step, a VM's boot)
/// changes nothing, while two readings in a row (15-30 s) do.
///
/// Stepping back up waits until every reading for `recoveryWindowSeconds` has been lighter than the
/// current level, then moves to the heaviest level seen in that window. Each step up can reload a
/// model, which on a loaded Mac is itself expensive, so recovery is slow on purpose; a heavier
/// reading in the window restarts it.
///
/// A gap longer than `maximumReadingGapSeconds` (the Mac slept, sampling was off) forgets the
/// unconfirmed evidence on both sides: readings across a sleep are not consecutive. The level itself
/// stays, so a Mac that went to sleep thrashing is not treated as healthy on waking.
///
/// A value type owned by `SystemLoadMonitor`, mutated only on the main actor.
nonisolated struct SystemLoadTracker: Equatable, Sendable {
    /// Consecutive readings at or above a heavier level needed to step down to it.
    static let stepDownReadings = 2
    /// How long every reading must stay lighter before the level steps up.
    static let recoveryWindowSeconds: TimeInterval = 300
    /// A longer silence between readings breaks the evidence.
    static let maximumReadingGapSeconds: TimeInterval = 90

    private(set) var level: SystemLoadLevel = .normal
    /// When `level` was entered (the first reading for the initial level).
    private(set) var levelSince: Date?
    private var recentReadings: [SystemLoadLevel] = []
    private var lastReadingAt: Date?
    /// When the current run of readings lighter than `level` began; nil when the last reading was
    /// not lighter.
    private var calmSince: Date?
    /// The heaviest reading in that run, which is where a step up lands.
    private var calmCeiling: SystemLoadLevel = .normal

    init() {}

    /// Folds in one reading and returns the level to act on.
    @discardableResult
    mutating func record(_ reading: SystemLoadLevel, at time: Date) -> SystemLoadLevel {
        if let last = lastReadingAt,
           time < last || time.timeIntervalSince(last) > Self.maximumReadingGapSeconds {
            recentReadings.removeAll()
            calmSince = nil
            calmCeiling = .normal
        }
        lastReadingAt = time
        if levelSince == nil { levelSince = time }

        recentReadings.append(reading)
        if recentReadings.count > Self.stepDownReadings {
            recentReadings.removeFirst(recentReadings.count - Self.stepDownReadings)
        }

        if recentReadings.count == Self.stepDownReadings,
           let sustained = recentReadings.min(), sustained > level {
            move(to: sustained, at: time)
            return level
        }

        if reading < level {
            if let since = calmSince {
                calmCeiling = max(calmCeiling, reading)
                if time.timeIntervalSince(since) >= Self.recoveryWindowSeconds {
                    move(to: calmCeiling, at: time)
                }
            } else {
                calmSince = time
                calmCeiling = reading
            }
        } else {
            calmSince = nil
            calmCeiling = .normal
        }
        return level
    }

    /// Forgets everything: used when sampling stops (tuning turned off), so the next start does not
    /// act on an old level.
    mutating func reset() {
        self = SystemLoadTracker()
    }

    private mutating func move(to newLevel: SystemLoadLevel, at time: Date) {
        level = newLevel
        levelSince = time
        calmSince = nil
        calmCeiling = .normal
    }
}
