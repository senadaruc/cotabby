import XCTest
@testable import Cotabby

/// Pins what Cotabby runs instead of the user's choice while the Mac is loaded: which steps each
/// tuning mode reacts to, the smaller model it picks, when it moves to Apple Intelligence, and what
/// it does when Apple Intelligence is not there. Nothing here writes settings; the decision is an
/// effective override that disappears when the level does.
@MainActor
final class SystemLoadFallbackPolicyTests: XCTestCase {
    private typealias Installed = SystemLoadFallbackPolicy.InstalledModel

    /// The models installed on the Mac the feature was designed on, the selected one first.
    private let installed: [Installed] = [
        Installed(filename: "gemma-4-E4B-UD-Q5_K_XL.gguf", sizeBytes: 6_700_259_616),
        Installed(filename: "gemma-4-E4B.i1-Q4_K_M.gguf", sizeBytes: 5_400_000_000),
        Installed(filename: "gemma-4-E2B-i1-Q4_K_M.gguf", sizeBytes: 3_467_429_152),
        Installed(filename: "gemma-4-26B-A4B-UD-Q4_K_XL.gguf", sizeBytes: 16_868_223_616)
    ]

    private func input(
        level: SystemLoadLevel,
        mode: PerformanceTuningMode = .balanced,
        engine: SuggestionEngineKind = .llamaOpenSource,
        model: String? = "gemma-4-E4B-UD-Q5_K_XL.gguf",
        installed: [Installed]? = nil,
        apple: Bool = true
    ) -> SystemLoadFallbackPolicy.Input {
        SystemLoadFallbackPolicy.Input(
            level: level, mode: mode, selectedEngine: engine, selectedModelFilename: model,
            installedModels: installed ?? self.installed, isAppleIntelligenceAvailable: apple
        )
    }

    // MARK: - Modes

    func test_offNeverReacts() {
        for level in SystemLoadLevel.allCases {
            XCTAssertEqual(SystemLoadFallbackPolicy.decide(input(level: level, mode: .off)), .none)
        }
    }

    func test_normalAndBusyKeepTheUsersEngineAndModel() {
        XCTAssertEqual(SystemLoadFallbackPolicy.decide(input(level: .normal)), .none)
        XCTAssertEqual(SystemLoadFallbackPolicy.decide(input(level: .busy)), .none, "busy only holds back")
    }

    func test_maxQualityReactsOnlyWhenMemoryIsFull() {
        XCTAssertEqual(SystemLoadFallbackPolicy.decide(input(level: .memoryShort, mode: .maxQuality)), .none)
        XCTAssertEqual(SystemLoadFallbackPolicy.decide(input(level: .memorySevere, mode: .maxQuality)).engineOverride,
                       .appleIntelligence)
        XCTAssertEqual(SystemLoadFallbackPolicy.reactingLevel(.memoryShort, mode: .maxQuality), .normal)
        XCTAssertEqual(SystemLoadFallbackPolicy.reactingLevel(.memorySevere, mode: .maxQuality), .memorySevere)
    }

    func test_batterySaverReactsLikeBalanced() {
        XCTAssertEqual(SystemLoadFallbackPolicy.decide(input(level: .memoryShort, mode: .batterySaver)),
                       SystemLoadFallbackPolicy.decide(input(level: .memoryShort, mode: .balanced)))
    }

    // MARK: - Memory short

    func test_memoryShortRunsTheSmallestInstalledModelSmallerThanTheSelectedOne() {
        let decision = SystemLoadFallbackPolicy.decide(input(level: .memoryShort))
        XCTAssertEqual(decision.modelOverrideFilename, "gemma-4-E2B-i1-Q4_K_M.gguf")
        XCTAssertNil(decision.engineOverride)
        XCTAssertFalse(decision.suspendsLocalModel)
        XCTAssertFalse(decision.suspendsMemoryEngine)
        XCTAssertEqual(decision.reason, "Memory is short: using a smaller model (gemma-4-E2B-i1-Q4_K_M)")
    }

