import XCTest
@testable import Cotabby

/// Pins how raw kernel counters become a load level: the derived measurement (available memory,
/// compressor share, rates between two samples), the classification of one measurement, and the
/// hysteresis that turns a stream of classifications into the level Cotabby acts on.
final class SystemLoadPolicyTests: XCTestCase {
    private let gib = SystemLoadFixtures.gib
    private let mib = SystemLoadFixtures.mib
    private let start = Date(timeIntervalSince1970: 1_000_000)

    private func measurement(
        availableGiB: Double = 40,
        compressorShare: Double = 0.02,
        compressionMBps: Double? = 0,
        swapoutMBps: Double? = 0,
        cpuIdle: Double? = 0.9
    ) -> SystemLoadMeasurement {
        SystemLoadMeasurement(
            availableBytes: UInt64(availableGiB * Double(gib)),
            compressorShare: compressorShare,
            compressionBytesPerSecond: compressionMBps.map { $0 * Double(mib) },
            swapoutBytesPerSecond: swapoutMBps.map { $0 * Double(mib) },
            cpuIdleShare: cpuIdle
        )
    }

    // MARK: - Measurement

    func test_measurement_derivesAvailabilityRatesAndCPUFromTwoSamples() {
        let measured = SystemLoadFixtures.measurement(SystemLoadFixtures.overloadedMac())
        // 359 + 64 + 32 MiB, plus half of the 1 GiB of file-backed pages.
        XCTAssertEqual(measured.availableBytes, 359 * mib + 64 * mib + 32 * mib + gib / 2)
        XCTAssertEqual(measured.compressorShare, 0.39, accuracy: 0.001)
        XCTAssertEqual(measured.compressionBytesPerSecond ?? 0, 2_700 * 16_384, accuracy: 1)
        XCTAssertEqual(measured.swapoutBytesPerSecond, 0)
        XCTAssertEqual(measured.cpuIdleShare ?? 0, 0.16, accuracy: 0.001)
        XCTAssertEqual(measured.swapUsedShare ?? 0, 45.0 / 46.0, accuracy: 0.001)
    }

    func test_measurement_withoutAPreviousSampleHasNoRates() {
        let measured = SystemLoadMeasurement(current: SystemLoadFixtures.overloadedMac().current, previous: nil)
        XCTAssertNil(measured.compressionBytesPerSecond)
        XCTAssertNil(measured.swapoutBytesPerSecond)
        XCTAssertNil(measured.cpuIdleShare)
        XCTAssertEqual(measured.compressorShare, 0.39, accuracy: 0.001)
    }

    func test_measurement_ignoresRatesAcrossALongGapOrACounterReset() {
        var pair = SystemLoadFixtures.overloadedMac()
        pair.current.timestamp = pair.previous.timestamp.addingTimeInterval(600)
        XCTAssertNil(SystemLoadFixtures.measurement(pair).compressionBytesPerSecond, "a rate over a sleep is not current")

        pair = SystemLoadFixtures.overloadedMac()
        pair.current.cumulativeCompressions = 10
        XCTAssertNil(SystemLoadFixtures.measurement(pair).compressionBytesPerSecond, "counters only go back after a reboot")
    }

    func test_measurement_cpuTicksSurviveA32BitWrap() {
        var pair = SystemLoadFixtures.healthyMac()
        pair.previous.cpuTicks = .init(busy: UInt32.max - 99, idle: UInt32.max - 899)
        pair.current.cpuTicks = .init(busy: 100, idle: 100) // +200 busy, +1,000 idle after the wrap
        XCTAssertEqual(SystemLoadFixtures.measurement(pair).cpuIdleShare ?? 0, 1_000.0 / 1_200.0, accuracy: 0.0001)
    }

    // MARK: - Classification

    func test_theMeasuredOverloadedMacIsMemorySevere() {
        let measured = SystemLoadFixtures.measurement(SystemLoadFixtures.overloadedMac())
        XCTAssertEqual(SystemLoadPolicy.classify(measured).level, .memorySevere)
    }

    func test_aHealthyIdleMacIsNormal() {
        let measured = SystemLoadFixtures.measurement(SystemLoadFixtures.healthyMac())
        let classification = SystemLoadPolicy.classify(measured)
        XCTAssertEqual(classification.level, .normal)
    }

    func test_aReadingWithoutRatesSaysNothingAboutNow() {
        // The same big compressor with no rate yet (first sample): it may be the past, so it is
        // no evidence of load at all. The monitor does not release launch on such a reading.
        let measured = SystemLoadMeasurement(current: SystemLoadFixtures.overloadedMac().current, previous: nil)
        XCTAssertEqual(SystemLoadPolicy.classify(measured).level, .normal)
    }

    func test_aLargeQuietCompressorWithAnIdleCPUIsNormal() {
        let quiet = SystemLoadFixtures.measurement(SystemLoadFixtures.quietLargeCompressorMac())
        XCTAssertEqual(quiet.compressorShare, 0.39, accuracy: 0.001)
        XCTAssertLessThan(quiet.availableBytes, SystemLoadFixtures.gib, "little is free, yet nothing is moving")
        XCTAssertEqual(SystemLoadPolicy.classify(quiet).level, .normal, "static facts are history, not load")
    }

