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
/// - The compressor's share of RAM says how much room is left to fight with, so it sharpens the rate
///   thresholds. A big compressor that has stopped growing is history (it shrinks only as pages are
///   touched again), so on its own it is no load at all.
/// - Every level above normal therefore needs an active signal: a rate, or a saturated CPU. Static
///   facts (a big compressor, little free memory) never step the level down; a Mac that merely
///   has little free memory is not slowed by Cotabby holding a model it already holds.
/// - Available memory (free, speculative, purgeable, half the file cache) against what the selected
///   model still needs to load is only a brake on recovery (`SystemLoadTracker`): a model is not
///   reloaded into a Mac that cannot hold it, for at most `maximumRoomHoldSeconds`.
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

    /// The compressor share above which steady compression makes memory short.
    static let shortCompressorShare = 0.20
    /// Steady compression rate that, with that compressor, makes memory short (about 500 pages/s).
    static let shortCompressionBytesPerSecond = 8 * mebibyte
    /// Any sustained swapping at this rate makes memory short.
    static let shortSwapoutBytesPerSecond = 4 * mebibyte

    // MARK: Busy

    /// Compression at this rate (about 128 pages/s) is the start of memory pressure.
    static let busyCompressionBytesPerSecond = 2 * mebibyte
    /// Swapping out at this rate (about 64 pages/s) is the start of memory pressure.
    static let busySwapoutBytesPerSecond = 1 * mebibyte
    /// Below this idle share across all cores the CPU is saturated (80% or more in use).
    static let busyCPUIdleShare = 0.20

    /// Classifies one measurement. Only active signals (rates, CPU saturation) raise the level; a
    /// measurement without rates (the first after sampling starts) is normal: it is no evidence of
    /// anything happening now.
    static func classify(_ measurement: SystemLoadMeasurement) -> Classification {
        let compressor = measurement.compressorShare
        let compression = measurement.compressionBytesPerSecond ?? 0
        let swapout = measurement.swapoutBytesPerSecond ?? 0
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

        if let idle = measurement.cpuIdleShare, idle < busyCPUIdleShare {
            return Classification(level: .busy, reason: "CPU \(percent(1 - idle)) in use; \(facts)")
        }
        if compression >= busyCompressionBytesPerSecond {
            return Classification(level: .busy, reason: "compressing \(megabytes(compression))/s; \(facts)")
        }
        if swapout >= busySwapoutBytesPerSecond {
            return Classification(level: .busy, reason: "swapping out \(megabytes(swapout))/s; \(facts)")
        }
        return Classification(level: .normal, reason: facts)
    }

    /// Whether a measurement is an emergency that no attribution may set aside: writing to swap at
    /// the severe rate. That is real paging to disk, which slows every app on the Mac whoever caused
    /// it, so it steps the level down even while Cotabby's own model load settles
    /// (`SystemLoadTracker.ownLoadSettling`). Compression alone, however fast, is not an emergency:
    /// it is how the kernel makes room for a freshly mapped model, and it ends once the room is made.
    static func isEmergency(_ measurement: SystemLoadMeasurement) -> Bool {
        (measurement.swapoutBytesPerSecond ?? 0) >= severeSwapoutBytesPerSecond
    }

    /// Swap this full counts as strain at rest (with `isStrainedAtRest`).
    static let strainedSwapUsedShare = 0.5

    /// Launch only: whether the memory system already carries strain from earlier work, a
    /// compressor at the memory-short share or swap mostly used. These are static facts, history
    /// rather than pressure now, so they never step the level down; they only make launch look at
    /// the rates for longer before it allows a model load (`SystemLoadMonitor`). Such a Mac can
    /// read 0 MB/s over a two-second window between bursts of 100 to 200 MB/s (session s963).
    static func isStrainedAtRest(_ measurement: SystemLoadMeasurement) -> Bool {
        measurement.compressorShare >= shortCompressorShare
            || (measurement.swapUsedShare ?? 0) >= strainedSwapUsedShare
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

/// Bytes the local model still needs to load at each level Cotabby can recover to, on top of the
/// model the runtime holds now. The memory-short step can load a different (smaller) model than the
/// user's own, so recovery into it is measured against that model, not the user's.
/// Computed by `SystemLoadFallbackPolicy.modelNeeds`; zero means nothing to load.
nonisolated struct SystemLoadModelNeeds: Equatable, Sendable {
    /// At `normal` and `busy`: the user's own model.
    var userModelBytes: UInt64 = 0
    /// At `memoryShort`: what the fallback loads there (usually a smaller model).
    var memoryShortBytes: UInt64 = 0

    static let nothing = SystemLoadModelNeeds()
}

/// Whether the memory available covers what a level would load: the one input `SystemLoadTracker`
/// takes besides the readings. A value, so the tracker stays pure.
nonisolated struct SystemLoadModelRoom: Equatable, Sendable {
    var forUserModel: Bool
    var forMemoryShortModel: Bool

    /// Room for everything (nothing to load, or plenty of memory).
    static let ample = SystemLoadModelRoom(forUserModel: true, forMemoryShortModel: true)
    /// Room for nothing.
    static let tight = SystemLoadModelRoom(forUserModel: false, forMemoryShortModel: false)

    init(forUserModel: Bool, forMemoryShortModel: Bool) {
        self.forUserModel = forUserModel
        self.forMemoryShortModel = forMemoryShortModel
    }

    init(needs: SystemLoadModelNeeds, availableBytes: UInt64) {
        forUserModel = availableBytes >= needs.userModelBytes
        forMemoryShortModel = availableBytes >= needs.memoryShortBytes
    }

    /// Whether moving to `level` would load a model that fits.
    func covers(_ level: SystemLoadLevel) -> Bool {
        level >= .memoryShort ? forMemoryShortModel : forUserModel
    }
}

/// Turns a stream of classified readings into the level Cotabby acts on, with hysteresis.
///
/// Stepping down (to a heavier load) is prompt but never on one reading, nor on a few seconds of
/// readings: it needs `stepDownReadings` readings heavier than the current level among the recent
/// ones (the last `stepDownLookbackReadings`), spanning at least `minimumStepDownSpanSeconds` from
/// the first of them to the latest, and goes to the lightest of the heavy readings in the last such
/// span. The heavy readings need not be in a row: compression on a strained Mac comes in bursts, and
/// a sampler 15 s apart can read severe, quiet, severe, quiet for as long as the bursts last, which
/// a rule of readings in a row would never step down on. At the steady cadence that is two heavy
/// readings among the last four (a minute of readings); the readings two seconds apart at launch
/// cannot step down by themselves, so a few seconds of compression at login is not taken for a
/// thrashing Mac. The threshold is checked on timestamps, so a reading that arrives early never
/// needs a third.
///
/// Stepping back up waits until every reading for `recoveryWindowSeconds` has been lighter than the
/// current level, then moves to the heaviest level seen in that window. Each step up can reload a
/// model, which on a loaded Mac is itself expensive, so recovery is slow on purpose; any reading
/// that is not lighter, even one alone between quiet ones, restarts it. The two rules are
/// deliberately lopsided: pressure counts when it recurs, calm only when it is unbroken.
///
/// Recovery out of a memory step is also braked by room for the model (`SystemLoadModelRoom`,
/// whether what is available covers what the target level would load: the user's model when
/// recovering to normal or busy, the smaller fallback model when recovering from a full memory to
/// the short step): no reload into a Mac that cannot hold it. The brake is bounded: after
/// `maximumRoomHoldSeconds` of readings in a row that were all normal (no active pressure at all),
/// recovery goes ahead anyway, so a Mac that simply has little free memory is not held on the
/// fallback forever. That run is counted on its own, so busy readings earlier in a calm stretch
/// delay the waiver but cannot cancel it. Room never steps the level down.
///
/// Recovery out of a memory step backs off when it keeps being undone. On a Mac that is strained at
/// rest, the recovery's own reload (gigabytes made resident) forces the kernel to compress, which
/// reads as the pressure that steps the level straight back down: observed as a 6.2 GB load and
/// unload every six minutes all night. A step back into a memory step whose pressure began within
/// `failedRecoveryWindowSeconds` of such a recovery is a failed recovery, and each one doubles the
/// calm the next recovery needs (`recoveryCalmSeconds`, from `recoveryWindowSeconds` up to
/// `maximumRecoveryWindowSeconds`). A recovery that lasts `heldRecoverySeconds` without being undone
/// clears the backoff. Timing is the attribution: the load's own burst is set aside (below), so what
/// this catches is pressure that begins soon after the load has settled, and an unrelated burst
/// that happens to follow a reload only costs one doubling, which the next recovery that holds
/// gives back. Recoveries out of `busy` load nothing and are never judged.
///
/// Cotabby's own model loads are not evidence against the Mac. Mapping a 6.2 GB model into a Mac
/// whose memory is already compressed makes the kernel compress for half a minute to make room
/// (build s967: 526 MB/s 9 s after the load), which reads exactly like the thrashing the memory
/// steps exist for; unloading on it throws away a cost already paid and guarantees the next load
/// pays it again. So while a load of Cotabby's own runs, and for `ownLoadSettlingSeconds` after it
/// finishes (`noteOwnLoad`), memory readings are set aside: they are neither evidence for a step
/// down nor calm for a recovery. The window opens a fresh look back, so readings from before the
/// load never combine with readings after it, and pressure that outlasts the window (another
/// app's, such as a VM's) steps down by the usual rule on fresh readings. It is bounded: a load
/// still running after `maximumOwnLoadSeconds` stops shielding the readings, no window outlives
/// `maximumOwnLoadWindowSeconds`, and swapping out at the severe rate (`SystemLoadPolicy.
/// isEmergency`, real paging to disk rather than compression) is never set aside. Every load goes
/// on trial like a recovery, measured from the window's close, so the backoff above remains the
/// safety net for loads whose cost outlasts the window.
///
/// A gap longer than `maximumReadingGapSeconds` (the Mac slept, sampling was off) forgets the
/// unconfirmed evidence on both sides: readings across a sleep are not consecutive. The level itself
/// stays, so a Mac that went to sleep thrashing is not treated as healthy on waking; so does the
/// recovery backoff, which is the Mac's history rather than evidence about now.
///
/// A value type owned by `SystemLoadMonitor`, mutated only on the main actor.
nonisolated struct SystemLoadTracker: Equatable, Sendable {
    /// Readings heavier than the level needed to step down, not necessarily in a row.
    static let stepDownReadings = 2
    /// How many of the latest readings the step down looks among: a minute at the steady cadence,
    /// so two heavy readings with one or two quiet ones between them count, and one heavy reading
    /// a minute does not. When readings come faster than that (launch), the look back also reaches
    /// to the newest reading `minimumStepDownSpanSeconds` old, so the span can always be met.
    static let stepDownLookbackReadings = 4
    /// How long those readings must span. Safely below the 15 s steady cadence, so two consecutive
    /// steady readings qualify even when the timer fires a little early (a sleep is never exact),
    /// and well above the 2 s launch burst, so a few seconds of compression at login do not.
    static let minimumStepDownSpanSeconds: TimeInterval = 12
    /// How long every reading must stay lighter before the level steps up, while no recovery has
    /// been undone (`recoveryCalmSeconds` is this, doubled per failed recovery).
    static let recoveryWindowSeconds: TimeInterval = 300
    /// A step back into a memory step whose pressure began this soon after a recovery out of one
    /// undoes that recovery. Overnight the reload's compression came 16 s after the recovery and
    /// stepped down 31 s after it; two minutes leaves room for a slower load.
    static let failedRecoveryWindowSeconds: TimeInterval = 120
    /// The most calm the recovery backoff asks for, so a Mac that keeps failing still gets its model
    /// back once an hour of calm says the reload might hold.
    static let maximumRecoveryWindowSeconds: TimeInterval = 3_600
    /// A recovery out of a memory step that lasts this long without being undone clears the backoff.
    static let heldRecoverySeconds: TimeInterval = 900
    /// The longest recovery from a memory step waits for room for the model, once nothing presses.
    static let maximumRoomHoldSeconds: TimeInterval = 900
    /// A longer silence between readings breaks the evidence.
    static let maximumReadingGapSeconds: TimeInterval = 90
    /// How long after Cotabby's own model load finishes its memory readings stay set aside. Build
    /// s967's launch loaded 6.2 GB in 6 s and the kernel then compressed at 526, 276 and 102 MB/s in
    /// the readings 9, 24 and 39 s after the load, and 0 at 55 s; the overnight reloads compressed
    /// at about 110 MB/s for 30 s. 45 s covers three readings at the 15 s cadence. A reading just
    /// past it can still measure the tail of the burst, but alone it is not sustained.
    static let ownLoadSettlingSeconds: TimeInterval = 45
    /// A load still running this long after it began stops shielding the readings: the 6.2 GB
    /// model loads in seconds, so a minute means the Mac itself is struggling.
    static let maximumOwnLoadSeconds: TimeInterval = 60
    /// No settling window lasts longer than this after it opened, however many loads follow each
    /// other inside it.
    static let maximumOwnLoadWindowSeconds: TimeInterval = maximumOwnLoadSeconds + ownLoadSettlingSeconds

    private struct Reading: Equatable, Sendable {
        var level: SystemLoadLevel
        var time: Date
    }

    private(set) var level: SystemLoadLevel = .normal
    /// When `level` was entered (the first reading for the initial level).
    private(set) var levelSince: Date?
    /// The latest readings of every level, oldest first: the step down's look back
    /// (`stepDownLookbackReadings`, see `remember`). Which of them are heavier is judged against
    /// the level at the time of asking, so after a step down the readings still heavier than the
    /// new level are already evidence for the next one.
    private var recentReadings: [Reading] = []
    private var lastReadingAt: Date?
    /// When the current run of readings lighter than `level` began; nil when the last reading was
    /// not lighter.
    private var calmSince: Date?
    /// The heaviest reading in that run, which is where a step up lands.
    private var calmCeiling: SystemLoadLevel = .normal
    /// When the current run of normal readings began; nil when the last reading was not normal.
    /// Only the room waiver reads it. Kept apart from `calmSince`/`calmCeiling` because those
    /// describe the whole calm run, where one busy reading would hold the ceiling above normal
    /// for as long as the run lasts.
    private var normalSince: Date?
    /// The calm the next recovery needs: `recoveryWindowSeconds`, doubled for each failed recovery
    /// since the last one that held, up to `maximumRecoveryWindowSeconds`.
    private(set) var recoveryCalmSeconds: TimeInterval = Self.recoveryWindowSeconds
    /// Failed recoveries since the last one that held, for the logs.
    private(set) var failedRecoveries = 0
    /// When the latest recovery out of a memory step (or the close of the latest own load's
    /// settling window) happened, while it is still on trial: until the next step back into a
    /// memory step judges it, or it has held for `heldRecoverySeconds`.
    private var recoveryOnTrialSince: Date?

    /// A settling window: the time around one of Cotabby's own model loads (or several in a row)
    /// whose memory readings are the load's own cost rather than the Mac's state.
    struct OwnLoadSettling: Equatable, Sendable {
        /// When the first load of the window began.
        var openedAt: Date
        /// When the load running now began; nil once it finished.
        var loadStartedAt: Date?
        /// When the latest load finished; nil while the first is still running.
        var finishedAt: Date?

        /// When the window closes: `ownLoadSettlingSeconds` after the latest load finished, or
        /// `maximumOwnLoadSeconds` after a load still running began, and never later than
        /// `maximumOwnLoadWindowSeconds` after the window opened.
        var closesAt: Date {
            let own = loadStartedAt.map { $0.addingTimeInterval(SystemLoadTracker.maximumOwnLoadSeconds) }
                ?? (finishedAt ?? openedAt).addingTimeInterval(SystemLoadTracker.ownLoadSettlingSeconds)
            return min(own, openedAt.addingTimeInterval(SystemLoadTracker.maximumOwnLoadWindowSeconds))
        }
    }

    /// The settling window open now, if any (`noteOwnLoad`).
    private(set) var ownLoadSettling: OwnLoadSettling?
    /// Whether the latest reading was set aside as the cost of Cotabby's own load, for the logs.
    private(set) var lastReadingWasSetAside = false

    init() {}

    /// Cotabby began (`inProgress` true) or finished loading a model of its own: the local llama
    /// model or memory's embedding model. Called on every change, at the time it happened.
    ///
    /// A load opens a settling window unless one is open already, in which case it extends it. On
    /// opening, two things change, because the load changes the situation the evidence described:
    /// - The step down's look back starts over, so a heavy reading from before the load can never
    ///   combine with one after it.
    /// - The load goes on trial like a recovery does (below a full memory, where there is still a
    ///   heavier step it can be undone into). Until the window closes the trial runs from its
    ///   start, so a step down forced during the window (an emergency) still counts as a failure;
    ///   when it closes the trial restarts from the close, so the failure window and the clock for
    ///   a recovery that held are both measured from the moment the load's own cost was paid.
    /// A finish after the window already closed (a load that took longer than
    /// `maximumOwnLoadSeconds`) changes nothing: such a load gets no settling.
    mutating func noteOwnLoad(inProgress: Bool, at time: Date) {
        closeOwnLoadSettlingIfDue(at: time)
        if inProgress {
            if var settling = ownLoadSettling {
                if settling.loadStartedAt == nil { settling.loadStartedAt = time }
                ownLoadSettling = settling
            } else {
                ownLoadSettling = OwnLoadSettling(openedAt: time, loadStartedAt: time)
                recentReadings.removeAll()
                if level < .memorySevere { recoveryOnTrialSince = time }
            }
        } else if var settling = ownLoadSettling, settling.loadStartedAt != nil {
            settling.loadStartedAt = nil
            settling.finishedAt = time
            ownLoadSettling = settling
        }
    }

    /// Closes the settling window once `time` has reached its end, and moves a running trial to
    /// that end (see `noteOwnLoad`). Called first by every input, so the window closes on the
    /// first reading or load event at or after its end.
    private mutating func closeOwnLoadSettlingIfDue(at time: Date) {
        guard let settling = ownLoadSettling, time >= settling.closesAt else { return }
        ownLoadSettling = nil
        // No trial here means a step into a memory step during the window has already judged it.
        if recoveryOnTrialSince != nil, level < .memorySevere { recoveryOnTrialSince = settling.closesAt }
    }

    /// Folds in one reading and returns the level to act on. `room` says whether the memory
    /// available covers what each level would load; it only brakes recovery. `isEmergency`
    /// (`SystemLoadPolicy.isEmergency`) keeps a memory reading from being set aside while
    /// Cotabby's own load settles.
    @discardableResult
    mutating func record(
        _ reading: SystemLoadLevel, at time: Date, room: SystemLoadModelRoom = .ample, isEmergency: Bool = false
    ) -> SystemLoadLevel {
        closeOwnLoadSettlingIfDue(at: time)
        lastReadingWasSetAside = false
        if let last = lastReadingAt,
           time < last || time.timeIntervalSince(last) > Self.maximumReadingGapSeconds {
            recentReadings.removeAll()
            calmSince = nil
            calmCeiling = .normal
            normalSince = nil
        }
        lastReadingAt = time
        if levelSince == nil { levelSince = time }
        if let since = recoveryOnTrialSince, time.timeIntervalSince(since) >= Self.heldRecoverySeconds {
            // The recovery held: whatever failed before it, the Mac can carry the model now.
            recoveryOnTrialSince = nil
            failedRecoveries = 0
            recoveryCalmSeconds = Self.recoveryWindowSeconds
        }

        // A memory reading while Cotabby's own load settles is that load's cost, not the Mac's
        // state: neither evidence for a step down nor calm. It breaks the calm runs (the time it
        // covers was not calm) and is otherwise forgotten. Busy readings (CPU) and emergencies are
        // recorded as usual: busy unloads nothing, and an emergency is not the load's to excuse.
        if ownLoadSettling != nil, reading >= .memoryShort, !isEmergency {
            lastReadingWasSetAside = true
            normalSince = nil
            calmSince = nil
            calmCeiling = .normal
            return level
        }

        if reading == .normal {
            if normalSince == nil { normalSince = time }
        } else {
            normalSince = nil
        }
        remember(Reading(level: reading, time: time))

        // Only a heavy reading can complete the evidence for a step down: on a quiet one the level
        // stays where it is, and a step down then would be a reading late.
        if reading > level, let target = sustainedStepDown(at: time) {
            move(to: target, at: time, pressureSince: pressureOnset(at: time))
            return level
        }

        if reading < level {
            if let since = calmSince {
                calmCeiling = max(calmCeiling, reading)
                let calmFor = time.timeIntervalSince(since)
                if calmFor >= recoveryCalmSeconds, mayRecover(at: time, room: room) {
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

    /// Keeps the step down's look back: the last `stepDownLookbackReadings` readings, and further
    /// back only as far as the newest reading at least `minimumStepDownSpanSeconds` old. At the
    /// steady cadence the count is the bound (four readings span 45 s); while readings come seconds
    /// apart at launch the span is, so a run of heavy readings that lasts 12 s is never cut short
    /// by the count. The oldest reading goes once the next one is already old enough to start a
    /// span on its own, since the span reaches back only to the newest such reading.
    private mutating func remember(_ reading: Reading) {
        recentReadings.append(reading)
        while recentReadings.count > Self.stepDownLookbackReadings,
              reading.time.timeIntervalSince(recentReadings[1].time) >= Self.minimumStepDownSpanSeconds {
            recentReadings.removeFirst()
        }
    }

    /// The level to step down to, when the heavier readings in the look back are sustained: enough
    /// of them, spanning enough time. Quiet readings between them do not break the evidence. The
    /// lightest heavy reading of the most recent span decides, so one spike inside the span does
    /// not pull the level past what the rest of it showed.
    private func sustainedStepDown(at time: Date) -> SystemLoadLevel? {
        let heavier = recentReadings.filter { $0.level > level }
        // The span reaches back to the newest heavy reading at least `minimumStepDownSpanSeconds` old.
        guard let spanStart = heavier.lastIndex(where: {
            time.timeIntervalSince($0.time) >= Self.minimumStepDownSpanSeconds
        }), heavier.count - spanStart >= Self.stepDownReadings else { return nil }
        return heavier[spanStart...].map(\.level).min()
    }

    /// When the pressure behind a step down began: the first heavy reading in the look back since
    /// the recovery on trial (or at all, without one). A failed recovery is judged on this rather
    /// than on when the step down was confirmed, because heavy readings that are not in a row can
    /// take a minute to confirm a load that began seconds after the reload.
    private func pressureOnset(at time: Date) -> Date {
        let since = recoveryOnTrialSince ?? .distantPast
        return recentReadings.first { $0.level > level && $0.time >= since }?.time ?? time
    }

    /// Whether a recovery due by the window may go ahead. Leaving `busy` loads nothing, so only a
    /// memory step waits for room for what its target level loads, and that wait ends once the
    /// readings have been normal for `maximumRoomHoldSeconds` in a row.
    private func mayRecover(at time: Date, room: SystemLoadModelRoom) -> Bool {
        guard level >= .memoryShort, !room.covers(calmCeiling) else { return true }
        guard let normalSince else { return false }
        return time.timeIntervalSince(normalSince) >= Self.maximumRoomHoldSeconds
    }

    /// Moves the level down to `target` when that is heavier, never up. Used once, by the launch
    /// hold's bound: when the hold ends, the rates over its last `minimumStepDownSpanSeconds` or
    /// more decide, even if single readings in between were quiet. That is the same span a normal
    /// step down needs, measured as one window instead of reading by reading.
    @discardableResult
    mutating func stepDown(to target: SystemLoadLevel, at time: Date) -> SystemLoadLevel {
        if levelSince == nil { levelSince = time }
        if target > level { move(to: target, at: time) }
        return level
    }

    /// Forgets everything: used when sampling stops (tuning turned off), so the next start does not
    /// act on an old level.
    mutating func reset() {
        self = SystemLoadTracker()
    }

    /// Moves to `newLevel` and keeps the recovery backoff's books. `pressureSince` is when the
    /// evidence for a step down began (the step itself when there is no reading behind it, as at
    /// the launch bound).
    private mutating func move(to newLevel: SystemLoadLevel, at time: Date, pressureSince: Date? = nil) {
        if newLevel < level {
            // Leaving a memory step reloads a model (the user's, or the smaller one at the short
            // step), so that recovery goes on trial; leaving busy loads nothing.
            if level >= .memoryShort { recoveryOnTrialSince = time }
        } else if newLevel >= .memoryShort, let since = recoveryOnTrialSince {
            // The first step back into a memory step after a recovery judges it, failed or not. A
            // step to busy unloads nothing, so it leaves the recovery on trial.
            recoveryOnTrialSince = nil
            if (pressureSince ?? time).timeIntervalSince(since) <= Self.failedRecoveryWindowSeconds {
                failedRecoveries += 1
                recoveryCalmSeconds = min(recoveryCalmSeconds * 2, Self.maximumRecoveryWindowSeconds)
            }
        }
        level = newLevel
        levelSince = time
        // `recentReadings` is kept as it is: the readings still heavier than the new level are
        // already evidence for the next step, so two readings at severe after one at short step to
        // short and then on to severe without starting over.
        calmSince = nil
        calmCeiling = .normal
    }
}