    func test_memoryShortStaysOnTheSelectedModelWhenNothingIsSmaller() {
        let decision = SystemLoadFallbackPolicy.decide(input(level: .memoryShort, model: "gemma-4-E2B-i1-Q4_K_M.gguf"))
        XCTAssertNil(decision.modelOverrideFilename)
        XCTAssertNil(decision.engineOverride)
        XCTAssertEqual(decision.reason, "Memory is short: no smaller model installed")
    }

    func test_memoryShortIgnoresEmbeddingAndRerankerFiles() {
        let withEmbedding = installed + [
            Installed(filename: "Qwen3-Embedding-0.6B-Q8_0.gguf", sizeBytes: 639_150_592),
            Installed(filename: "bge-reranker-v2-m3-Q8_0.gguf", sizeBytes: 600_000_000)
        ]
        let decision = SystemLoadFallbackPolicy.decide(input(level: .memoryShort, installed: withEmbedding))
        XCTAssertEqual(decision.modelOverrideFilename, "gemma-4-E2B-i1-Q4_K_M.gguf")
    }

    func test_memoryShortWithAnUnknownSelectionKeepsIt() {
        let decision = SystemLoadFallbackPolicy.decide(input(level: .memoryShort, model: "missing.gguf"))
        XCTAssertNil(decision.modelOverrideFilename)
        XCTAssertNil(SystemLoadFallbackPolicy.decide(input(level: .memoryShort, model: nil)).modelOverrideFilename)
    }

    func test_memoryShortLeavesOtherEnginesAlone() {
        for engine: SuggestionEngineKind in [.appleIntelligence, .openAICompatible, .mlx] {
            XCTAssertEqual(SystemLoadFallbackPolicy.decide(input(level: .memoryShort, engine: engine)), .none, "\(engine)")
        }
    }

    // MARK: - Memory full

    func test_memorySevereUnloadsLocalModelsAndUsesAppleIntelligence() {
        let decision = SystemLoadFallbackPolicy.decide(input(level: .memorySevere))
        XCTAssertEqual(decision.engineOverride, .appleIntelligence)
        XCTAssertNil(decision.modelOverrideFilename)
        XCTAssertTrue(decision.suspendsLocalModel)
        XCTAssertTrue(decision.suspendsMemoryEngine)
        XCTAssertEqual(decision.reason, "Memory is full: using Apple Intelligence")
    }

    func test_memorySevereWithoutAppleIntelligenceFallsBackToTheSmallerModel() {
        let decision = SystemLoadFallbackPolicy.decide(input(level: .memorySevere, apple: false))
        XCTAssertNil(decision.engineOverride)
        XCTAssertEqual(decision.modelOverrideFilename, "gemma-4-E2B-i1-Q4_K_M.gguf")
        XCTAssertFalse(decision.suspendsLocalModel, "the user is not left with nothing")
        XCTAssertTrue(decision.suspendsMemoryEngine, "the embedding model is not needed to suggest")
        XCTAssertEqual(decision.reason,
                       "Memory is full: using a smaller model (gemma-4-E2B-i1-Q4_K_M); Apple Intelligence is unavailable")
    }

    func test_memorySevereWithoutAppleIntelligenceOrASmallerModelKeepsTheSelectedOne() {
        let decision = SystemLoadFallbackPolicy.decide(
            input(level: .memorySevere, model: "gemma-4-E2B-i1-Q4_K_M.gguf", apple: false)
        )
        XCTAssertNil(decision.engineOverride)
        XCTAssertNil(decision.modelOverrideFilename)
        XCTAssertFalse(decision.suspendsLocalModel)
        XCTAssertTrue(decision.suspendsMemoryEngine)
        XCTAssertEqual(decision.reason, "Memory is full: Apple Intelligence is unavailable and no smaller model is installed")
    }