    func test_staticFactsAloneNeverMakeTheMacBusy() {
        let settled = measurement(availableGiB: 0.3, compressorShare: 0.39, compressionMBps: 0.5, swapoutMBps: 0)
        XCTAssertEqual(SystemLoadPolicy.classify(settled).level, .normal)
    }

    func test_steadyCompressionWithATightCompressorIsMemoryShort() {
        let compressing = measurement(availableGiB: 3, compressorShare: 0.22, compressionMBps: 10)
        XCTAssertEqual(SystemLoadPolicy.classify(compressing).level, .memoryShort)
    }

    func test_swappingHardIsSevereWhateverTheCompressor() {
        let swapping = measurement(availableGiB: 3, compressorShare: 0.05, compressionMBps: 1, swapoutMBps: 30)
        XCTAssertEqual(SystemLoadPolicy.classify(swapping).level, .memorySevere)
    }

    func test_modestSwappingIsMemoryShort() {
        let swapping = measurement(availableGiB: 3, compressorShare: 0.05, compressionMBps: 1, swapoutMBps: 5)
        XCTAssertEqual(SystemLoadPolicy.classify(swapping).level, .memoryShort)
    }

    func test_aSaturatedCPUAloneIsBusy() {
        let saturated = measurement(cpuIdle: 0.1)
        let classification = SystemLoadPolicy.classify(saturated)
        XCTAssertEqual(classification.level, .busy)
        XCTAssertTrue(classification.reason.contains("CPU"), classification.reason)
    }

    func test_steadyCompressionOrSwappingAloneIsBusy() {
        XCTAssertEqual(SystemLoadPolicy.classify(measurement(compressionMBps: 3)).level, .busy)
        XCTAssertEqual(SystemLoadPolicy.classify(measurement(swapoutMBps: 2)).level, .busy)
        XCTAssertEqual(SystemLoadPolicy.classify(measurement(availableGiB: 0.5)).level, .normal,
                       "little available with nothing moving is not load")
    }

    func test_everyClassificationCarriesAReason() {
        let severe = SystemLoadPolicy.classify(SystemLoadFixtures.measurement(SystemLoadFixtures.overloadedMac()))
        XCTAssertTrue(severe.reason.contains("39%"), severe.reason)
        XCTAssertFalse(SystemLoadPolicy.classify(measurement()).reason.isEmpty)
    }

    // MARK: - Hysteresis

    private func feed(
        _ tracker: inout SystemLoadTracker, _ levels: [SystemLoadLevel], from offset: TimeInterval, every step: TimeInterval = 15
    ) -> SystemLoadLevel {
        var result = tracker.level
        for (index, level) in levels.enumerated() {
            result = tracker.record(level, at: start.addingTimeInterval(offset + Double(index) * step))
        }
        return result
    }

    func test_oneHeavyReadingDoesNotStepDown() {
        var tracker = SystemLoadTracker()
        XCTAssertEqual(feed(&tracker, [.normal, .memorySevere], from: 0), .normal)
        XCTAssertEqual(feed(&tracker, [.normal], from: 30), .normal, "a spike followed by calm is not sustained")
    }

    func test_twoHeavyReadingsInARowStepDownPromptly() {
        var tracker = SystemLoadTracker()
        XCTAssertEqual(feed(&tracker, [.normal, .memorySevere, .memorySevere], from: 0), .memorySevere)
        XCTAssertEqual(tracker.levelSince, start.addingTimeInterval(30))
    }

    func test_stepDownGoesToTheLighterOfTheSustainedReadings() {
        var tracker = SystemLoadTracker()
        XCTAssertEqual(feed(&tracker, [.memoryShort, .memorySevere], from: 0), .memoryShort)
        XCTAssertEqual(feed(&tracker, [.memorySevere], from: 30), .memorySevere, "a further sustained step goes on down at once")
    }

    func test_recoveryWaitsForTheWholeWindowOfGoodReadings() {
        var tracker = SystemLoadTracker()
        _ = feed(&tracker, [.memorySevere, .memorySevere], from: 0)
        // Calm from t=30: 20 readings 15 s apart reach t=315, 285 s after the first calm one.
        XCTAssertEqual(feed(&tracker, Array(repeating: .normal, count: 20), from: 30), .memorySevere)
        XCTAssertEqual(feed(&tracker, [.normal], from: 330), .normal, "300 s of calm readings step back up")
    }

    func test_aHeavyReadingDuringRecoveryRestartsTheWindow() {
        var tracker = SystemLoadTracker()
        _ = feed(&tracker, [.memorySevere, .memorySevere], from: 0)
        _ = feed(&tracker, Array(repeating: .normal, count: 15), from: 30)
        _ = feed(&tracker, [.memorySevere], from: 255)
        XCTAssertEqual(feed(&tracker, Array(repeating: .normal, count: 20), from: 270), .memorySevere)
        XCTAssertEqual(feed(&tracker, [.normal], from: 570), .normal)
    }

    func test_recoveryStopsAtTheHeaviestLevelSeenInTheWindow() {
        var tracker = SystemLoadTracker()
        _ = feed(&tracker, [.memorySevere, .memorySevere], from: 0)
        let mixed: [SystemLoadLevel] = (0..<21).map { $0 % 3 == 0 ? .busy : .normal }
        XCTAssertEqual(feed(&tracker, mixed, from: 30), .busy)
        // From busy, a full window below busy is needed again.
        XCTAssertEqual(feed(&tracker, Array(repeating: .normal, count: 20), from: 345), .busy)
        XCTAssertEqual(feed(&tracker, [.normal], from: 645), .normal)
    }

