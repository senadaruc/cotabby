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

    static func measurement(_ pair: (previous: SystemLoadSample, current: SystemLoadSample)) -> SystemLoadMeasurement {
        SystemLoadMeasurement(current: pair.current, previous: pair.previous)
    }
}
