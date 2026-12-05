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

    /// The overnight log of 2026-12-05 on the strained Mac (compressor 38% of RAM, swap 97% used,
    /// 15 GB available): 0 MB/s at rest, and the recovery's own 6.2 GB load compressing at 112 and
    /// 108 MB/s 15 and 30 s later. Replayed sample by sample, the first undone recovery makes the
    /// next one wait 600 s of calm instead of 300. No load is signalled here: this is the backoff as
    /// the safety net for pressure the monitor cannot attribute (the load signal is pinned by
    /// `test_aRecoveryWhoseReloadBurstIsItsOwnHolds`).
    func test_aRecoveryUndoneByItsOwnLoadWaitsTwiceAsLongNextTime() {
        let monitor = keep(SystemLoadMonitor(read: { nil }))
        let atRest = SystemLoadFixtures.Stretch(seconds: 15, mebibytesPerSecond: 0, idleShare: 0.9)
        let loading = SystemLoadFixtures.Stretch(seconds: 15, mebibytesPerSecond: 110, idleShare: 0.6)
        var series = [SystemLoadFixtures.strainedMacAtLaunch()]
        func run(_ stretch: SystemLoadFixtures.Stretch, _ count: Int) -> SystemLoadLevel {
            for _ in 0..<count {
                let next = SystemLoadFixtures.chain(from: series.last!, [stretch]).last!
                series.append(next)
                monitor.ingest(next)
            }
            return monitor.level
        }
        monitor.ingest(series[0])
        XCTAssertEqual(run(loading, 2), .memorySevere, "t=30")
        XCTAssertEqual(run(atRest, 21), .normal, "t=345: 300 s of calm, the model reloads")
        XCTAssertEqual(run(loading, 2), .memorySevere, "t=375: the reload itself compresses")
        XCTAssertEqual(run(atRest, 40), .memorySevere, "t=975: 585 s of calm is no longer enough")
        XCTAssertEqual(run(atRest, 1), .normal, "t=990: 600 s")
    }

    // MARK: - Cotabby's own load

    /// A fallback controller that follows `monitor`'s level for a user on their own 6.2 GB model,
    /// so a test can see whether a level would have unloaded it.
    private func fallbackFollowing(_ monitor: SystemLoadMonitor) -> SystemLoadFallbackController {
        let big = SystemLoadFallbackPolicy.InstalledModel(filename: "big.gguf", sizeBytes: 6_200_000_000)
        let small = SystemLoadFallbackPolicy.InstalledModel(filename: "small.gguf", sizeBytes: 3_000_000_000)
        return keep(SystemLoadFallbackController(
            inputs: monitor.$level.map { level in
                SystemLoadFallbackPolicy.Input(
                    level: level, mode: .balanced, selectedEngine: .llamaOpenSource, selectedModelFilename: big.filename,
                    installedModels: [big, small], isAppleIntelligenceAvailable: true
                )
            }.eraseToAnyPublisher(),
            targets: .init(
                setEngineOverride: { _ in }, applyRuntime: { _, _ in }, setMemorySuspension: { _ in },
                publishStatus: { _, _ in }
            ),
            schedule: { work in work() }
        ))
    }

    /// Feeds samples to a monitor one stretch at a time, from the s967 launch's first sample.
    @MainActor
    private final class Replay {
        let monitor: SystemLoadMonitor
        private(set) var series = [SystemLoadFixtures.strainedMacAtLaunch()]

        init(_ monitor: SystemLoadMonitor) {
            self.monitor = monitor
            monitor.ingest(series[0])
        }

        var elapsed: TimeInterval { series.last!.timestamp.timeIntervalSince(series[0].timestamp) }

        @discardableResult
        func run(_ stretch: SystemLoadFixtures.Stretch, _ count: Int = 1) -> SystemLoadLevel {
            for _ in 0..<count {
                let next = SystemLoadFixtures.chain(from: series.last!, [stretch]).last!
                series.append(next)
                monitor.ingest(next)
            }
            return monitor.level
        }

        /// Cotabby's own load from `begin` to `end` seconds after the first sample.
        func ownLoad(from begin: TimeInterval, to end: TimeInterval) {
            monitor.noteOwnModelLoad(inProgress: true, at: series[0].timestamp.addingTimeInterval(begin))
            monitor.noteOwnModelLoad(inProgress: false, at: series[0].timestamp.addingTimeInterval(end))
        }
    }

    private let calm = SystemLoadFixtures.Stretch(seconds: 15, mebibytesPerSecond: 0, idleShare: 0.9)

    /// The launch of build s967 as logged, up to the reading at 59.6 s: busy (CPU) at 2 s, calm,
    /// the hold lifted and the 6.2 GB model loaded from 14.2 to 20.5 s, then the kernel compressing
    /// at 526, 276 and 102 MB/s to make room for it. Returns each level published on the way.
    private func replayS967LaunchThroughItsBurst(_ replay: Replay) -> [SystemLoadLevel] {
        var levels: [SystemLoadLevel] = []
        let watch = replay.monitor.$level.sink { levels.append($0) }
        replay.run(.init(seconds: 2.026, mebibytesPerSecond: 0, idleShare: 0.13))
        replay.run(.init(seconds: 6.168, mebibytesPerSecond: 0, idleShare: 0.9))
        replay.run(.init(seconds: 6.002, mebibytesPerSecond: 0, idleShare: 0.9))
        replay.ownLoad(from: 14.197, to: 20.486)
        replay.run(.init(seconds: 15.018, mebibytesPerSecond: 525.8, idleShare: 0.5))
        replay.run(.init(seconds: 15.371, mebibytesPerSecond: 275.5, idleShare: 0.6))
        replay.run(.init(seconds: 15.006, mebibytesPerSecond: 101.8, idleShare: 0.7))
        watch.cancel()
        return levels
    }

    /// (a) The s967 launch: the compression burst after the load is the load's own cost. The model
    /// stays loaded: the level never reaches a memory step and the fallback never suspends it.
    func test_theLaunchLoadsOwnCompressionBurstDoesNotUnloadTheModel() {
        let monitor = keep(SystemLoadMonitor(read: { nil }))
        let fallback = fallbackFollowing(monitor)
        var suspended = false
        let watch = fallback.$decision.sink { if $0.suspendsLocalModel { suspended = true } }
        let replay = Replay(monitor)
        var levels = replayS967LaunchThroughItsBurst(replay)
        XCTAssertEqual(monitor.lastClassification?.level, .memorySevere, "the burst still reads severe")
        XCTAssertEqual(replay.run(.init(seconds: 15.812, mebibytesPerSecond: 0, idleShare: 0.9)), .normal, "t=75.4")
        levels.append(replay.run(calm, 20))
        watch.cancel()
        XCTAssertTrue(levels.allSatisfy { $0 < .memoryShort }, "levels: \(levels)")
        XCTAssertFalse(suspended, "the model was never unloaded")
        XCTAssertEqual(monitor.tracker.failedRecoveries, 0)
    }

    /// (b) The same launch on a Mac whose pressure is ambient (VMs) and outlasts the window: the
    /// readings after the window step down by the usual rule, two of them.
    func test_pressureThatOutlastsTheLoadWindowStillStepsDown() {
        let monitor = keep(SystemLoadMonitor(read: { nil }))
        let replay = Replay(monitor)
        let levels = replayS967LaunchThroughItsBurst(replay)
        XCTAssertTrue(levels.allSatisfy { $0 < .memoryShort })
        let pressure = SystemLoadFixtures.Stretch(seconds: 15, mebibytesPerSecond: 300, idleShare: 0.6)
        XCTAssertEqual(replay.run(.init(seconds: 15.812, mebibytesPerSecond: 300, idleShare: 0.6)), .normal,
                       "t=75.4: the first reading after the window is not sustained on its own")
        XCTAssertEqual(replay.run(pressure), .memorySevere, "t=90.4")
        XCTAssertEqual(replay.run(pressure, 6), .memorySevere, "two minutes of pressure")
    }

    /// (f) A launch load undone by pressure that began soon after its window is a failed trial:
    /// the first recovery needs 600 s of calm, not 300.
    func test_aLaunchLoadUndoneAfterItsWindowMakesTheFirstRecoveryWaitLonger() {
        let monitor = keep(SystemLoadMonitor(read: { nil }))
        let replay = Replay(monitor)
        _ = replayS967LaunchThroughItsBurst(replay)
        let pressure = SystemLoadFixtures.Stretch(seconds: 15, mebibytesPerSecond: 300, idleShare: 0.6)
        replay.run(.init(seconds: 15.812, mebibytesPerSecond: 300, idleShare: 0.6))
        XCTAssertEqual(replay.run(pressure, 7), .memorySevere)
        XCTAssertEqual(monitor.tracker.failedRecoveries, 1)
        XCTAssertEqual(monitor.tracker.recoveryCalmSeconds, 600)
        XCTAssertEqual(replay.run(calm, 40), .memorySevere, "585 s of calm")
        XCTAssertEqual(replay.run(calm), .normal, "600 s")
    }

    /// (c) The overnight cycle of 2026-12-05 with the load seen: ambient pressure steps down, 300 s
    /// of calm recover, the reload compresses at 110 MB/s for 30 s, and the recovery now holds
    /// without the backoff growing.
    func test_aRecoveryWhoseReloadBurstIsItsOwnHolds() {
        let monitor = keep(SystemLoadMonitor(read: { nil }))
        let replay = Replay(monitor)
        let loading = SystemLoadFixtures.Stretch(seconds: 15, mebibytesPerSecond: 110, idleShare: 0.6)
        XCTAssertEqual(replay.run(loading, 2), .memorySevere, "t=30, ambient pressure")
        XCTAssertEqual(replay.run(calm, 21), .normal, "t=345: 300 s of calm, the model reloads")
        replay.ownLoad(from: replay.elapsed + 0.5, to: replay.elapsed + 7)
        XCTAssertEqual(replay.run(loading, 2), .normal, "t=375: the reload's own compression is set aside")
        XCTAssertEqual(replay.run(calm, 70), .normal)
        XCTAssertEqual(monitor.tracker.failedRecoveries, 0)
        XCTAssertEqual(monitor.tracker.recoveryCalmSeconds, 300)
    }

    /// (d) Swapping to disk at the severe rate during the window is an emergency, not the load's
    /// cost to ignore: it steps down on two readings as usual.
    func test_swappingHardWhileTheLoadSettlesStillStepsDown() {
        let monitor = keep(SystemLoadMonitor(read: { nil }))
        let replay = Replay(monitor)
        replay.run(calm, 2)
        replay.ownLoad(from: replay.elapsed + 0.5, to: replay.elapsed + 7)
        let swapping = SystemLoadFixtures.Stretch(
            seconds: 15, mebibytesPerSecond: 200, idleShare: 0.6, swapoutMebibytesPerSecond: 30
        )
        XCTAssertEqual(replay.run(swapping), .normal)
        XCTAssertEqual(replay.run(swapping), .memorySevere, "15 s inside the window")
    }

    /// (e) at the monitor: set-aside readings are flagged and are no evidence afterwards.
    func test_readingsSetAsideAreFlaggedAndForgotten() {
        let monitor = keep(SystemLoadMonitor(read: { nil }))
        let replay = Replay(monitor)
        replay.run(calm, 2)
        replay.ownLoad(from: replay.elapsed + 0.5, to: replay.elapsed + 7)
        let burst = SystemLoadFixtures.Stretch(seconds: 15, mebibytesPerSecond: 300, idleShare: 0.6)
        replay.run(burst, 3)
        XCTAssertTrue(monitor.tracker.lastReadingWasSetAside)
        XCTAssertEqual(replay.run(burst), .normal, "the first fresh heavy reading")
        XCTAssertFalse(monitor.tracker.lastReadingWasSetAside)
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
        let reader = ScriptedReader(SystemLoadFixtures.overloadedSamples(at: [0, 2, 8, 14, 20, 26]))
        let monitor = keep(SystemLoadMonitor(read: { reader.read() }, sleep: burstOnly))
        var levelsBeforeVerdict: [SystemLoadLevel] = []
        let watch = monitor.$level.sink { levelsBeforeVerdict.append($0) }
        monitor.setActive(true)
        await monitor.waitForLaunchVerdict()
        watch.cancel()
        XCTAssertEqual(monitor.level, .memorySevere, "launch is released only once the level has stepped down")
        XCTAssertEqual(reader.callCount, 4, "readings at 0, 2, 8 and 14 s: the rate readings span 12 s")
        XCTAssertEqual(levelsBeforeVerdict, [.normal, .memorySevere])
        monitor.setActive(false)
    }

    func test_aLoginSpikeHoldsLaunchBrieflyButNeverStepsDown() async {
        let spike = SystemLoadFixtures.overloadedSamples(at: [0, 2, 8])
        let calm = SystemLoadFixtures.samples(from: spike[2], at: [6, 12, 18], compressionsPerSecond: 10, idleShare: 0.92)
        let reader = ScriptedReader(spike + calm)
        let monitor = keep(SystemLoadMonitor(read: { reader.read() }, sleep: burstOnly))
        monitor.setActive(true)
        await monitor.waitForLaunchVerdict()
        XCTAssertEqual(monitor.level, .normal, "six seconds of compression at login is not a thrashing Mac")
        XCTAssertEqual(reader.callCount, 5, "held until the last 12 s are calm (8 to 20 s)")
        monitor.setActive(false)
    }

    /// Readings that disagree during the hold (short, busy, short, short): the tracker's lightest-
    /// of-span rule settles on busy at 14 s, which would load the user's full model only for the
    /// next readings to step it to short and swap it out. Launch waits while the latest reading is
    /// a memory level heavier than the settled one, and releases on the level the readings agree on.
    func test_mixedHoldReadingsReleaseLaunchOnTheLevelTheLatestReadingsSupport() async {
        let base = SystemLoadFixtures.overloadedMac().previous
        var series = [base]
        // About 15.6 MiB/s compressed with 39% of RAM in the compressor: memory short, not severe.
        let short = (compressions: 1_000.0, idle: 0.6), busy = (compressions: 0.0, idle: 0.1)
        for (offset, rates) in [(2.0, short), (6, busy), (6, short), (6, short), (6, short)] {
            series += SystemLoadFixtures.samples(
                from: series.last!, at: [offset], compressionsPerSecond: rates.compressions, idleShare: rates.idle
            )
        }
        let reader = ScriptedReader(series)
        let monitor = keep(SystemLoadMonitor(read: { reader.read() }, sleep: burstOnly))
        monitor.setActive(true)
        await monitor.waitForLaunchVerdict()
        XCTAssertEqual(monitor.lastClassification?.level, .memoryShort)
        XCTAssertEqual(monitor.level, .memoryShort, "launch loads the model the readings support, once")
        monitor.setActive(false)
    }

    /// Session s963: a Mac whose compressor and swap were already full read 0 MB/s over its first
    /// two-second window and got its 6.2 GB model, then compressed at 100 to 200 MB/s and lost it
    /// 30 s later. A strained Mac now has to look calm over 12 s, so the quiet window releases
    /// nothing; the bursts, one quiet window among them, end the hold on a memory step.
    func test_aStrainedMacWithBurstyCompressionIsNotReleasedByOneQuietWindow() async {
        let reader = ScriptedReader(SystemLoadFixtures.burstyStrainedLaunch())
        let monitor = keep(SystemLoadMonitor(read: { reader.read() }, sleep: burstOnly))
        monitor.setActive(true)
        await monitor.waitForLaunchVerdict()
        XCTAssertEqual(monitor.level, .memorySevere, "launch is released on the fallback, never on the full model")
        XCTAssertEqual(reader.callCount, 6, "held to the 26 s reading, the bound")
        monitor.setActive(false)
    }

    /// A strained Mac that is genuinely calm (large compressor and full swap from earlier, nothing
    /// compressing now) is released with loads allowed once 12 s of readings say so.
    func test_aStrainedButCalmMacIsReleasedOnceTwelveSecondsAreCalm() async {
        let reader = ScriptedReader(SystemLoadFixtures.calmStrainedLaunch())
        let monitor = keep(SystemLoadMonitor(read: { reader.read() }, sleep: burstOnly))
        monitor.setActive(true)
        await monitor.waitForLaunchVerdict()
        XCTAssertEqual(monitor.level, .normal)
        XCTAssertEqual(reader.callCount, 4, "readings at 0, 2, 8 and 14 s: 2 to 14 s is calm")
        monitor.setActive(false)
    }

    /// Cotabby's own model load compresses for a few seconds. On a healthy Mac (a small
    /// compressor) compression alone can only read busy, so even a burst over two readings in a row
    /// never reaches a memory step.
    func test_aHealthyMacsOwnLoadBurstNeverReachesAMemoryStep() {
        let monitor = keep(SystemLoadMonitor(read: { nil }))
        let series = SystemLoadFixtures.chain(from: SystemLoadFixtures.healthyMac().previous, [
            .init(seconds: 15, mebibytesPerSecond: 0.1, idleShare: 0.9),
            .init(seconds: 15, mebibytesPerSecond: 200, idleShare: 0.5),
            .init(seconds: 15, mebibytesPerSecond: 200, idleShare: 0.5),
            .init(seconds: 15, mebibytesPerSecond: 0.1, idleShare: 0.9)
        ])
        series.forEach(monitor.ingest)
        XCTAssertLessThan(monitor.level, .memoryShort)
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
        let reader = ScriptedReader(SystemLoadFixtures.overloadedSamples(at: [0, 2, 8, 14]))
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
