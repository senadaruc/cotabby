import Combine
import Foundation
import Logging

/// File overview:
/// Samples the whole Mac's memory and CPU on a slow timer and publishes the load level Cotabby acts
/// on (`SystemLoadLevel`), for the tuner's conditions and the system-load fallback.
///
/// Why its own service: there is no notification for "the Mac is thrashing" that fires early enough
/// (the kernel's memory-pressure event stays at normal while it can still compress), so the level
/// has to be measured. The measuring is a timer, a syscall off the main actor and a little state
/// (the previous sample, for rates, and the hysteresis tracker); the deciding is the pure
/// `SystemLoadPolicy` and `SystemLoadTracker`. Built once by `CotabbyAppEnvironment`, which turns it
/// on and off with the tuning mode; `PerformanceConditionsMonitor` and
/// `SystemLoadFallbackController` observe `level`.
///
/// Cost: one sample every `sampleIntervalSeconds` is three kernel calls and some arithmetic, done on
/// a detached task so a Mac stalled in the VM system cannot stall the main actor. Nothing is
/// sampled while tuning is off.
///
/// At launch the first two samples come `launchBurstIntervalSeconds` apart, so a healthy Mac gets
/// its verdict (`waitForLaunchVerdict`) within about two seconds and loads its model. When those
/// readings show memory being fought over, or the first sample shows a memory system already
/// strained (`SystemLoadPolicy.isStrainedAtRest`: a large compressor or mostly used swap, where
/// compression comes in bursts and one two-second window can read 0 MB/s), launch holds the model
/// load and memory's engine and the monitor keeps reading every `launchHoldIntervalSeconds`. It
/// releases loads only once the rates over a whole window of at least the tracker's step-down span
/// are calm, so a burst between quiet readings is not missed; a sustained load steps the level down
/// before anything loads, and a login-time spike does not. While the latest reading shows more memory pressure than the level
/// settled on, the hold continues, so launch does not load a model the next reading would undo.
/// `launchVerdictMaximumWaitSeconds` bounds the hold.
///
/// After the hold, loading the model is itself a burst of memory pressure on a strained Mac (the
/// kernel compresses to make room for it). The app tells the monitor when its own model loads run
/// (`noteOwnModelLoad`), and the tracker sets the memory readings of that load and its settling
/// time aside instead of unloading the model it just paid to load (`SystemLoadTracker`).
@MainActor
final class SystemLoadMonitor: ObservableObject {
    /// The level to act on, after hysteresis. Normal while sampling is off.
    @Published private(set) var level: SystemLoadLevel = .normal
    /// Whether sampling is running (tuning is not off).
    @Published private(set) var isActive = false
    /// The latest measurement and its classification, for the logs and diagnostics.
    private(set) var lastMeasurement: SystemLoadMeasurement?
    private(set) var lastClassification: SystemLoadPolicy.Classification?

    /// Seconds between samples in steady state. Slow on purpose: the levels change on the scale of
    /// minutes, and each step down already waits for two readings.
    nonisolated static let sampleIntervalSeconds: TimeInterval = 15
    /// Seconds between the first two samples after sampling starts (the first has no rates).
    nonisolated static let launchBurstIntervalSeconds: TimeInterval = 2
    /// Seconds between samples while launch is held on readings that showed memory pressure. Half
    /// the tracker's step-down window, so the rate readings at 2, 8 and 14 s span it exactly: the
    /// third rate reading settles a held launch, the shortest hold that can tell a sustained load
    /// from a login spike.
    nonisolated static let launchHoldIntervalSeconds: TimeInterval = SystemLoadTracker.minimumStepDownSpanSeconds / 2
    /// The longest launch waits for a verdict, from the first sample.
    nonisolated static let launchVerdictMaximumWaitSeconds: TimeInterval = 25
    /// The same bound counted in readings, for a clock that does not advance as expected: the
    /// burst pair plus the hold readings that fit in the maximum wait.
    nonisolated static let launchVerdictMaximumReadings = 2 + Int(launchVerdictMaximumWaitSeconds / launchHoldIntervalSeconds)