    func test_aLongGapForgetsUnconfirmedEvidence() {
        var tracker = SystemLoadTracker()
        _ = feed(&tracker, [.memorySevere], from: 0)
        XCTAssertEqual(feed(&tracker, [.memorySevere], from: 600), .normal, "readings either side of a sleep are not consecutive")
        XCTAssertEqual(feed(&tracker, [.memorySevere], from: 615), .memorySevere)

        // A gap also breaks a recovery window: calm before and after does not add up.
        _ = feed(&tracker, Array(repeating: .normal, count: 15), from: 630)
        XCTAssertEqual(feed(&tracker, Array(repeating: .normal, count: 10), from: 2_000), .memorySevere)
    }

    func test_readingsSecondsApartStepDownOnlyOnceTheySpanTheStepDownWindow() {
        var tracker = SystemLoadTracker()
        XCTAssertEqual(feed(&tracker, [.memorySevere, .memorySevere, .memorySevere], from: 0, every: 2), .normal,
                       "four seconds of compression at login is not sustained")
        XCTAssertEqual(tracker.record(.memorySevere, at: start.addingTimeInterval(10)), .normal)
        XCTAssertEqual(tracker.record(.memorySevere, at: start.addingTimeInterval(12)), .memorySevere)
    }

    /// Two steady readings are one sampling interval apart, give or take timer slack: the window
    /// sits below the 15 s cadence so a reading that comes a little early still counts.
    func test_twoSteadyReadingsStepDownEvenWhenTheTimerFiresEarly() {
        var tracker = SystemLoadTracker()
        XCTAssertEqual(tracker.record(.memorySevere, at: start), .normal)
        XCTAssertEqual(tracker.record(.memorySevere, at: start.addingTimeInterval(14.5)), .memorySevere)
    }

    func test_aLoginSpikeFollowedByCalmNeverStepsDown() {
        var tracker = SystemLoadTracker()
        _ = feed(&tracker, [.memorySevere, .memorySevere], from: 0, every: 2)
        XCTAssertEqual(feed(&tracker, [.normal, .normal, .normal], from: 7, every: 5), .normal)
    }

    func test_aStepDownGoesToTheLightestReadingOfTheWindowBehindIt() {
        var tracker = SystemLoadTracker()
        XCTAssertEqual(feed(&tracker, [.memoryShort, .memorySevere, .memorySevere, .memorySevere], from: 0, every: 5),
                       .memoryShort)
        XCTAssertEqual(tracker.record(.memorySevere, at: start.addingTimeInterval(20)), .memorySevere)
    }

    // MARK: - Heavy readings need not come in a row

    /// Bursty compression reads severe, normal, severe, normal every 15 s. Requiring heavy readings
    /// in a row never stepped down on it; two heavy readings among the last four do.
    func test_heavyReadingsNeedNotComeInARowToStepDown() {
        var tracker = SystemLoadTracker()
        XCTAssertEqual(feed(&tracker, [.memorySevere, .normal], from: 0), .normal)
        XCTAssertEqual(feed(&tracker, [.memorySevere], from: 30), .memorySevere)
        XCTAssertEqual(tracker.levelSince, start.addingTimeInterval(30))
    }

    func test_alternatingReadingsStepDownAndHoldTheLevel() {
        var tracker = SystemLoadTracker()
        let alternating = (0..<40).map { $0.isMultiple(of: 2) ? SystemLoadLevel.normal : .memorySevere }
        XCTAssertEqual(feed(&tracker, Array(alternating.prefix(4)), from: 0), .memorySevere,
                       "the second heavy reading, 30 s after the first, steps down")
        XCTAssertEqual(feed(&tracker, Array(alternating.dropFirst(4)), from: 60), .memorySevere)
    }

    func test_twoHeavyReadingsAmongTheLastFourStepDownToTheLighterOfThem() {
        var tracker = SystemLoadTracker()
        XCTAssertEqual(feed(&tracker, [.memoryShort, .normal, .normal, .memorySevere], from: 0), .memoryShort)
    }

    func test_heavyReadingsFurtherApartThanTheLookbackNeverStepDown() {
        var tracker = SystemLoadTracker()
        let sparse = (0..<24).map { $0.isMultiple(of: 4) ? SystemLoadLevel.memorySevere : .normal }
        XCTAssertEqual(feed(&tracker, sparse, from: 0), .normal, "one heavy reading a minute is not sustained")
    }

    /// Heavy readings out of a row still have to span the step-down window: eight seconds apart at
    /// launch they are one spike, whatever lies between them.
    func test_nonConsecutiveHeavyReadingsStillNeedTheStepDownSpan() {
        var tracker = SystemLoadTracker()
        XCTAssertEqual(tracker.record(.memorySevere, at: start), .normal)
        XCTAssertEqual(tracker.record(.normal, at: start.addingTimeInterval(4)), .normal)
        XCTAssertEqual(tracker.record(.memorySevere, at: start.addingTimeInterval(8)), .normal)
        XCTAssertEqual(tracker.record(.normal, at: start.addingTimeInterval(20)), .normal)
    }

    // MARK: - Recovery backoff

    /// Steps down to severe at t=15 and recovers at t=330, after 300 s of calm.
    private func recoverFromSevereOnce(_ tracker: inout SystemLoadTracker) {
        _ = feed(&tracker, [.memorySevere, .memorySevere], from: 0)
        XCTAssertEqual(feed(&tracker, Array(repeating: .normal, count: 21), from: 30), .normal)
    }

