import Combine
import Foundation
import Logging

/// File overview:
/// Applies the system-load fallback: when the Mac's memory is short it has the llama runtime run a
/// smaller model, and when memory is full it unloads the local models and has suggestions generated
/// by Apple Intelligence, until memory recovers.
///
/// Why its own service: the decision is the pure `SystemLoadFallbackPolicy`, but its inputs live in
/// five app objects (the load monitor, the settings model, the runtime, the installed-model list,
/// Apple Intelligence's availability), and applying it touches three (the settings model's engine
/// override, the runtime's model override and load suspension, the memory engine). Keeping that
/// wiring here leaves each of those objects with one small, explicit override entry point and no
/// knowledge of the others. Built once by `CotabbyAppEnvironment`, which hands it the inputs as one
/// publisher and the three entry points as `Targets`, so tests drive it without a model or a store.
///
/// Every override is effective-only: no saved setting is written, and `.none` restores exactly the
/// user's own engine and model.
@MainActor
final class SystemLoadFallbackController: ObservableObject {
    /// The three things a decision changes, as closures so tests can record them.
    struct Targets {
        /// Sets (or with nil clears) the engine requests go to instead of the user's.
        var setEngineOverride: @MainActor (SuggestionEngineKind?) -> Void
        /// Has the llama runtime hold `model` instead of the user's (nil: theirs), and keeps every
        /// load refused with `suspendReason` while it is non-nil.
        var applyRuntime: @MainActor (_ model: String?, _ suspendReason: String?) -> Void
        /// Unloads conversation memory's engine with `reason`, or with nil lets it start again.
        var setMemorySuspension: @MainActor (_ reason: String?) -> Void
        /// The Performance pane's status line and the fallback's reason for the tuner.
        var publishStatus: @MainActor (_ statusText: String?, _ reason: String?) -> Void
        /// Whether the runtime can load `filename` right now (it is in the runtime's own model
        /// list). A smaller model is chosen only among these, so the runtime never refuses one.
        var isModelLoadable: @MainActor (_ filename: String) -> Bool = { _ in true }
    }

    /// Runs the evaluation of buffered inputs at a later point on the main actor.
    typealias Scheduler = @MainActor (@escaping @MainActor () -> Void) -> Void

    /// The next turn of the main queue. Why the fallback never decides inside an emission: its
    /// inputs are `@Published` properties (the model selection, the model list), which emit in
    /// `willSet`, before the property holds the new value, and applying a decision reads those
    /// objects' live state (the runtime's model list and selection). Deciding one turn later means
    /// every property already holds what its publisher announced, so the decision and the state it
    /// is applied to are the same state. Several emissions in one turn collapse into one decision
    /// on the latest values.
    static let nextMainQueueTurn: Scheduler = { work in
        DispatchQueue.main.async { MainActor.assumeIsolated(work) }
    }

    /// What is applied right now.
    @Published private(set) var decision: SystemLoadFallbackDecision = .none
    /// The inputs of the latest decision. Also read by the load monitor (`modelNeeds`) for the
    /// installed models' sizes, so the files are not measured again on every sample.
    private(set) var lastInput: SystemLoadFallbackPolicy.Input?

    /// The message a refused load carries (a rewrite or answer that asked for the local model).
    static let localModelSuspensionReason = "Memory is full: local models stay unloaded until it recovers"
    /// What the Memory pane shows while the embedding model is held unloaded.
    static let memorySuspensionReason = "Paused while the Mac's memory is full"

    private let targets: Targets
    private var cancellables: Set<AnyCancellable> = []
    /// Apple Intelligence refused the user's language while it stood in for the local model. It is
    /// then no fallback at all, so the rest of this episode of full memory uses the smaller local
    /// model instead. Cleared when memory leaves the full step.
    private var appleRefusedLanguage = false

    private let schedule: Scheduler
    /// The latest input not yet evaluated, and whether an evaluation is already scheduled for it.
    private var pendingInput: SystemLoadFallbackPolicy.Input?
    private var isEvaluationScheduled = false

    init(
        inputs: AnyPublisher<SystemLoadFallbackPolicy.Input, Never>,
        targets: Targets,
        schedule: Scheduler? = nil
    ) {
        self.targets = targets
        // Resolved here rather than as the default argument: default arguments are evaluated
        // outside the main actor, where the main-actor `nextMainQueueTurn` may not be read.
        self.schedule = schedule ?? Self.nextMainQueueTurn
        inputs
            .sink { [weak self] input in self?.receive(input) }
            .store(in: &cancellables)
    }

    /// The fallback's inputs as one publisher (six independent sources, hence six parameters).
    /// Each value is taken as its publisher emits it. Model sizes are measured once per model-list
    /// change, not per decision or sample.
    static func inputs( // swiftlint:disable:this function_parameter_count
        level: AnyPublisher<SystemLoadLevel, Never>,
        mode: AnyPublisher<PerformanceTuningMode, Never>,
        selectedEngine: AnyPublisher<SuggestionEngineKind, Never>,
        selectedModel: AnyPublisher<String?, Never>,
        availableModels: AnyPublisher<[RuntimeModelOption], Never>,
        appleIntelligenceAvailable: AnyPublisher<Bool, Never>
    ) -> AnyPublisher<SystemLoadFallbackPolicy.Input, Never> {
        let installed = availableModels
            .removeDuplicates()
            .map { installedModels(from: $0) }
        return Publishers.CombineLatest4(
            level,
            mode,
            selectedEngine,
            Publishers.CombineLatest3(selectedModel, installed, appleIntelligenceAvailable)
        )
        .map { level, mode, engine, rest in
            SystemLoadFallbackPolicy.Input(
                level: level, mode: mode, selectedEngine: engine, selectedModelFilename: rest.0,
                installedModels: rest.1, isAppleIntelligenceAvailable: rest.2
            )
        }
        .eraseToAnyPublisher()
    }