    /// Reads one sample (a syscall; called off the main actor). The sample's own timestamp is the
    /// monitor's clock, so tests drive time by the samples they hand in.
    typealias Reader = @Sendable () -> SystemLoadSample?
    /// Waits between samples; throws when the wait is cancelled.
    typealias Sleeper = @Sendable (TimeInterval) async throws -> Void

    private let read: Reader
    private let sleep: Sleeper
    /// Bytes each level would still load on top of what is resident
    /// (`SystemLoadFallbackPolicy.modelNeeds`); read on the main actor for each sample. Settable
    /// because `CotabbyAppEnvironment` builds the fallback controller that knows the model sizes
    /// after this monitor, which the controller observes.
    var modelNeeds: @MainActor () -> SystemLoadModelNeeds

    /// The hysteresis. Readable (not writable) outside so tests and diagnostics can see the
    /// recovery backoff and the settling window.
    private(set) var tracker = SystemLoadTracker()
    /// Whether one of Cotabby's own model loads is running, as last told (`noteOwnModelLoad`).
    /// Kept here as well as in the tracker so a restart of sampling mid-load can tell it again.
    private var isOwnLoadInProgress = false
    /// The readings the open settling window set aside, and the fastest compression among them,
    /// for the line logged when it closes.
    private var setAsideReadings = 0
    private var setAsidePeakCompression: Double = 0
    private var previousSample: SystemLoadSample?
    private var loop: Task<Void, Never>?
    /// Launch-verdict evidence since sampling started: when the first sample came, and whether any
    /// reading showed memory pressure.
    private var firstSampleAt: Date?
    private var sawMemoryPressure = false
    /// Whether any launch sample showed strain at rest; such a Mac must look calm over a window.
    private var isStrainedAtLaunch = false
    /// The samples taken while the verdict is pending, for rates over a window (at most seven).
    private var launchSamples: [SystemLoadSample] = []
    private var hasVerdict = false
    private var verdictWaiters: [CheckedContinuation<Void, Never>] = []