    /// Recovers at 330, is undone at 360, and recovers again at 975 after the doubled 600 s.
    private func recoverAfterOneFailedRecovery(_ tracker: inout SystemLoadTracker) {
        recoverFromSevereOnce(&tracker)
        XCTAssertEqual(feed(&tracker, [.memorySevere, .memorySevere], from: 345), .memorySevere)
        XCTAssertEqual(feed(&tracker, Array(repeating: .normal, count: 41), from: 375), .normal)
    }

    /// The overnight cycle of 2026-12-05 (128 GB Mac, compressor 36% of RAM, swap 97% used): each
    /// recovery reloaded the 6.2 GB model, the load itself compressed at 80 to 120 MB/s, and two
    /// severe readings 16 and 31 s later unloaded it again, every six minutes, ten times. A recovery
    /// undone that quickly doubles the calm the next one needs.
    func test_aRecoveryUndoneByItsOwnLoadDoublesTheCalmTheNextOneNeeds() {
        var tracker = SystemLoadTracker()
        recoverFromSevereOnce(&tracker)
        XCTAssertEqual(tracker.recoveryCalmSeconds, 300)
        XCTAssertEqual(feed(&tracker, [.memorySevere, .memorySevere], from: 345), .memorySevere)
        XCTAssertEqual(tracker.failedRecoveries, 1)
        XCTAssertEqual(tracker.recoveryCalmSeconds, 600)

        // Calm from t=375: 300 s is no longer enough, 600 s is.
        XCTAssertEqual(feed(&tracker, Array(repeating: .normal, count: 40), from: 375), .memorySevere)
        XCTAssertEqual(feed(&tracker, [.normal], from: 975), .normal)

        // Undone again: the next recovery needs 1,200 s.
        XCTAssertEqual(feed(&tracker, [.memorySevere, .memorySevere], from: 990), .memorySevere)
        XCTAssertEqual(tracker.failedRecoveries, 2)
        XCTAssertEqual(tracker.recoveryCalmSeconds, 1_200)
        XCTAssertEqual(feed(&tracker, Array(repeating: .normal, count: 80), from: 1_020), .memorySevere)
        XCTAssertEqual(feed(&tracker, [.normal], from: 2_220), .normal)
    }

    func test_theRecoveryBackoffDoublesUpToAnHour() {
        var tracker = SystemLoadTracker()
        _ = feed(&tracker, [.memorySevere, .memorySevere], from: 0)
        var now: TimeInterval = 30
        var required: [TimeInterval] = []
        for _ in 0..<6 {
            let calmReadings = Int(tracker.recoveryCalmSeconds / 15) + 1
            XCTAssertEqual(feed(&tracker, Array(repeating: .normal, count: calmReadings), from: now), .normal)
            now += Double(calmReadings) * 15
            XCTAssertEqual(feed(&tracker, [.memorySevere, .memorySevere], from: now), .memorySevere)
            now += 30
            required.append(tracker.recoveryCalmSeconds)
        }
        XCTAssertEqual(required, [600, 1_200, 2_400, 3_600, 3_600, 3_600])
        XCTAssertEqual(tracker.failedRecoveries, 6)
    }

    func test_aRecoveryThatHoldsFifteenMinutesClearsTheBackoff() {
        var tracker = SystemLoadTracker()
        recoverAfterOneFailedRecovery(&tracker) // recovered at 975
        XCTAssertEqual(feed(&tracker, Array(repeating: .normal, count: 59), from: 990), .normal) // to 1,860
        XCTAssertEqual(tracker.recoveryCalmSeconds, 600, "885 s is not yet a recovery that held")
        XCTAssertEqual(feed(&tracker, [.normal], from: 1_875), .normal)
        XCTAssertEqual(tracker.recoveryCalmSeconds, 300, "a recovery that held 900 s clears the backoff")
        XCTAssertEqual(tracker.failedRecoveries, 0)

        // The next step down is long after that recovery, and the next recovery needs 300 s again.
        XCTAssertEqual(feed(&tracker, [.memorySevere, .memorySevere], from: 1_890), .memorySevere)
        XCTAssertEqual(tracker.recoveryCalmSeconds, 300)
        XCTAssertEqual(feed(&tracker, Array(repeating: .normal, count: 21), from: 1_920), .normal)
    }

    func test_aStepDownWellAfterARecoveryIsNotAFailedRecovery() {
        var tracker = SystemLoadTracker()
        recoverFromSevereOnce(&tracker)
        _ = feed(&tracker, Array(repeating: .normal, count: 10), from: 345) // to 480
        XCTAssertEqual(feed(&tracker, [.memorySevere, .memorySevere], from: 495), .memorySevere)
        XCTAssertEqual(tracker.failedRecoveries, 0, "pressure 165 s after the reload is not the reload's")
        XCTAssertEqual(tracker.recoveryCalmSeconds, 300)
    }

