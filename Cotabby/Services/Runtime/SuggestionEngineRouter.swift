import Foundation
import Logging

/// File overview:
/// Routes generation requests to the currently selected autocomplete engine.
/// This keeps engine selection in the composition/runtime layer instead of forcing
/// `SuggestionCoordinator` to know about concrete backend types.
@MainActor
final class SuggestionEngineRouter {
    private let suggestionSettings: SuggestionSettingsModel
    private let foundationModelEngine: any SuggestionGenerating
    private let llamaEngine: any SuggestionGenerating
    private let openAICompatibleEngine: any SuggestionGenerating
    private let mlxEngine: any SuggestionGenerating
    private let performanceMetricsStore: PerformanceMetricsStore
    private let qualityMetricsStore: SuggestionQualityMetricsStore
    /// Closure that returns the currently selected llama model filename (e.g. `Qwen3-0.6B-Q8_0.gguf`).
    /// A closure instead of a direct `LlamaRuntimeManager` reference keeps the router from depending
    /// on the concrete runtime type — useful for tests that want to fake the model label.
    private let llamaModelNameProvider: @MainActor () -> String?
    private let endpointModelNameProvider: @MainActor () -> String?
    /// Closure that returns the MLX model repo id the MLX engine is serving, used to key the result.
    /// Like the llama provider, a closure keeps the router from depending on the MLX service types.
    private let mlxModelNameProvider: @MainActor () -> String?
    /// Learns each model's speed from finished generations. Optional so tests that only exercise
    /// routing need not build one; `CotabbyAppEnvironment` always provides it.
    private let profileStore: ModelPerformanceProfileStore?
    /// The machine's conditions for the Recent Requests entry (battery, thermal); nil leaves those
    /// fields out. Set by `CotabbyAppEnvironment` once the conditions monitor exists.
    var conditionsProvider: @MainActor () -> PerformanceConditions? = { nil }
    /// Called when Apple Intelligence refuses a request's language or locale. The system-load
    /// fallback uses it: Apple Intelligence that cannot answer the user's language is no fallback,
    /// so a full memory then keeps a smaller local model instead. Set by `CotabbyAppEnvironment`.
    var onAppleLanguageUnsupported: (@MainActor () -> Void)?
    /// Generations running right now, whatever the engine. Background work that competes for the
    /// same GPU (conversation memory's indexing) waits while this is above zero.
    private(set) var generationsInFlight = 0

    init(
        suggestionSettings: SuggestionSettingsModel,
        foundationModelEngine: any SuggestionGenerating,
        llamaEngine: any SuggestionGenerating,
        performanceMetricsStore: PerformanceMetricsStore,
        qualityMetricsStore: SuggestionQualityMetricsStore,
        llamaModelNameProvider: @escaping @MainActor () -> String?,
        openAICompatibleEngine: (any SuggestionGenerating)? = nil,
        endpointModelNameProvider: @escaping @MainActor () -> String? = { nil },
        profileStore: ModelPerformanceProfileStore? = nil,
        mlxEngine: (any SuggestionGenerating)? = nil,
        mlxModelNameProvider: @escaping @MainActor () -> String? = { nil }
    ) {
        self.suggestionSettings = suggestionSettings
        self.foundationModelEngine = foundationModelEngine
        self.llamaEngine = llamaEngine
        self.openAICompatibleEngine = openAICompatibleEngine ?? UnavailableSuggestionEngine(
            message: "Configure a local OpenAI-compatible endpoint in Settings."
        )
        self.performanceMetricsStore = performanceMetricsStore
        self.qualityMetricsStore = qualityMetricsStore
        self.llamaModelNameProvider = llamaModelNameProvider
        self.endpointModelNameProvider = endpointModelNameProvider
        self.profileStore = profileStore
        self.mlxEngine = mlxEngine ?? UnavailableSuggestionEngine(
            message: "Set up MLX in Settings → Engine & Model."
        )
        self.mlxModelNameProvider = mlxModelNameProvider
    }

    func generateSuggestion(for request: SuggestionRequest) async throws -> SuggestionResult {
        try await generateSuggestion(for: request, onPartial: nil)
    }