    init(
        read: @escaping Reader = { SystemLoadReader.read() },
        sleep: @escaping Sleeper = { seconds in try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) },
        modelNeeds: @escaping @MainActor () -> SystemLoadModelNeeds = { .nothing }
    ) {
        self.read = read
        self.sleep = sleep
        self.modelNeeds = modelNeeds
    }

    /// Starts or stops sampling. Stopping forgets the level and the evidence behind it, so tuning
    /// turned off and on again starts from a fresh reading rather than an old verdict.
    func setActive(_ active: Bool) {
        guard active != isActive else { return }
        isActive = active
        if active {
            // A load that began while sampling was off still settles: the reset tracker did not see it.
            if isOwnLoadInProgress, tracker.ownLoadSettling == nil {
                noteOwnModelLoad(inProgress: true, at: Date(), force: true)
            }
            firstSampleAt = nil
            sawMemoryPressure = false
            isStrainedAtLaunch = false
            launchSamples = []
            hasVerdict = false
            loop = Task { [weak self] in await self?.runLoop() }
        } else {
            loop?.cancel()
            loop = nil
            tracker.reset()
            setAsideReadings = 0
            setAsidePeakCompression = 0
            previousSample = nil
            lastMeasurement = nil
            lastClassification = nil
            publish(.normal, from: level, classification: nil, measurement: nil)
            resolveVerdict()
        }
    }

    /// Returns once the monitor has a first verdict on the Mac's load, so launch can decide what to
    /// load with it in hand. Immediate when sampling is off or a verdict exists. Otherwise after the
    /// first reading with rates on a Mac with no strain at rest and no memory pressure (about two
    /// seconds); on a strained or pressured one, once the level has stepped down or the rates over
    /// a window of at least the step-down span are calm (about 14 s); and never later than
    /// `launchVerdictMaximumWaitSeconds`, where the window's rates may still step the level down.
    func waitForLaunchVerdict() async {
        guard isActive, !hasVerdict else { return }
        await withCheckedContinuation { continuation in
            verdictWaiters.append(continuation)
        }
    }

    /// Cotabby began or finished loading a model of its own (the local llama model or memory's
    /// embedding model): the memory pressure the load itself causes is then set aside for a
    /// settling window instead of stepping the level down (`SystemLoadTracker.noteOwnLoad`).
    /// `CotabbyAppEnvironment` calls it on every change of the two models' load states; `time` is
    /// the wall clock, the same clock the samples are stamped with. Tests pass their own times.
    func noteOwnModelLoad(inProgress: Bool, at time: Date = Date()) {
        noteOwnModelLoad(inProgress: inProgress, at: time, force: false)
    }

    private func noteOwnModelLoad(inProgress: Bool, at time: Date, force: Bool) {
        guard force || inProgress != isOwnLoadInProgress else { return }
        isOwnLoadInProgress = inProgress
        let before = tracker.ownLoadSettling
        tracker.noteOwnLoad(inProgress: inProgress, at: time)
        logSettlingChange(from: before)
    }

    private func runLoop() async {
        // Counted per attempt, not per successful reading, so a Mac whose counters cannot be read
        // falls back to the slow interval instead of retrying every two seconds forever.
        var attempts = 0
        while !Task.isCancelled {
            attempts += 1
            // The syscalls run detached, off the main actor; only the result hops back.
            let read = self.read
            let sample = await Task.detached(priority: .utility) { read() }.value
            guard !Task.isCancelled else { return }
            if let sample {
                ingest(sample)
            } else {
                // No reading means no evidence; launch must not wait on a sampler that cannot read.
                CotabbyLogger.runtime.debug("System load sample unavailable", metadata: ["stage": "system-load"])
                resolveVerdict()
            }
            if !hasVerdict, attempts >= Self.launchVerdictMaximumReadings {
                releaseLaunchAtBound()
            }
            let interval: TimeInterval
            if attempts < 2 {
                interval = Self.launchBurstIntervalSeconds
            } else if !hasVerdict {
                interval = Self.launchHoldIntervalSeconds
            } else {
                interval = Self.sampleIntervalSeconds
            }
            do {
                try await sleep(interval)
            } catch {
                return
            }
        }
    }

    /// Folds one sample in: measures it against the previous one, classifies it, steps the tracker
    /// and publishes a changed level. Internal so tests can drive the monitor sample by sample.
    func ingest(_ sample: SystemLoadSample) {
        let measurement = SystemLoadMeasurement(current: sample, previous: previousSample)
        previousSample = sample
        let classification = SystemLoadPolicy.classify(measurement)
        let room = SystemLoadModelRoom(needs: modelNeeds(), availableBytes: measurement.availableBytes)
        let previousLevel = tracker.level
        let previousBackoff = (calmSeconds: tracker.recoveryCalmSeconds, failed: tracker.failedRecoveries)
        let previousSettling = tracker.ownLoadSettling
        let newLevel = tracker.record(
            classification.level, at: sample.timestamp, room: room, isEmergency: SystemLoadPolicy.isEmergency(measurement)
        )
        lastMeasurement = measurement
        lastClassification = classification
        let setAside = tracker.lastReadingWasSetAside
        if setAside {
            setAsideReadings += 1
            setAsidePeakCompression = max(setAsidePeakCompression, measurement.compressionBytesPerSecond ?? 0)
        }

        // Per-sample detail stays at debug so the info stream carries only transitions.
        var sampleMetadata = Self.metadata(
            level: newLevel, previous: previousLevel, classification: classification, measurement: measurement
        )
        sampleMetadata["reading"] = .string(classification.level.logLabel)
        if setAside { sampleMetadata["attributed_to_own_load"] = "true" }
        CotabbyLogger.runtime.debug("System load sample", metadata: sampleMetadata)
        logSettlingChange(from: previousSettling)
        publish(newLevel, from: previousLevel, classification: classification, measurement: measurement)
        logBackoffChange(from: previousBackoff)

        guard !hasVerdict else { return }
        launchSamples.append(sample)
        if SystemLoadPolicy.isStrainedAtRest(measurement) { isStrainedAtLaunch = true }
        switch launchVerdict(measurement: measurement, classification: classification, at: sample.timestamp) {
        case .hold: break
        case .release: resolveVerdict()
        case .bound: releaseLaunchAtBound()
        }
    }

    private enum LaunchVerdict { case hold, release, bound }

    /// Whether the readings so far settle what launch may load. A reading without rates says
    /// nothing about now, so it never settles it; busy (CPU) never holds launch, as it unloads
    /// nothing.
    private func launchVerdict(
        measurement: SystemLoadMeasurement,
        classification: SystemLoadPolicy.Classification,
        at time: Date
    ) -> LaunchVerdict {
        let start = firstSampleAt ?? time
        firstSampleAt = start
        if time.timeIntervalSince(start) >= Self.launchVerdictMaximumWaitSeconds { return .bound }
        guard measurement.compressionBytesPerSecond != nil else { return .hold }
        let isPressure = classification.level >= .memoryShort
        if isPressure { sawMemoryPressure = true }
        // A committed step down is a verdict, unless the latest reading is a memory level heavier
        // than it: mixed readings (short, busy, short) can settle the tracker on the lightest of
        // them, and releasing then would load the user's full model only for the next readings to
        // step it down and swap it out.
        if tracker.level > .normal {
            return isPressure && classification.level > tracker.level ? .hold : .release
        }
        guard !isPressure else { return .hold }
        // A healthy Mac (no strain at rest, no pressure seen) is released by its first look.
        guard isStrainedAtLaunch || sawMemoryPressure else { return .release }
        // Otherwise the latest quiet reading is not enough: the rates over the last window of at
        // least the step-down span must be calm too, so a burst between quiet readings counts. A
        // login spike that ended releases once the window has moved past it.
        guard let window = launchWindowClassification() else { return .hold }
        return window.level < .memoryShort ? .release : .hold
    }

    /// The classification of the rates from the newest launch sample at least the step-down span
    /// old to the latest one: one window, so quiet readings between bursts do not hide them. Nil
    /// until the samples span that long.
    private func launchWindowClassification() -> SystemLoadPolicy.Classification? {
        guard let latest = launchSamples.last,
              let anchor = launchSamples.last(where: {
                  latest.timestamp.timeIntervalSince($0.timestamp) >= SystemLoadTracker.minimumStepDownSpanSeconds
              }) else { return nil }
        let window = SystemLoadMeasurement(current: latest, previous: anchor)
        guard window.compressionBytesPerSecond != nil else { return nil }
        return SystemLoadPolicy.classify(window)
    }

    /// Ends the launch hold at its bound. It never waits longer, but it does not release on the
    /// lightest reading either: when the rates over the last window show memory pressure, the
    /// level steps down to it first, so what launch loads is the fallback, not the full model.
    private func releaseLaunchAtBound() {
        if let window = launchWindowClassification(), window.level >= .memoryShort, let latest = launchSamples.last {
            let previousLevel = tracker.level
            let newLevel = tracker.stepDown(to: window.level, at: latest.timestamp)
            publish(newLevel, from: previousLevel, classification: window, measurement: lastMeasurement)
        }
        resolveVerdict()
    }

    private func publish(
        _ newLevel: SystemLoadLevel,
        from previousLevel: SystemLoadLevel,
        classification: SystemLoadPolicy.Classification?,
        measurement: SystemLoadMeasurement?
    ) {
        guard newLevel != level else { return }
        CotabbyLogger.runtime.info(
            "System load changed to \(newLevel.logLabel)",
            metadata: Self.metadata(
                level: newLevel, previous: previousLevel, classification: classification, measurement: measurement
            )
        )
        level = newLevel
    }

    /// Logs the tracker's recovery backoff when a reading changed it: doubled (or, at the cap,
    /// counted) by a recovery that its own reload undid, or cleared by one that held. Info, like
    /// level changes, because it explains why a calm Mac is still waiting for its model.
    private func logBackoffChange(from previous: (calmSeconds: TimeInterval, failed: Int)) {
        guard tracker.recoveryCalmSeconds != previous.calmSeconds || tracker.failedRecoveries != previous.failed else {
            return
        }
        CotabbyLogger.runtime.info(
            "System load recovery now needs \(Int(tracker.recoveryCalmSeconds)) s of calm",
            metadata: [
                "stage": "system-load",
                "level": .string(tracker.level.logLabel),
                "recovery_calm_s": .stringConvertible(Int(tracker.recoveryCalmSeconds)),
                "previous_recovery_calm_s": .stringConvertible(Int(previous.calmSeconds)),
                "failed_recoveries": .stringConvertible(tracker.failedRecoveries)
            ]
        )
    }

    /// Logs a settling window opening or closing, at info like level changes: it explains why a
    /// Mac compressing hard kept its model. A window closes lazily, on the first reading or load
    /// event at or after its end, so the close line comes up to one sample late; it carries the
    /// window's own times. Extending an open window (a further load inside it) logs nothing.
    private func logSettlingChange(from before: SystemLoadTracker.OwnLoadSettling?) {
        let after = tracker.ownLoadSettling
        guard before?.openedAt != after?.openedAt else { return }
        if let before {
            CotabbyLogger.runtime.info(
                "System load: Cotabby's own model load has settled; \(setAsideReadings) reading(s) were set aside",
                metadata: [
                    "stage": "system-load",
                    "level": .string(tracker.level.logLabel),
                    "settling": "ended",
                    "settling_window_s": .string(String(format: "%.1f", before.closesAt.timeIntervalSince(before.openedAt))),
                    "set_aside_readings": .stringConvertible(setAsideReadings),
                    "peak_set_aside_compression_mb_s": .string(String(format: "%.1f", setAsidePeakCompression / 1_048_576))
                ]
            )
            setAsideReadings = 0
            setAsidePeakCompression = 0
        }
        if after != nil {
            CotabbyLogger.runtime.info(
                "System load: setting memory pressure aside while Cotabby's own model load settles",
                metadata: [
                    "stage": "system-load",
                    "level": .string(tracker.level.logLabel),
                    "settling": "started",
                    "settling_after_load_s": .stringConvertible(Int(SystemLoadTracker.ownLoadSettlingSeconds)),
                    "maximum_load_s": .stringConvertible(Int(SystemLoadTracker.maximumOwnLoadSeconds))
                ]
            )
        }
    }

    private func resolveVerdict() {
        hasVerdict = true
        launchSamples = []
        let waiters = verdictWaiters
        verdictWaiters = []
        for waiter in waiters { waiter.resume() }
    }

    /// The structured fields for `stage == "system-load"` lines; `jq` can filter on any of them.
    private static func metadata(
        level: SystemLoadLevel,
        previous: SystemLoadLevel,
        classification: SystemLoadPolicy.Classification?,
        measurement: SystemLoadMeasurement?
    ) -> Logger.Metadata {
        var metadata: Logger.Metadata = [
            "stage": "system-load",
            "level": .string(level.logLabel),
            "previous_level": .string(previous.logLabel)
        ]
        if let classification { metadata["reason"] = .string(classification.reason) }
        guard let measurement else { return metadata }
        metadata["available_mb"] = .stringConvertible(Int(Double(measurement.availableBytes) / 1_048_576))
        metadata["compressor_pct"] = .stringConvertible(Int((measurement.compressorShare * 100).rounded()))
        if let rate = measurement.compressionBytesPerSecond {
            metadata["compression_mb_s"] = .string(String(format: "%.1f", rate / 1_048_576))
        }
        if let rate = measurement.swapoutBytesPerSecond {
            metadata["swap_rate_mb_s"] = .string(String(format: "%.1f", rate / 1_048_576))
        }
        if let idle = measurement.cpuIdleShare {
            metadata["cpu_idle_pct"] = .stringConvertible(Int((idle * 100).rounded()))
        }
        if let swap = measurement.swapUsedShare {
            metadata["swap_used_pct"] = .stringConvertible(Int((swap * 100).rounded()))
        }
        return metadata
    }
}
