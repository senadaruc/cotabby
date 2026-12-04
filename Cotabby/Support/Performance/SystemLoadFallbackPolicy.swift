import Foundation

/// File overview:
/// Decides what Cotabby runs instead of the user's own engine and model while the Mac is loaded:
/// nothing different while it is busy, a smaller local model while memory is short, and Apple
/// Intelligence with every local model unloaded while memory is full.
///
/// Why a pure policy: the inputs (the load level, the tuning mode, the user's engine and model, the
/// installed models with their sizes, whether Apple Intelligence can answer) are all values that
/// live elsewhere, and the decision is a handful of rules the Performance pane has to explain in
/// plain words. `SystemLoadFallbackController` gathers the inputs and applies the decision; every
/// branch here has a unit test.
///
/// The decision is an effective override only. It never names a setting to write: the user's saved
/// engine and model stay as they chose them, and when the level recovers, the decision becomes
/// `.none` and their own selection comes back.

/// What to run instead of the user's selection. `.none` means "exactly what the user chose".
struct SystemLoadFallbackDecision: Equatable, Sendable {
    /// The engine to generate with instead of the user's, or nil to keep theirs.
    var engineOverride: SuggestionEngineKind?
    /// The local GGUF to load instead of the user's, or nil to keep theirs.
    var modelOverrideFilename: String?
    /// Unload the local llama model and refuse to load one until memory recovers.
    var suspendsLocalModel = false
    /// Unload conversation memory's embedding model (memory search and indexing pause).
    var suspendsMemoryEngine = false
    /// Plain-language reason for the Performance pane, the tuner's reasons and the logs; nil when
    /// nothing is overridden.
    var reason: String?

    static let none = SystemLoadFallbackDecision()
}

enum SystemLoadFallbackPolicy {
    /// One GGUF the llama runtime could load, with its size on disk (a fair stand-in for the memory
    /// its weights take once mapped).
    struct InstalledModel: Equatable, Sendable {
        var filename: String
        var sizeBytes: UInt64
    }

    struct Input: Equatable {
        /// The level from `SystemLoadTracker`, before the mode is applied.
        var level: SystemLoadLevel
        var mode: PerformanceTuningMode
        /// The engine and model the user chose (saved settings, never an override).
        var selectedEngine: SuggestionEngineKind
        var selectedModelFilename: String?
        var installedModels: [InstalledModel]
        /// Apple Intelligence can answer on this Mac, and has not refused the user's language
        /// during this episode of memory pressure.
        var isAppleIntelligenceAvailable: Bool
    }

    /// The level a mode reacts to: Off reacts to none, Max Quality only to a full memory (losing the
    /// chosen model is the one thing it promises to avoid until there is no choice), and Balanced and
    /// Battery Saver to every step.
    static func reactingLevel(_ level: SystemLoadLevel, mode: PerformanceTuningMode) -> SystemLoadLevel {
        switch mode {
        case .off: return .normal
        case .maxQuality: return level == .memorySevere ? .memorySevere : .normal
        case .balanced, .batterySaver: return level
        }
    }

    static func decide(_ input: Input) -> SystemLoadFallbackDecision {
        switch reactingLevel(input.level, mode: input.mode) {
        case .normal, .busy:
            // Busy keeps the model; the tuner's hold-back (debounce, screen text, predict-ahead,
            // memory lookups, a shorter fit) is the whole reaction.
            return .none
        case .memoryShort:
            // Only the local llama model's memory is Cotabby's to give back here. Apple
            // Intelligence's model is the system's; an endpoint or MLX server is out of scope.
            guard input.selectedEngine == .llamaOpenSource else { return .none }
            guard let smaller = smallerModel(than: input.selectedModelFilename, among: input.installedModels) else {
                return SystemLoadFallbackDecision(reason: "Memory is short: no smaller model installed")
            }
            return SystemLoadFallbackDecision(
                modelOverrideFilename: smaller.filename,
                reason: "Memory is short: using a smaller model (\(displayName(smaller.filename)))"
            )
        case .memorySevere:
            return severeDecision(input)
        }
    }