    /// The step down that follows a reload can take longer to confirm than the window when its
    /// readings are not in a row: what counts is when the pressure began.
    func test_aStepDownWhosePressureBeganInsideTheWindowIsAFailedRecovery() {
        var tracker = SystemLoadTracker()
        recoverFromSevereOnce(&tracker)
        _ = feed(&tracker, Array(repeating: .normal, count: 6), from: 345) // to 420
        // Severe 105 s after the recovery, quiet, quiet, severe at 150 s: steps down at 480.
        XCTAssertEqual(feed(&tracker, [.memorySevere, .normal, .normal, .memorySevere], from: 435), .memorySevere)
        XCTAssertEqual(tracker.failedRecoveries, 1)
        XCTAssertEqual(tracker.recoveryCalmSeconds, 600)
    }

    func test_aSamplingGapKeepsTheBackoff() {
        var tracker = SystemLoadTracker()
        recoverFromSevereOnce(&tracker)
        _ = feed(&tracker, [.memorySevere, .memorySevere], from: 345)
        _ = feed(&tracker, Array(repeating: .normal, count: 10), from: 375)
        // The Mac slept: calm before and after does not add up, and the backoff stays.
        XCTAssertEqual(feed(&tracker, Array(repeating: .normal, count: 40), from: 1_200), .memorySevere)
        XCTAssertEqual(tracker.recoveryCalmSeconds, 600)
        XCTAssertEqual(feed(&tracker, [.normal], from: 1_800), .normal)
    }

    /// Leaving busy loads nothing, so a step down after it is not Cotabby's own doing.
    func test_aRecoveryFromBusyIsNeverBackedOff() {
        var tracker = SystemLoadTracker()
        _ = feed(&tracker, [.busy, .busy], from: 0)
        XCTAssertEqual(feed(&tracker, Array(repeating: .normal, count: 21), from: 30), .normal)
        XCTAssertEqual(feed(&tracker, [.memorySevere, .memorySevere], from: 345), .memorySevere)
        XCTAssertEqual(tracker.failedRecoveries, 0)
        XCTAssertEqual(tracker.recoveryCalmSeconds, 300)
    }

    /// A reload that only makes the Mac busy unloads nothing: only a step back into a memory step
    /// undoes the recovery, and it still counts when a busy step came first.
    func test_onlyAStepBackIntoAMemoryStepUndoesARecovery() {
        var tracker = SystemLoadTracker()
        recoverFromSevereOnce(&tracker)
        XCTAssertEqual(feed(&tracker, [.busy, .busy], from: 345), .busy)
        XCTAssertEqual(tracker.failedRecoveries, 0)
        XCTAssertEqual(feed(&tracker, [.memorySevere, .memorySevere], from: 375), .memorySevere)
        XCTAssertEqual(tracker.failedRecoveries, 1, "pressure 45 s after the reload")
    }

    func test_resetClearsTheBackoff() {
        var tracker = SystemLoadTracker()
        recoverFromSevereOnce(&tracker)
        _ = feed(&tracker, [.memorySevere, .memorySevere], from: 345)
        tracker.reset()
        XCTAssertEqual(tracker.recoveryCalmSeconds, 300)
        XCTAssertEqual(tracker.failedRecoveries, 0)
    }

    // MARK: - Settling after Cotabby's own load

    /// Records `levels` 15 s apart from `offset`, each marked as an emergency or not.
    private func feed(
        _ tracker: inout SystemLoadTracker, _ levels: [SystemLoadLevel], from offset: TimeInterval, emergency: Bool
    ) -> SystemLoadLevel {
        var result = tracker.level
        for (index, level) in levels.enumerated() {
            result = tracker.record(level, at: start.addingTimeInterval(offset + Double(index) * 15), isEmergency: emergency)
        }
        return result
    }

    /// A load of Cotabby's own from `begin` to `end` seconds (nil: still loading).
    private func ownLoad(_ tracker: inout SystemLoadTracker, from begin: TimeInterval, to end: TimeInterval?) {
        tracker.noteOwnLoad(inProgress: true, at: start.addingTimeInterval(begin))
        if let end { tracker.noteOwnLoad(inProgress: false, at: start.addingTimeInterval(end)) }
    }

    /// The launch of build s967: the model loaded from 14 to 20 s, and the kernel compressed at
    /// 526, 276 and 102 MB/s for the next 40 s to make room for it. That is the load's own cost,
    /// already paid; it must not unload the model it paid for.
    func test_memoryReadingsWhileOwnLoadSettlesAreSetAside() {
        var tracker = SystemLoadTracker()
        _ = feed(&tracker, [.normal, .busy, .normal, .normal], from: -45)
        ownLoad(&tracker, from: 0, to: 6) // settles until 51
        XCTAssertNotNil(tracker.ownLoadSettling)
        for offset in [15.0, 30, 45] {
            XCTAssertEqual(tracker.record(.memorySevere, at: start.addingTimeInterval(offset)), .normal)
            XCTAssertTrue(tracker.lastReadingWasSetAside, "t=\(offset)")
        }
        XCTAssertEqual(tracker.record(.normal, at: start.addingTimeInterval(60)), .normal)
        XCTAssertFalse(tracker.lastReadingWasSetAside)
        XCTAssertNil(tracker.ownLoadSettling, "45 s after the load the window has closed")
    }

    /// Set aside means not heavy evidence: after the window, pressure needs its own two readings.
    func test_setAsideReadingsAreNoEvidenceForAStepDownAfterTheWindow() {
        var tracker = SystemLoadTracker()
        ownLoad(&tracker, from: 0, to: 6)
        _ = feed(&tracker, [.memorySevere, .memorySevere, .memorySevere], from: 15)
        XCTAssertEqual(tracker.record(.memorySevere, at: start.addingTimeInterval(60)), .normal,
                       "one fresh heavy reading is not sustained")
        XCTAssertEqual(tracker.record(.memorySevere, at: start.addingTimeInterval(75)), .memorySevere,
                       "pressure that outlasts the window steps down by the usual rule")
    }

