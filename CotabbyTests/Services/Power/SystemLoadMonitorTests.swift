import Foundation
import XCTest
@testable import Cotabby

/// Pins the load monitor's live half: it reads only while active, folds samples through the policy
/// and the hysteresis, publishes the level, forgets it when turned off, and gives launch a verdict
/// quickly on a healthy Mac and after the short burst on a tight one.
@MainActor
final class SystemLoadMonitorTests: XCTestCase {
    /// App-target classes deallocated in the app-hosted runner can trip the back-deployed isolated
    /// deinit shim; keep them for the process lifetime, as the tuner tests do.
    private static var retained: [AnyObject] = []

    private func keep<T: AnyObject>(_ object: T) -> T {
        Self.retained.append(object)
        return object
    }

    /// A reader that hands out scripted samples (the last one repeats) and counts its calls. Locked
    /// because the monitor reads on a detached task.
    private final class ScriptedReader: @unchecked Sendable {
        private let lock = NSLock()
        private var samples: [SystemLoadSample]
        private var calls = 0

        init(_ samples: [SystemLoadSample]) { self.samples = samples }

        var callCount: Int { lock.withLock { calls } }

        func read() -> SystemLoadSample? {
            lock.withLock {
                calls += 1
                return samples.count > 1 ? samples.removeFirst() : samples.first
            }
        }
    }

    /// Burst waits return at once; the steady 15 s wait parks until the loop is cancelled, so a
    /// test sees exactly the burst and nothing after it.
    private let burstOnly: SystemLoadMonitor.Sleeper = { seconds in
        if seconds >= SystemLoadMonitor.sampleIntervalSeconds {
            try await Task.sleep(nanoseconds: 3_600 * 1_000_000_000)
        }
    }

    /// `count` samples of the overloaded Mac, 15 s apart, each 2,700 pages/s past the previous one.
    private func overloadedSeries(_ count: Int) -> [SystemLoadSample] {
        let pair = SystemLoadFixtures.overloadedMac()
        var series = [pair.previous, pair.current]
        while series.count < count {
            var next = series[series.count - 1]
            let before = series[series.count - 2]
            next.timestamp = next.timestamp.addingTimeInterval(SystemLoadFixtures.interval)
            next.cumulativeCompressions += next.cumulativeCompressions - before.cumulativeCompressions
            next.cpuTicks = .init(
                busy: next.cpuTicks!.busy &+ (next.cpuTicks!.busy &- before.cpuTicks!.busy),
                idle: next.cpuTicks!.idle &+ (next.cpuTicks!.idle &- before.cpuTicks!.idle)
            )
            series.append(next)
        }
        return Array(series.prefix(count))
    }

    func test_theMeasuredOverloadStepsToSevereOnTheSecondRateReading() {
        let monitor = keep(SystemLoadMonitor(read: { nil }))
        let series = overloadedSeries(3)
        monitor.ingest(series[0])
        XCTAssertEqual(monitor.lastClassification?.level, .normal, "the first sample has no rates: no evidence")
        monitor.ingest(series[1])
        XCTAssertEqual(monitor.level, .normal, "one severe reading is not sustained")
        monitor.ingest(series[2])
        XCTAssertEqual(monitor.level, .memorySevere)
        XCTAssertEqual(monitor.lastMeasurement?.compressorShare ?? 0, 0.39, accuracy: 0.001)
    }

    func test_aHealthyMacStaysNormal() {
        let monitor = keep(SystemLoadMonitor(read: { nil }))
        let pair = SystemLoadFixtures.healthyMac()
        monitor.ingest(pair.previous)
        monitor.ingest(pair.current)
        XCTAssertEqual(monitor.level, .normal)
    }

    func test_theModelNeedOnlyBrakesRecovery() {
        var need: UInt64 = 6_700_259_616
        let monitor = keep(SystemLoadMonitor(read: { nil }, modelNeeds: {
            SystemLoadModelNeeds(userModelBytes: need, memoryShortBytes: need)
        }))
        let start = Date(timeIntervalSince1970: 1_000_000)
        // Thrashing for 30 s, then a large compressor that has stopped growing, with too little
        // available for the user's model, for six minutes.
        let thrashing = SystemLoadFixtures.overloadedSamples(at: [0, 15, 30], start: start)
        let quiet = SystemLoadFixtures.samples(
            from: thrashing[2], at: stride(from: 15.0, through: 360, by: 15).map { $0 }, compressionsPerSecond: 0, idleShare: 0.92
        )
        thrashing.forEach(monitor.ingest)
        XCTAssertEqual(monitor.level, .memorySevere)
        quiet.forEach(monitor.ingest)
        XCTAssertEqual(monitor.lastClassification?.level, .normal, "a quiet Mac without room for the model is not loaded")
        XCTAssertEqual(monitor.level, .memorySevere, "but it does not get the model back while it would not fit")

        need = 0
        let next = SystemLoadFixtures.samples(from: quiet.last!, at: [15], compressionsPerSecond: 0, idleShare: 0.92)
        next.forEach(monitor.ingest)
        XCTAssertEqual(monitor.level, .normal, "with room, recovery goes ahead")
    }