    private static func severeDecision(_ input: Input) -> SystemLoadFallbackDecision {
        guard input.selectedEngine == .llamaOpenSource else {
            // Another engine keeps answering; whatever local model it kept loaded (the Apple
            // language fallback's, a rewrite's) and the embedding model go.
            return SystemLoadFallbackDecision(
                suspendsLocalModel: true, suspendsMemoryEngine: true,
                reason: "Memory is full: local models unloaded"
            )
        }
        if input.isAppleIntelligenceAvailable {
            return SystemLoadFallbackDecision(
                engineOverride: .appleIntelligence, suspendsLocalModel: true, suspendsMemoryEngine: true,
                reason: "Memory is full: using Apple Intelligence"
            )
        }
        // Without Apple Intelligence, unloading the only engine would leave the user with nothing,
        // so a full memory falls back to the memory-short step: the smallest model, kept loaded.
        // The embedding model still goes: suggestions do not need it.
        guard let smaller = smallerModel(than: input.selectedModelFilename, among: input.installedModels) else {
            return SystemLoadFallbackDecision(
                suspendsMemoryEngine: true,
                reason: "Memory is full: Apple Intelligence is unavailable and no smaller model is installed"
            )
        }
        return SystemLoadFallbackDecision(
            modelOverrideFilename: smaller.filename, suspendsMemoryEngine: true,
            reason: "Memory is full: using a smaller model (\(displayName(smaller.filename))); "
                + "Apple Intelligence is unavailable"
        )
    }

    /// The smallest installed autocomplete model that is smaller than the selected one, or nil when
    /// the selection is unknown or already the smallest. Embedding and reranker GGUFs that share a
    /// model folder (an LM Studio library) cannot complete text, so they never qualify.
    static func smallerModel(than filename: String?, among models: [InstalledModel]) -> InstalledModel? {
        guard let filename, let selected = models.first(where: { $0.filename == filename }) else { return nil }
        return models
            .filter { $0.sizeBytes < selected.sizeBytes && isCompletionModel($0.filename) }
            .min { $0.sizeBytes < $1.sizeBytes }
    }

    /// Bytes each level Cotabby can recover to would still load on top of the model the runtime
    /// holds now (`resident`, nil when nothing is loaded), from the decision that level would bring.
    /// This keeps a tight Mac from stepping back up to a model it cannot hold, and lets it step from
    /// a full memory to the short step when the smaller model that step loads fits.
    static func modelNeeds(for input: Input, residentModelFilename: String?) -> SystemLoadModelNeeds {
        func need(at level: SystemLoadLevel) -> UInt64 {
            var atLevel = input
            atLevel.level = level
            let decision = decide(atLevel)
            let engine = decision.engineOverride ?? input.selectedEngine
            guard engine == .llamaOpenSource, !decision.suspendsLocalModel else { return 0 }
            return loadBytes(
                of: decision.modelOverrideFilename ?? input.selectedModelFilename,
                resident: residentModelFilename, among: input.installedModels
            )
        }
        // Asking the decision itself keeps this in step with what each level really loads: the
        // smaller model in Balanced, the user's own when no smaller one is installed or the mode
        // (Max Quality) does not react to short memory.
        return SystemLoadModelNeeds(userModelBytes: need(at: .normal), memoryShortBytes: need(at: .memoryShort))
    }

    private static func loadBytes(of filename: String?, resident: String?, among models: [InstalledModel]) -> UInt64 {
        guard let model = models.first(where: { $0.filename == filename }) else { return 0 }
        let residentBytes = models.first { $0.filename == resident }?.sizeBytes ?? 0
        return model.sizeBytes > residentBytes ? model.sizeBytes - residentBytes : 0
    }

    static func isCompletionModel(_ filename: String) -> Bool {
        let name = filename.lowercased()
        return !name.contains("embed") && !name.contains("rerank")
    }

    /// The Performance pane's one-line status for the system load. Nil while tuning is off (the
    /// pane says so already).
    static func statusText(
        level: SystemLoadLevel,
        mode: PerformanceTuningMode,
        decision: SystemLoadFallbackDecision
    ) -> String? {
        guard mode != .off else { return nil }
        if let reason = decision.reason { return reason }
        let reacting = reactingLevel(level, mode: mode)
        if reacting < level {
            return "\(headline(for: level)); Max Quality reacts only when memory is full"
        }
        return headline(for: level)
    }

    private static func headline(for level: SystemLoadLevel) -> String {
        switch level {
        case .normal: return "Normal"
        case .busy: return "Mac is busy"
        case .memoryShort: return "Memory is short"
        case .memorySevere: return "Memory is full"
        }
    }

    /// A model filename as the pane names it: without the `.gguf` extension.
    private static func displayName(_ filename: String) -> String {
        filename.lowercased().hasSuffix(".gguf") ? String(filename.dropLast(5)) : filename
    }
}