    func generateSuggestion(
        for request: SuggestionRequest,
        onPartial: (@MainActor (SuggestionResult) -> Void)?
    ) async throws -> SuggestionResult {
        generationsInFlight += 1
        defer { generationsInFlight -= 1 }
        // The effective engine: the user's choice, or Apple Intelligence while the system-load
        // fallback holds it there because memory is full. Read live, like the choice itself.
        let engine = suggestionSettings.effectiveEngine
        let metadata: Logger.Metadata = [
            "request_id": .string(request.requestID),
            "engine": .string(engineMetadataLabel(for: engine))
        ]
        switch engine {
        case .appleIntelligence:
            CotabbyLogger.suggestion.debug("Routing to Apple Intelligence engine", metadata: metadata)
            do {
                let result = try await foundationModelEngine.generateSuggestion(for: request, onPartial: onPartial)
                return finish(result, request: request, engine: .appleIntelligence, modelName: "Apple Intelligence")
            } catch SuggestionClientError.unsupportedLanguageOrLocale(let message) {
                onAppleLanguageUnsupported?()
                // The user can turn the fallback off (Engine & Model → Apple Intelligence). Then an
                // unsupported language simply gets no suggestion, and the local model never loads.
                guard suggestionSettings.isAppleLanguageFallbackEnabled else {
                    CotabbyLogger.suggestion.info(
                        "Apple Intelligence unsupported for locale; fallback is turned off",
                        metadata: metadata.merging(["reason": .string(message)]) { _, new in new }
                    )
                    return SuggestionResult(
                        generation: request.generation, rawText: "", text: "", latency: 0,
                        suppressionReason: "appleLanguageUnsupported"
                    )
                }
                CotabbyLogger.suggestion.info(
                    "Apple Intelligence unsupported for locale, falling back to open-source: \(message)",
                    metadata: metadata.merging([
                        "fallback_engine": .string("llama"),
                        "reason": .string(message)
                    ]) { _, new in new }
                )
                return try await generateOpenSourceFallback(
                    for: request,
                    appleFailureMessage: message,
                    onPartial: onPartial
                )
            }
        case .llamaOpenSource:
            CotabbyLogger.suggestion.debug("Routing to open-source llama engine", metadata: metadata)
            let result = try await llamaEngine.generateSuggestion(for: request, onPartial: onPartial)
            return finish(result, request: request, engine: .llamaOpenSource, modelName: llamaModelNameProvider() ?? "Llama")
        case .openAICompatible:
            // The request was built from a settings snapshot; power-source switching can move the
            // live engine to the endpoint in between. Typing history must never leave this Mac, so
            // a request that carries it is dropped rather than sent.
            guard request.historyExamples.isEmpty else {
                CotabbyLogger.suggestion.info("Withheld a request carrying typing history from the endpoint", metadata: metadata)
                return SuggestionResult(
                    generation: request.generation, rawText: "", text: "", latency: 0,
                    suppressionReason: "historyWithheldFromEndpoint"
                )
            }
            // Conversation memory is held to the same rule: private history never leaves the Mac.
            guard request.memorySnippets.isEmpty else {
                CotabbyLogger.suggestion.info("Withheld a request carrying conversation memory from the endpoint", metadata: metadata)
                return SuggestionResult(
                    generation: request.generation, rawText: "", text: "", latency: 0,
                    suppressionReason: "memoryWithheldFromEndpoint"
                )
            }
            CotabbyLogger.suggestion.debug("Routing to OpenAI-compatible endpoint", metadata: metadata)
            let result = try await openAICompatibleEngine.generateSuggestion(for: request, onPartial: onPartial)
            return finish(result, request: request, engine: .openAICompatible, modelName: endpointModelNameProvider() ?? "Local Endpoint")
        case .mlx:
            // MLX runs in a 127.0.0.1 server Cotabby launched itself, so typing history and memory
            // stay on this Mac: unlike the endpoint branch, nothing is withheld here. When the
            // server is not ready the MLX engine throws `.unavailable` with the reason; there is
            // deliberately no fallback to another engine.
            CotabbyLogger.suggestion.debug("Routing to MLX engine", metadata: metadata)
            let result = try await mlxEngine.generateSuggestion(for: request, onPartial: onPartial)
            return finish(result, request: request, engine: .mlx, modelName: mlxModelNameProvider() ?? "MLX")
        }
    }

    /// Counts every finished generation plus the engine-attributed suppression reason when the
    /// pipeline emptied the text. The router is the single point that sees every finished result
    /// regardless of engine or fallback, which keeps these counters complete by construction.
    /// Display-time outcomes (shown, seam-guard suppressions, acceptance) are recorded by the
    /// coordinator, the only layer that knows them.
    private func recordQualityOutcome(_ result: SuggestionResult) {
        qualityMetricsStore.recordGenerated()
        if let reason = result.suppressionReason {
            qualityMetricsStore.recordSuppressed(reason: reason)
        }
    }

