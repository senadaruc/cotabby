import Foundation
@testable import Cotabby

/// Named machine states for the system-load tests. Each fixture is a pair of samples taken
/// `interval` seconds apart, because the rates the policy reads (compression, swap-out, CPU idle)
/// only exist between two readings.
///
/// `overloadedMac` is the state measured on an M5 Max (18 cores, 128 GB) with VMs, Xcode indexing
/// and backups running and Cotabby NOT running: CPU 16% idle, 359 MB unused, the compressor holding
/// 39% of RAM, swap 45 of 46 GB used, about 2,700 pages (16 KB) compressed per second. The kernel's
/// own pressure level read NORMAL at the time, which is why Cotabby measures instead of asking it.
/// The speculative, purgeable and file-backed figures were not captured; the values below are
/// deliberately small, as they are on a Mac in that state.
enum SystemLoadFixtures {
    static let gib: UInt64 = 1 << 30
    static let mib: UInt64 = 1 << 20
    static let physical128GiB: UInt64 = 128 * gib
    static let pageSize: UInt64 = 16_384
    static let interval: TimeInterval = 15
    /// 18 cores at 100 scheduler ticks per second.
    static let ticksPerSecond: UInt32 = 18 * 100

    static func overloadedMac(at start: Date = Date(timeIntervalSince1970: 1_000_000)) -> (previous: SystemLoadSample, current: SystemLoadSample) {
        let previous = SystemLoadSample(
            timestamp: start,
            physicalMemoryBytes: physical128GiB,
            pageSizeBytes: pageSize,
            freeBytes: 359 * mib,
            speculativeBytes: 64 * mib,
            purgeableBytes: 32 * mib,
            fileBackedBytes: 1 * gib,
            compressorOccupiedBytes: UInt64(Double(physical128GiB) * 0.39),
            swapUsedBytes: 45 * gib,
            swapTotalBytes: 46 * gib,
            cumulativeCompressions: 4_000_000_000,
            cumulativeSwapouts: 90_000_000,
            cpuTicks: .init(busy: 1_000_000_000, idle: 3_000_000_000)
        )
        var current = previous
        current.timestamp = start.addingTimeInterval(interval)
        current.cumulativeCompressions += 2_700 * UInt64(interval)
        let ticks = ticksPerSecond * UInt32(interval)
        current.cpuTicks = .init(
            busy: previous.cpuTicks!.busy &+ UInt32(Double(ticks) * 0.84),
            idle: previous.cpuTicks!.idle &+ UInt32(Double(ticks) * 0.16)
        )
        return (previous, current)
    }

    /// A plugged-in 128 GB Mac doing ordinary work: most memory free or cache, a small compressor,
    /// a trickle of compression, CPU mostly idle, no swap.
    static func healthyMac(at start: Date = Date(timeIntervalSince1970: 1_000_000)) -> (previous: SystemLoadSample, current: SystemLoadSample) {
        let previous = SystemLoadSample(
            timestamp: start,
            physicalMemoryBytes: physical128GiB,
            pageSizeBytes: pageSize,
            freeBytes: 60 * gib,
            speculativeBytes: 4 * gib,
            purgeableBytes: 1 * gib,
            fileBackedBytes: 20 * gib,
            compressorOccupiedBytes: 1 * gib,
            swapUsedBytes: 0,
            swapTotalBytes: 0,
            cumulativeCompressions: 5_000_000,
            cumulativeSwapouts: 0,
            cpuTicks: .init(busy: 10_000_000, idle: 90_000_000)
        )
        var current = previous
        current.timestamp = start.addingTimeInterval(interval)
        current.cumulativeCompressions += 10 * UInt64(interval)
        let ticks = ticksPerSecond * UInt32(interval)
        current.cpuTicks = .init(
            busy: previous.cpuTicks!.busy + UInt32(Double(ticks) * 0.08),
            idle: previous.cpuTicks!.idle + UInt32(Double(ticks) * 0.92)
        )
        return (previous, current)
    }

    /// A Mac whose compressor is as large as the overloaded one's (39% of RAM, little free) but has
    /// stopped growing: no compression, no swapping, CPU 92% idle. The pages it holds are history
    /// (the compressor only shrinks as they are touched again), and nothing is being fought over
    /// now, so it must classify normal. Common on a Mac after a heavy session has ended.
    static func quietLargeCompressorMac(at start: Date = Date(timeIntervalSince1970: 1_000_000)) -> (previous: SystemLoadSample, current: SystemLoadSample) {
        var (previous, current) = overloadedMac(at: start)
        current.cumulativeCompressions = previous.cumulativeCompressions
        let ticks = ticksPerSecond * UInt32(interval)
        current.cpuTicks = .init(
            busy: previous.cpuTicks!.busy &+ UInt32(Double(ticks) * 0.08),
            idle: previous.cpuTicks!.idle &+ UInt32(Double(ticks) * 0.92)
        )
        return (previous, current)
    }

    /// The overloaded Mac sampled at `offsets` seconds after `start`, at its measured rates
    /// (2,700 pages compressed a second, CPU 16% idle) whatever the spacing of the samples.
    static func overloadedSamples(at offsets: [TimeInterval], start: Date = Date(timeIntervalSince1970: 1_000_000)) -> [SystemLoadSample] {
        samples(from: overloadedMac(at: start).previous, at: offsets, compressionsPerSecond: 2_700, idleShare: 0.16)
    }

    /// The healthy Mac sampled at `offsets` seconds after `start`, at its rates.
    static func healthySamples(at offsets: [TimeInterval], start: Date = Date(timeIntervalSince1970: 1_000_000)) -> [SystemLoadSample] {
        samples(from: healthyMac(at: start).previous, at: offsets, compressionsPerSecond: 10, idleShare: 0.92)
    }

    /// Samples whose cumulative counters follow steady rates from `base`, so a reading taken at any
    /// offset measures those rates against any earlier one.
    static func samples(
        from base: SystemLoadSample, at offsets: [TimeInterval], compressionsPerSecond: Double, idleShare: Double
    ) -> [SystemLoadSample] {
        offsets.map { offset in
            var sample = base
            sample.timestamp = base.timestamp.addingTimeInterval(offset)
            sample.cumulativeCompressions = base.cumulativeCompressions + UInt64(compressionsPerSecond * offset)
            let ticks = Double(ticksPerSecond) * offset
            sample.cpuTicks = .init(
                busy: base.cpuTicks!.busy &+ UInt32(ticks * (1 - idleShare)),
                idle: base.cpuTicks!.idle &+ UInt32(ticks * idleShare)
            )
            return sample
        }
    }

    static func measurement(_ pair: (previous: SystemLoadSample, current: SystemLoadSample)) -> SystemLoadMeasurement {
        SystemLoadMeasurement(current: pair.current, previous: pair.previous)
    }
}