    private func receive(_ input: SystemLoadFallbackPolicy.Input) {
        pendingInput = input
        guard !isEvaluationScheduled else { return }
        isEvaluationScheduled = true
        schedule { [weak self] in self?.flushPendingInput() }
    }

    /// Evaluates the latest buffered input now, if there is one. The scheduled turn calls it; launch
    /// calls it directly once the load monitor's first verdict is in, so the fallback is applied
    /// before the runtime would start.
    func flushPendingInput() {
        isEvaluationScheduled = false
        guard let input = pendingInput else { return }
        pendingInput = nil
        guard input != lastInput else { return }
        evaluate(input)
    }

    /// The router saw Apple Intelligence refuse a request's language. Only meaningful while this
    /// controller has sent requests there.
    func noteAppleLanguageUnsupported() {
        guard decision.engineOverride == .appleIntelligence, !appleRefusedLanguage, let input = lastInput else { return }
        appleRefusedLanguage = true
        CotabbyLogger.runtime.info(
            "Apple Intelligence refused the language while memory is full; using a local model",
            metadata: ["stage": "system-load-fallback"]
        )
        evaluate(input)
    }

    private func evaluate(_ input: SystemLoadFallbackPolicy.Input) {
        lastInput = input
        if input.level < .memorySevere { appleRefusedLanguage = false }
        var effective = input
        effective.isAppleIntelligenceAvailable = input.isAppleIntelligenceAvailable && !appleRefusedLanguage
        // A smaller model is only ever one the runtime can load now, so the runtime never refuses
        // an override and the recorded decision is always what is actually running.
        effective.installedModels = input.installedModels.filter { targets.isModelLoadable($0.filename) }
        let next = SystemLoadFallbackPolicy.decide(effective)
        targets.publishStatus(
            SystemLoadFallbackPolicy.statusText(level: input.level, mode: input.mode, decision: next),
            next.reason
        )
        apply(next, level: input.level)
    }

    /// Applies a changed decision. The order is what keeps a transition safe:
    ///
    /// - Entering the full-memory step, the runtime is suspended and unloaded first (its in-flight
    ///   generation is cancelled and drained by the runtime's own stop), then memory's engine, and
    ///   only then are requests routed to Apple Intelligence. Nothing can load in between: every
    ///   step runs in this one main-actor turn, and the suspension refuses loads from then on.
    /// - Every other change runs the other way round: the engine is routed back first (requests to
    ///   a still-suspended runtime are refused, not loaded), then memory, then the runtime is
    ///   allowed to load again, and the app delegate starts it for the effective engine.
    private func apply(_ next: SystemLoadFallbackDecision, level: SystemLoadLevel) {
        guard next != decision else { return }
        let previous = decision
        decision = next
        CotabbyLogger.runtime.info(
            "System-load fallback: \(next.reason ?? "your own engine and model")",
            metadata: [
                "stage": "system-load-fallback",
                "level": .string(level.logLabel),
                "reason": .string(next.reason ?? ""),
                "previous_reason": .string(previous.reason ?? ""),
                "engine_override": .string(next.engineOverride?.rawValue ?? ""),
                "model_override": .string(next.modelOverrideFilename ?? ""),
                "suspends_local_model": .string("\(next.suspendsLocalModel)"),
                "suspends_memory": .string("\(next.suspendsMemoryEngine)")
            ]
        )

        let runtimeSuspension = next.suspendsLocalModel ? Self.localModelSuspensionReason : nil
        let memorySuspension = next.suspendsMemoryEngine ? Self.memorySuspensionReason : nil
        if next.suspendsLocalModel && !previous.suspendsLocalModel {
            targets.applyRuntime(next.modelOverrideFilename, runtimeSuspension)
            targets.setMemorySuspension(memorySuspension)
            targets.setEngineOverride(next.engineOverride)
        } else {
            targets.setEngineOverride(next.engineOverride)
            targets.setMemorySuspension(memorySuspension)
            targets.applyRuntime(next.modelOverrideFilename, runtimeSuspension)
        }
    }

    /// The installed models with their sizes on disk, measured when the model list changes. A file
    /// whose size cannot be read is left out: with no size it can be neither the measure of the
    /// selection nor a smaller choice.
    static func installedModels(from options: [RuntimeModelOption]) -> [SystemLoadFallbackPolicy.InstalledModel] {
        options.compactMap { option in
            let attributes = try? FileManager.default.attributesOfItem(atPath: option.url.resolvingSymlinksInPath().path)
            guard let size = (attributes?[.size] as? NSNumber)?.uint64Value, size > 0 else { return nil }
            return SystemLoadFallbackPolicy.InstalledModel(filename: option.filename, sizeBytes: size)
        }
    }
}