    // MARK: - Launch verdict

    func test_inactiveMonitorNeverReadsAndAnswersTheVerdictAtOnce() async {
        let reader = ScriptedReader([SystemLoadFixtures.healthyMac().current])
        let monitor = keep(SystemLoadMonitor(read: { reader.read() }, sleep: burstOnly))
        await monitor.waitForLaunchVerdict()
        XCTAssertEqual(reader.callCount, 0, "tuning off means no syscall at all")
        XCTAssertFalse(monitor.isActive)
    }

    func test_aHealthyMacGetsItsVerdictFromTheFirstReadingWithRates() async {
        let reader = ScriptedReader(SystemLoadFixtures.healthySamples(at: [0, 2, 7]))
        let monitor = keep(SystemLoadMonitor(read: { reader.read() }, sleep: burstOnly))
        monitor.setActive(true)
        await monitor.waitForLaunchVerdict()
        XCTAssertEqual(reader.callCount, 2, "the first sample has no rates; the second, two seconds on, settles it")
        XCTAssertEqual(monitor.level, .normal)
        monitor.setActive(false)
    }

    func test_aSustainedOverloadIsSevereBeforeLaunchLoadsAnything() async {
        let reader = ScriptedReader(SystemLoadFixtures.overloadedSamples(at: [0, 2, 7, 12, 17, 22, 27]))
        let monitor = keep(SystemLoadMonitor(read: { reader.read() }, sleep: burstOnly))
        var levelsBeforeVerdict: [SystemLoadLevel] = []
        let watch = monitor.$level.sink { levelsBeforeVerdict.append($0) }
        monitor.setActive(true)
        await monitor.waitForLaunchVerdict()
        watch.cancel()
        XCTAssertEqual(monitor.level, .memorySevere, "launch is released only once the level has stepped down")
        XCTAssertEqual(reader.callCount, 5, "readings at 0, 2, 7, 12 and 17 s: the rate readings span 15 s")
        XCTAssertEqual(levelsBeforeVerdict, [.normal, .memorySevere])
        monitor.setActive(false)
    }

    func test_aLoginSpikeHoldsLaunchBrieflyButNeverStepsDown() async {
        let spike = SystemLoadFixtures.overloadedSamples(at: [0, 2, 7])
        let calm = SystemLoadFixtures.samples(from: spike[2], at: [5, 10, 15, 20], compressionsPerSecond: 10, idleShare: 0.92)
        let reader = ScriptedReader(spike + calm)
        let monitor = keep(SystemLoadMonitor(read: { reader.read() }, sleep: burstOnly))
        monitor.setActive(true)
        await monitor.waitForLaunchVerdict()
        XCTAssertEqual(monitor.level, .normal, "five seconds of compression at login is not a thrashing Mac")
        XCTAssertEqual(reader.callCount, 5, "held until the rate readings span 15 s (2 to 17 s)")
        monitor.setActive(false)
    }

    func test_theLaunchHoldIsBoundedEvenWhenTheClockDoesNotAdvance() async {
        // The reader repeats its last sample, so after two seconds time stands still.
        let reader = ScriptedReader(SystemLoadFixtures.overloadedSamples(at: [0, 2]))
        let monitor = keep(SystemLoadMonitor(read: { reader.read() }, sleep: burstOnly))
        monitor.setActive(true)
        await monitor.waitForLaunchVerdict()
        XCTAssertEqual(reader.callCount, SystemLoadMonitor.launchVerdictMaximumReadings)
        monitor.setActive(false)
    }

    func test_turningOffStopsSamplingAndForgetsTheLevel() async {
        let reader = ScriptedReader(SystemLoadFixtures.overloadedSamples(at: [0, 2, 7, 12, 17]))
        let monitor = keep(SystemLoadMonitor(read: { reader.read() }, sleep: burstOnly))
        monitor.setActive(true)
        await monitor.waitForLaunchVerdict()
        XCTAssertEqual(monitor.level, .memorySevere)

        monitor.setActive(false)
        XCTAssertEqual(monitor.level, .normal)
        XCTAssertNil(monitor.lastMeasurement)
        let reads = reader.callCount
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(reader.callCount, reads, "no reading after sampling stops")
    }

    func test_anUnreadableMachineDoesNotHoldLaunchBack() async {
        let monitor = keep(SystemLoadMonitor(read: { nil }, sleep: burstOnly))
        monitor.setActive(true)
        await monitor.waitForLaunchVerdict()
        XCTAssertEqual(monitor.level, .normal)
        monitor.setActive(false)
    }
}
