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
        XCTAssertEqual(SystemLoadPolicy.classify(measured, modelNeedBytes: 0).level, .memorySevere)
        XCTAssertEqual(SystemLoadPolicy.classify(measured, modelNeedBytes: 6_700_259_616).level, .memorySevere)
    }

    func test_aHealthyIdleMacIsNormal() {
        let measured = SystemLoadFixtures.measurement(SystemLoadFixtures.healthyMac())
        let classification = SystemLoadPolicy.classify(measured, modelNeedBytes: 6_700_259_616)
        XCTAssertEqual(classification.level, .normal)
    }

    func test_severeNeedsMemoryToBeChurningNow() {
        // The same big compressor with no rate yet (first sample) is not severe: it may be the past.
        let measured = SystemLoadMeasurement(current: SystemLoadFixtures.overloadedMac().current, previous: nil)
        XCTAssertEqual(SystemLoadPolicy.classify(measured, modelNeedBytes: 0).level, .busy)
    }

    func test_aBigCompressorThatStoppedGrowingIsBusyUntilTheModelWouldNotFit() {
        let settled = measurement(availableGiB: 2, compressorShare: 0.39, compressionMBps: 0.5)
        XCTAssertEqual(SystemLoadPolicy.classify(settled, modelNeedBytes: 0).level, .busy)
        XCTAssertEqual(SystemLoadPolicy.classify(settled, modelNeedBytes: 3 * gib).level, .memoryShort,
                       "with a fifth of RAM compressed, a model that does not fit in what is free must not load")
        XCTAssertEqual(SystemLoadPolicy.classify(settled, modelNeedBytes: 1 * gib).level, .busy)
    }

    func test_steadyCompressionWithATightCompressorIsMemoryShort() {
        let compressing = measurement(availableGiB: 3, compressorShare: 0.22, compressionMBps: 10)
        XCTAssertEqual(SystemLoadPolicy.classify(compressing, modelNeedBytes: 0).level, .memoryShort)
    }

    func test_swappingHardIsSevereWhateverTheCompressor() {
        let swapping = measurement(availableGiB: 3, compressorShare: 0.05, compressionMBps: 1, swapoutMBps: 30)
        XCTAssertEqual(SystemLoadPolicy.classify(swapping, modelNeedBytes: 0).level, .memorySevere)
    }

    func test_modestSwappingIsMemoryShort() {
        let swapping = measurement(availableGiB: 3, compressorShare: 0.05, compressionMBps: 1, swapoutMBps: 5)
        XCTAssertEqual(SystemLoadPolicy.classify(swapping, modelNeedBytes: 0).level, .memoryShort)
    }

    func test_aSaturatedCPUAloneIsBusy() {
        let saturated = measurement(cpuIdle: 0.1)
        let classification = SystemLoadPolicy.classify(saturated, modelNeedBytes: 0)
        XCTAssertEqual(classification.level, .busy)
        XCTAssertTrue(classification.reason.contains("CPU"), classification.reason)
    }

    func test_littleAvailableMemoryOrSteadyCompressionAloneIsBusy() {
        XCTAssertEqual(SystemLoadPolicy.classify(measurement(availableGiB: 0.5), modelNeedBytes: 0).level, .busy)
        XCTAssertEqual(SystemLoadPolicy.classify(measurement(compressionMBps: 3), modelNeedBytes: 0).level, .busy)
    }

    func test_everyClassificationCarriesAReason() {
        let severe = SystemLoadPolicy.classify(SystemLoadFixtures.measurement(SystemLoadFixtures.overloadedMac()), modelNeedBytes: 0)
        XCTAssertTrue(severe.reason.contains("39%"), severe.reason)
        XCTAssertFalse(SystemLoadPolicy.classify(measurement(), modelNeedBytes: 0).reason.isEmpty)
    }

    // MARK: - Hysteresis

    private func feed(_ tracker: inout SystemLoadTracker, _ levels: [SystemLoadLevel], from offset: TimeInterval, every step: TimeInterval = 15) -> SystemLoadLevel {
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

    func test_resetReturnsToNormal() {
        var tracker = SystemLoadTracker()
        _ = feed(&tracker, [.memorySevere, .memorySevere], from: 0)
        tracker.reset()
        XCTAssertEqual(tracker.level, .normal)
        XCTAssertNil(tracker.levelSince)
    }
}