    /// The load changed the situation: a heavy reading from before it does not combine with one
    /// after its window, even when both are still within the look back.
    func test_readingsFromBeforeTheLoadDoNotCombineWithReadingsAfterIt() {
        var tracker = SystemLoadTracker()
        XCTAssertEqual(tracker.record(.memorySevere, at: start), .normal)
        ownLoad(&tracker, from: 1, to: 2) // settles until 47
        XCTAssertEqual(tracker.record(.memorySevere, at: start.addingTimeInterval(50)), .normal)
        XCTAssertEqual(tracker.record(.memorySevere, at: start.addingTimeInterval(65)), .memorySevere)
    }

    /// Set aside also means not calm: the time the readings cover does not count toward recovery.
    func test_setAsideReadingsBreakTheCalmARecoveryNeeds() {
        var tracker = SystemLoadTracker()
        _ = feed(&tracker, [.memoryShort, .memoryShort], from: 0)
        _ = feed(&tracker, Array(repeating: .normal, count: 15), from: 30) // calm from 30 to 240
        ownLoad(&tracker, from: 241, to: 245) // settles until 290
        _ = feed(&tracker, [.memorySevere, .memorySevere], from: 255)
        XCTAssertEqual(tracker.level, .memoryShort)
        // Calm again from 285: without the break, 300 s from 30 would recover at 330.
        XCTAssertEqual(feed(&tracker, Array(repeating: .normal, count: 20), from: 285), .memoryShort)
        XCTAssertEqual(feed(&tracker, [.normal], from: 585), .normal, "300 s after the calm resumed")
    }

    /// Readings that only say the CPU is busy are not set aside: busy unloads nothing.
    func test_busyReadingsStillCountWhileOwnLoadSettles() {
        var tracker = SystemLoadTracker()
        ownLoad(&tracker, from: 0, to: 6)
        XCTAssertEqual(feed(&tracker, [.busy, .busy], from: 15), .busy)
        XCTAssertFalse(tracker.lastReadingWasSetAside)
    }

    /// Swapping to disk at the severe rate is an emergency whatever caused it: it steps down by the
    /// usual rule even while the load settles.
    func test_anEmergencyStepsDownWhileOwnLoadSettles() {
        var tracker = SystemLoadTracker()
        ownLoad(&tracker, from: 0, to: 6)
        XCTAssertEqual(feed(&tracker, [.memorySevere], from: 15, emergency: true), .normal)
        XCTAssertFalse(tracker.lastReadingWasSetAside)
        XCTAssertEqual(feed(&tracker, [.memorySevere], from: 30, emergency: true), .memorySevere)
    }

    /// A load still running a minute after it began stops shielding the readings, and finishing
    /// later does not open a new window.
    func test_aLoadThatTakesTooLongStopsBeingSetAside() {
        var tracker = SystemLoadTracker()
        ownLoad(&tracker, from: 0, to: nil)
        _ = feed(&tracker, [.memorySevere, .memorySevere, .memorySevere], from: 15)
        XCTAssertEqual(tracker.level, .normal)
        XCTAssertEqual(tracker.record(.memorySevere, at: start.addingTimeInterval(60)), .normal)
        XCTAssertFalse(tracker.lastReadingWasSetAside, "60 s after the load began")
        tracker.noteOwnLoad(inProgress: false, at: start.addingTimeInterval(70))
        XCTAssertNil(tracker.ownLoadSettling)
        XCTAssertEqual(tracker.record(.memorySevere, at: start.addingTimeInterval(75)), .memorySevere)
    }

    /// Loads in a row extend one window, never past its bound from the first load.
    func test_aWindowIsBoundedEvenWhenLoadsFollowEachOther() {
        var tracker = SystemLoadTracker()
        ownLoad(&tracker, from: 0, to: 10)
        ownLoad(&tracker, from: 50, to: nil) // alone it would be shielded until 110
        tracker.record(.memorySevere, at: start.addingTimeInterval(100))
        XCTAssertTrue(tracker.lastReadingWasSetAside)
        tracker.record(.memorySevere, at: start.addingTimeInterval(106))
        XCTAssertFalse(tracker.lastReadingWasSetAside, "the bound: 105 s from the first load")
    }

    /// The launch load goes on trial like a recovery: pressure that begins within 120 s of its
    /// window closing undoes it and doubles the calm the first recovery needs.
    func test_theLaunchLoadIsOnTrialFromTheEndOfItsWindow() {
        var tracker = SystemLoadTracker()
        _ = feed(&tracker, [.normal, .normal], from: -30)
        ownLoad(&tracker, from: 0, to: 6) // settles until 51
        _ = feed(&tracker, [.memorySevere, .memorySevere, .memorySevere], from: 15)
        XCTAssertEqual(feed(&tracker, [.normal, .normal, .memorySevere, .memorySevere], from: 60), .memorySevere)
        XCTAssertEqual(tracker.failedRecoveries, 1, "pressure from 90 s, 39 s after the window closed")
        XCTAssertEqual(tracker.recoveryCalmSeconds, 600)
    }