    func test_memorySevereOnAnotherEngineUnloadsTheLocalModelsOnly() {
        for engine: SuggestionEngineKind in [.appleIntelligence, .openAICompatible, .mlx] {
            let decision = SystemLoadFallbackPolicy.decide(input(level: .memorySevere, engine: engine))
            XCTAssertNil(decision.engineOverride, "\(engine)")
            XCTAssertNil(decision.modelOverrideFilename, "\(engine)")
            XCTAssertTrue(decision.suspendsLocalModel, "\(engine): a kept-loaded fallback model is unloaded too")
            XCTAssertTrue(decision.suspendsMemoryEngine, "\(engine)")
            XCTAssertEqual(decision.reason, "Memory is full: local models unloaded", "\(engine)")
        }
    }

    // MARK: - Model need

    func test_modelNeedIsWhatTheSelectedModelAddsToWhatIsResident() {
        let big = "gemma-4-E4B-UD-Q5_K_XL.gguf", small = "gemma-4-E2B-i1-Q4_K_M.gguf"
        func need(_ engine: SuggestionEngineKind = .llamaOpenSource, selected: String? = big, resident: String?) -> UInt64 {
            SystemLoadFallbackPolicy.modelNeeds(
                for: input(level: .memorySevere, engine: engine, model: selected), residentModelFilename: resident
            ).userModelBytes
        }
        XCTAssertEqual(need(resident: nil), 6_700_259_616, "nothing loaded: the whole model")
        XCTAssertEqual(need(resident: small), 6_700_259_616 - 3_467_429_152, "on the smaller model: the difference")
        XCTAssertEqual(need(resident: big), 0, "already loaded")
        XCTAssertEqual(need(selected: small, resident: big), 0, "never negative")
        XCTAssertEqual(need(.appleIntelligence, resident: nil), 0, "no local model in use")
        XCTAssertEqual(need(selected: "missing.gguf", resident: nil), 0, "unknown size")
    }

    /// Recovering from a full memory to the memory-short step loads the smaller model, not the
    /// user's: that is the room the step needs.
    func test_theMemoryShortNeedIsWhatThatStepWouldLoad() {
        let small = "gemma-4-E2B-i1-Q4_K_M.gguf"
        func needs(mode: PerformanceTuningMode = .balanced, model: String = "gemma-4-E4B-UD-Q5_K_XL.gguf",
                   resident: String? = nil) -> SystemLoadModelNeeds {
            SystemLoadFallbackPolicy.modelNeeds(
                for: input(level: .memorySevere, mode: mode, model: model), residentModelFilename: resident
            )
        }
        XCTAssertEqual(needs().memoryShortBytes, 3_467_429_152, "the smaller model")
        XCTAssertEqual(needs(resident: small).memoryShortBytes, 0, "already on the smaller model")
        XCTAssertEqual(needs(model: small).memoryShortBytes, 3_467_429_152,
                       "no smaller model: the short step keeps the user's own")
        XCTAssertEqual(needs(mode: .maxQuality).memoryShortBytes, 6_700_259_616,
                       "Max Quality does not react to short memory: the user's model")
    }

    // MARK: - Status line

    func test_statusTextSaysWhyInPlainLanguage() {
        XCTAssertNil(SystemLoadFallbackPolicy.statusText(level: .memorySevere, mode: .off, decision: .none))
        XCTAssertEqual(SystemLoadFallbackPolicy.statusText(level: .normal, mode: .balanced, decision: .none), "Normal")
        XCTAssertEqual(SystemLoadFallbackPolicy.statusText(level: .busy, mode: .balanced, decision: .none), "Mac is busy")
        let short = SystemLoadFallbackPolicy.decide(input(level: .memoryShort))
        XCTAssertEqual(SystemLoadFallbackPolicy.statusText(level: .memoryShort, mode: .balanced, decision: short), short.reason)
        XCTAssertEqual(SystemLoadFallbackPolicy.statusText(level: .memoryShort, mode: .balanced, decision: .none), "Memory is short")
        XCTAssertEqual(SystemLoadFallbackPolicy.statusText(level: .memorySevere, mode: .balanced, decision: .none), "Memory is full")
        XCTAssertEqual(SystemLoadFallbackPolicy.statusText(level: .memoryShort, mode: .maxQuality, decision: .none),
                       "Memory is short; Max Quality reacts only when memory is full")
    }
}
