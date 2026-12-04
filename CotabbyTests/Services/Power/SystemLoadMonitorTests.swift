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
        XCTAssertEqual(monitor.lastClassification?.level, .busy, "the first sample has no rates")
        monitor.ingest(series[1])
        XCTAssertEqual(monitor.level, .busy, "one severe reading after a busy one steps only to busy")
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

    func test_theModelNeedMakesATightMacShort() {
        let monitor = keep(SystemLoadMonitor(read: { nil }, modelNeedBytes: { 6_700_259_616 }))
        // A large compressor that has stopped growing, with too little available for the model.
        var pair = SystemLoadFixtures.overloadedMac()
        pair.current.cumulativeCompressions = pair.previous.cumulativeCompressions
        var third = pair.current
        third.timestamp = third.timestamp.addingTimeInterval(SystemLoadFixtures.interval)
        third.cpuTicks = pair.current.cpuTicks.map { .init(busy: $0.busy &+ 1_000, idle: $0.idle &+ 26_000) }
        var second = pair.current
        second.cpuTicks = pair.previous.cpuTicks.map { .init(busy: $0.busy &+ 1_000, idle: $0.idle &+ 26_000) }
        monitor.ingest(pair.previous)
        monitor.ingest(second)
        monitor.ingest(third)
        XCTAssertEqual(monitor.level, .memoryShort)

        monitor.modelNeedBytes = { 0 }
        var fourth = third
        fourth.timestamp = fourth.timestamp.addingTimeInterval(SystemLoadFixtures.interval)
        fourth.cpuTicks = third.cpuTicks.map { .init(busy: $0.busy &+ 1_000, idle: $0.idle &+ 26_000) }
        monitor.ingest(fourth)
        XCTAssertEqual(monitor.lastClassification?.level, .busy, "with the model resident it is only busy")
    }

    func test_inactiveMonitorNeverReadsAndAnswersTheVerdictAtOnce() async {
        let reader = ScriptedReader([SystemLoadFixtures.healthyMac().current])
        let monitor = keep(SystemLoadMonitor(read: { reader.read() }, sleep: burstOnly))
        await monitor.waitForLaunchVerdict()
        XCTAssertEqual(reader.callCount, 0, "tuning off means no syscall at all")
        XCTAssertFalse(monitor.isActive)
    }

    func test_aHealthyMacGetsItsVerdictFromTheFirstReading() async {
        let pair = SystemLoadFixtures.healthyMac()
        let reader = ScriptedReader([pair.previous, pair.current])
        let monitor = keep(SystemLoadMonitor(read: { reader.read() }, sleep: { _ in
            try await Task.sleep(nanoseconds: 3_600 * 1_000_000_000)
        }))
        monitor.setActive(true)
        await monitor.waitForLaunchVerdict()
        XCTAssertEqual(reader.callCount, 1, "a normal first reading does not wait for the burst")
        XCTAssertEqual(monitor.level, .normal)
        monitor.setActive(false)
    }

    func test_aTightMacGetsItsVerdictAfterTheBurstAlreadyAtSevere() async {
        let reader = ScriptedReader(overloadedSeries(3))
        let monitor = keep(SystemLoadMonitor(read: { reader.read() }, sleep: burstOnly))
        monitor.setActive(true)
        await monitor.waitForLaunchVerdict()
        XCTAssertEqual(reader.callCount, SystemLoadMonitor.launchBurstReadings)
        XCTAssertEqual(monitor.level, .memorySevere, "launch knows before the model would load")
        monitor.setActive(false)
    }

    func test_turningOffStopsSamplingAndForgetsTheLevel() async {
        let reader = ScriptedReader(overloadedSeries(3))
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