    /// A recovery's trial runs from the end of its load's window: pressure 165 s after the
    /// recovery but 112 s after the window is still the reload's doing.
    func test_aRecoveryTrialIsMeasuredFromTheEndOfTheLoadWindow() {
        var tracker = SystemLoadTracker()
        recoverFromSevereOnce(&tracker) // recovered at 330
        ownLoad(&tracker, from: 331, to: 338) // settles until 383
        _ = feed(&tracker, [.memorySevere, .memorySevere, .memorySevere], from: 345)
        XCTAssertEqual(tracker.level, .normal)
        _ = feed(&tracker, Array(repeating: .normal, count: 7), from: 390) // to 480
        XCTAssertEqual(feed(&tracker, [.memorySevere, .memorySevere], from: 495), .memorySevere)
        XCTAssertEqual(tracker.failedRecoveries, 1)
    }

    func test_pressureWellAfterTheLoadWindowIsNotAFailedTrial() {
        var tracker = SystemLoadTracker()
        recoverFromSevereOnce(&tracker)
        ownLoad(&tracker, from: 331, to: 338) // settles until 383
        _ = feed(&tracker, Array(repeating: .normal, count: 9), from: 390) // to 510
        XCTAssertEqual(feed(&tracker, [.memorySevere, .memorySevere], from: 525), .memorySevere)
        XCTAssertEqual(tracker.failedRecoveries, 0, "pressure 142 s after the window closed")
    }

    /// The overnight cycle with the load seen: the reload's burst is set aside, the recovery holds,
    /// and the backoff from an earlier failure clears 900 s after the window, not the recovery.
    func test_aRecoveryWhoseOwnLoadBurstIsSetAsideHoldsAndClearsTheBackoff() {
        var tracker = SystemLoadTracker()
        recoverAfterOneFailedRecovery(&tracker) // recovered at 975, calm needed 600
        ownLoad(&tracker, from: 976, to: 983) // settles until 1,028
        _ = feed(&tracker, [.memorySevere, .memorySevere, .memorySevere], from: 990)
        XCTAssertEqual(feed(&tracker, Array(repeating: .normal, count: 60), from: 1_035), .normal) // to 1,920
        XCTAssertEqual(tracker.failedRecoveries, 1)
        XCTAssertEqual(tracker.recoveryCalmSeconds, 600, "held 892 s since the window closed: not yet")
        XCTAssertEqual(feed(&tracker, [.normal], from: 1_935), .normal)
        XCTAssertEqual(tracker.recoveryCalmSeconds, 300)
        XCTAssertEqual(tracker.failedRecoveries, 0)
    }

    func test_resetForgetsTheSettlingWindow() {
        var tracker = SystemLoadTracker()
        ownLoad(&tracker, from: 0, to: nil)
        tracker.reset()
        XCTAssertNil(tracker.ownLoadSettling)
        _ = feed(&tracker, [.memorySevere], from: 15)
        XCTAssertFalse(tracker.lastReadingWasSetAside)
    }

    func test_onlySwappingAtTheSevereRateIsAnEmergency() {
        XCTAssertTrue(SystemLoadPolicy.isEmergency(measurement(compressorShare: 0.4, compressionMBps: 0, swapoutMBps: 24)))
        XCTAssertFalse(SystemLoadPolicy.isEmergency(measurement(compressorShare: 0.4, compressionMBps: 500, swapoutMBps: 10)),
                       "compression alone, however fast, is not")
        XCTAssertFalse(SystemLoadPolicy.isEmergency(measurement(swapoutMBps: nil)))
    }

    // MARK: - Room for the model (a brake on recovery only)

    private func feedWithoutRoom(
        _ tracker: inout SystemLoadTracker, _ levels: [SystemLoadLevel], from offset: TimeInterval
    ) -> SystemLoadLevel {
        var result = tracker.level
        for (index, level) in levels.enumerated() {
            result = tracker.record(level, at: start.addingTimeInterval(offset + Double(index) * 15), room: .tight)
        }
        return result
    }

    func test_noRoomForTheModelNeverStepsDown() {
        var tracker = SystemLoadTracker()
        XCTAssertEqual(feedWithoutRoom(&tracker, Array(repeating: .normal, count: 10), from: 0), .normal)
    }

    func test_noRoomForTheModelHoldsRecoveryFromAMemoryStepUntilThereIsRoom() {
        var tracker = SystemLoadTracker()
        _ = feed(&tracker, [.memorySevere, .memorySevere], from: 0)
        // 300 s of calm, but the user's model would not fit: no reload into a Mac that cannot hold it.
        XCTAssertEqual(feedWithoutRoom(&tracker, Array(repeating: .normal, count: 30), from: 30), .memorySevere)
        XCTAssertEqual(tracker.record(.normal, at: start.addingTimeInterval(480)), .normal, "room again: recover")
    }

    func test_theRoomBrakeLetsGoAfterFifteenQuietMinutes() {
        var tracker = SystemLoadTracker()
        _ = feed(&tracker, [.memoryShort, .memoryShort], from: 0)
        // Calm from t=30; the hold ends 900 s later whatever the room, so a Mac that simply has
        // little free memory is not kept on the fallback forever.
        XCTAssertEqual(feedWithoutRoom(&tracker, Array(repeating: .normal, count: 60), from: 30), .memoryShort)
        XCTAssertEqual(feedWithoutRoom(&tracker, [.normal], from: 930), .normal)
    }