    /// Persists one (timestamp, model, latency) triple into the rolling ring buffer when the
    /// Performance pane toggle is on. The router is the right home for this seam because it is
    /// the single point that sees a finished `SuggestionResult` and knows which engine produced
    /// it — every backend would otherwise need to take a dependency on the metrics store.
    /// Every engine's result passes through here once: it gains its `GenerationStats` (counted by
    /// the llama runtime, estimated for engines that report no tokens) and the `engine|model` key,
    /// the learned profile is updated, and the opt-in Recent Requests list gets its entry.
    private func finish(
        _ result: SuggestionResult,
        request: SuggestionRequest,
        engine: SuggestionEngineKind,
        modelName: String
    ) -> SuggestionResult {
        var finished = result
        var stats = result.stats ?? GenerationStats.estimated(fromText: result.rawText)
        stats.modelKey = GenerationStats.modelKey(engine: engine, modelName: modelName)
        finished.stats = stats
        let latencyMs = result.latency * 1000
        // An empty decode says nothing about the model's speed; a suppressed one still decoded.
        if !result.rawText.isEmpty, let modelKey = stats.modelKey {
            profileStore?.recordGeneration(modelKey: modelKey, latencyMs: latencyMs, stats: stats)
        }
        recordPerformanceMetric(modelName: modelName, latencyMs: latencyMs, engine: engine, stats: stats, request: request)
        recordQualityOutcome(finished)
        return finished
    }

    private func recordPerformanceMetric(
        modelName: String,
        latencyMs: Double,
        engine: SuggestionEngineKind,
        stats: GenerationStats,
        request: SuggestionRequest
    ) {
        guard suggestionSettings.isPerformanceTrackingEnabled else { return }
        let conditions = conditionsProvider()
        performanceMetricsStore.record(
            PerformanceMetricEntry(
                modelName: modelName,
                latencyMs: Int(latencyMs.rounded()),
                engine: engineMetadataLabel(for: engine),
                tokens: stats.tokensGenerated,
                tokensEstimated: stats.isTokenCountEstimated,
                stopReason: stats.stopReason,
                onBattery: conditions?.isOnBattery,
                thermal: conditions?.thermal.rawValue,
                wordRange: request.wordRange?.compactLabel
            )
        )
    }

    private func engineMetadataLabel(for kind: SuggestionEngineKind) -> String {
        switch kind {
        case .appleIntelligence:
            return "apple_intelligence"
        case .llamaOpenSource:
            return "llama"
        case .openAICompatible:
            return "openai_compatible"
        case .mlx:
            return "mlx"
        }
    }

    /// Clears backend-local continuation state when the coordinator knows the editing context is
    /// no longer continuous. The router fans this out so switching engines cannot leave stale
    /// state behind.
    func resetCachedGenerationContext() async {
        await foundationModelEngine.resetCachedGenerationContext()
        await llamaEngine.resetCachedGenerationContext()
        await openAICompatibleEngine.resetCachedGenerationContext()
        await mlxEngine.resetCachedGenerationContext()
    }

    /// Forwards the warmup hook only to the currently selected engine. The inactive backend has
    /// no benefit from warming caches the user is not about to hit, and the FM path specifically
    /// allocates a session as a side effect, so we keep that work out of the llama-selected path.
    func prewarm(for request: SuggestionRequest) async {
        switch suggestionSettings.effectiveEngine {
        case .appleIntelligence:
            await foundationModelEngine.prewarm(for: request)
        case .llamaOpenSource:
            await llamaEngine.prewarm(for: request)
        case .openAICompatible:
            await openAICompatibleEngine.prewarm(for: request)
        case .mlx:
            await mlxEngine.prewarm(for: request)
        }
    }

    /// Apple Intelligence can reject a request after global availability reports success because
    /// language support is checked against the active request/locale. Falling back here keeps the
    /// coordinator backend-agnostic while giving local models a chance to handle that text.
    private func generateOpenSourceFallback(
        for request: SuggestionRequest,
        appleFailureMessage: String,
        onPartial: (@MainActor (SuggestionResult) -> Void)? = nil
    ) async throws -> SuggestionResult {
        do {
            let result = try await llamaEngine.generateSuggestion(for: request, onPartial: onPartial)
            return finish(result, request: request, engine: .llamaOpenSource, modelName: llamaModelNameProvider() ?? "Llama")
        } catch SuggestionClientError.cancelled {
            throw SuggestionClientError.cancelled
        } catch {
            throw SuggestionClientError.unavailable(
                "\(appleFailureMessage) Open Source fallback also failed: \(error.localizedDescription)"
            )
        }
    }
}

extension SuggestionEngineRouter: SuggestionGenerating {}

/// A tiny runtime boundary used when an engine is a product option but not available in the
/// current process. Keeping this as a `SuggestionGenerating` implementation lets app composition
/// pass the same router dependencies on macOS versions that cannot load Apple Intelligence APIs.
@MainActor
final class UnavailableSuggestionEngine: SuggestionGenerating {
    let message: String

    init(message: String) {
        self.message = message
    }

    func generateSuggestion(for request: SuggestionRequest) async throws -> SuggestionResult {
        CotabbyLogger.suggestion.warning("Engine unavailable: \(self.message)")
        throw SuggestionClientError.unavailable(message)
    }

    func resetCachedGenerationContext() async {}
}