    func test_theRoomBrakeHoldsWhileThereIsStillActivePressure() {
        var tracker = SystemLoadTracker()
        _ = feed(&tracker, [.memorySevere, .memorySevere], from: 0)
        XCTAssertEqual(feedWithoutRoom(&tracker, Array(repeating: .busy, count: 70), from: 30), .memorySevere,
                       "busy readings are pressure: no forced recovery into a model that does not fit")
        XCTAssertEqual(tracker.record(.busy, at: start.addingTimeInterval(1_100)), .busy)
    }

    func test_recoveryFromBusyIgnoresRoom() {
        var tracker = SystemLoadTracker()
        _ = feed(&tracker, [.busy, .busy], from: 0)
        XCTAssertEqual(feedWithoutRoom(&tracker, Array(repeating: .normal, count: 21), from: 30), .normal,
                       "leaving busy loads nothing, so room does not matter")
    }

    /// Busy readings during the calm used to pin the room waiver for good: the waiver counts only
    /// an unbroken run of normal readings, wherever it starts.
    func test_theRoomBrakeLetsGoAfterFifteenNormalMinutesEvenAfterBusyReadings() {
        var tracker = SystemLoadTracker()
        _ = feed(&tracker, [.memorySevere, .memorySevere], from: 0)
        _ = feedWithoutRoom(&tracker, Array(repeating: .busy, count: 10), from: 30)
        // Normal from t=180; fifteen minutes later the brake lets go.
        XCTAssertEqual(feedWithoutRoom(&tracker, Array(repeating: .normal, count: 60), from: 180), .memorySevere)
        XCTAssertLessThan(feedWithoutRoom(&tracker, [.normal], from: 1_080), .memoryShort)
    }

    /// From a full memory, the short step loads the smaller model: room for it is enough, even
    /// when the user's own model would not fit.
    func test_recoveringToTheShortStepNeedsRoomOnlyForTheSmallerModel() {
        var tracker = SystemLoadTracker()
        _ = feed(&tracker, [.memorySevere, .memorySevere], from: 0)
        let room = SystemLoadModelRoom(needs: SystemLoadModelNeeds(userModelBytes: 6_000, memoryShortBytes: 3_000),
                                       availableBytes: 4_000)
        var level = tracker.level
        for index in 0...20 {
            level = tracker.record(.memoryShort, at: start.addingTimeInterval(30 + Double(index) * 15), room: room)
        }
        XCTAssertEqual(level, .memoryShort)
        // Normal from here: the user's model does not fit, so the short step holds.
        var next = level
        for index in 0...20 {
            next = tracker.record(.normal, at: start.addingTimeInterval(345 + Double(index) * 15), room: room)
        }
        XCTAssertEqual(next, .memoryShort)
    }

    /// At the steady cadence, one quiet reading inside sustained pressure (s963, 21:21:35) starts
    /// no recovery that the next heavy reading does not cancel: recovery needs 300 s of lighter
    /// readings in a row, and the room waiver its own unbroken run of normal ones.
    func test_aQuietReadingInsideSustainedPressureDoesNotWeakenTheLevel() {
        var tracker = SystemLoadTracker()
        _ = feed(&tracker, [.memorySevere, .memorySevere], from: 0)
        let alternating = (0..<80).map { $0.isMultiple(of: 2) ? SystemLoadLevel.normal : .memorySevere }
        XCTAssertEqual(feedWithoutRoom(&tracker, alternating, from: 30), .memorySevere)
        XCTAssertEqual(feed(&tracker, alternating, from: 1_230), .memorySevere)
    }

    /// Launch's bound decides on the whole window it looked at: it may move the level down to what
    /// that window measured, never up.
    func test_aLaunchStepOnlyEverMovesTheLevelDown() {
        var tracker = SystemLoadTracker()
        XCTAssertEqual(tracker.stepDown(to: .memorySevere, at: start), .memorySevere)
        XCTAssertEqual(tracker.stepDown(to: .busy, at: start.addingTimeInterval(1)), .memorySevere)
        XCTAssertEqual(tracker.record(.memorySevere, at: start.addingTimeInterval(15)), .memorySevere)
    }

    func test_strainAtRestIsALargeCompressorOrMostlyUsedSwap() {
        func strained(compressor: Double, swap: Double?) -> Bool {
            SystemLoadPolicy.isStrainedAtRest(SystemLoadMeasurement(
                availableBytes: 16 << 30, compressorShare: compressor, compressionBytesPerSecond: 0,
                swapoutBytesPerSecond: 0, cpuIdleShare: 0.9, swapUsedShare: swap
            ))
        }
        XCTAssertTrue(strained(compressor: 0.38, swap: 0.97), "s963")
        XCTAssertTrue(strained(compressor: 0.20, swap: nil))
        XCTAssertTrue(strained(compressor: 0.05, swap: 0.5))
        XCTAssertFalse(strained(compressor: 0.05, swap: 0.2))
        XCTAssertFalse(strained(compressor: 0.01, swap: nil), "a healthy Mac keeps the two-second release")
    }

    func test_resetReturnsToNormal() {
        var tracker = SystemLoadTracker()
        _ = feed(&tracker, [.memorySevere, .memorySevere], from: 0)
        tracker.reset()
        XCTAssertEqual(tracker.level, .normal)
        XCTAssertNil(tracker.levelSince)
    }
}
