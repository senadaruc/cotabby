import Combine
import Foundation

/// File overview:
/// Keeps the local llama model loaded exactly when the engine that will answer needs it, and
/// unloaded otherwise.
///
/// Why its own type: "should the local model be in memory" depends on four things that change
/// independently (the effective engine, the Apple language-fallback switch, the keep-it-loaded
/// switch, and the system-load fallback's load suspension), and each change must start or stop the
/// runtime. The rule used to live inside `AppDelegate`, where nothing could test it; here it is a
/// small object the app delegate owns for the app's lifetime and calls at launch, after the load
/// verdict, and when the model folder changes. Tests drive it with a real settings model and a
/// runtime whose native load is a stand-in.
///
/// Collaborators: `SuggestionSettingsModel` (the effective engine and the two switches) and
/// `RuntimeBootstrapModel` (start, stop, and the suspension). It never writes either's settings.
/// `applyPendingFallback` is a narrow hook to `SystemLoadFallbackController.flushPendingInput`,
/// passed as a closure so this type does not depend on the fallback controller.
@MainActor
final class LocalModelDemandObserver {
    private let settings: SuggestionSettingsModel
    private let runtimeModel: RuntimeBootstrapModel
    private let applyPendingFallback: @MainActor () -> Void
    private var cancellable: AnyCancellable?

    init(
        settings: SuggestionSettingsModel,
        runtimeModel: RuntimeBootstrapModel,
        applyPendingFallback: @escaping @MainActor () -> Void = {}
    ) {
        self.settings = settings
        self.runtimeModel = runtimeModel
        self.applyPendingFallback = applyPendingFallback
    }

    /// Re-evaluates on every later change of the four inputs. Lifting the system-load fallback's
    /// suspension is what loads the local model again after memory recovers.
    func start() {
        guard cancellable == nil else { return }
        cancellable = Publishers.CombineLatest4(
            settings.effectiveEnginePublisher,
            settings.$isAppleLanguageFallbackEnabled.removeDuplicates(),
            settings.$keepsFallbackModelLoaded.removeDuplicates(),
            runtimeModel.$loadSuspensionReason.map { $0 != nil }.removeDuplicates()
        )
        .dropFirst()
        // `@Published` emits before the property changes, and `apply` reads the live properties
        // (the engine, the suspension). Hopping to the next main-queue turn lets the change land
        // first; it also lets the system-load fallback finish applying a transition (engine,
        // memory, runtime, all in one turn) before the runtime is started or stopped.
        .receive(on: DispatchQueue.main)
        .sink { [weak self] _ in self?.apply() }
    }

    /// Starts the runtime when the effective engine needs the local model, and stops it when it
    /// does not.
    func apply() {
        // The system-load fallback reacts to the same engine change one main-queue turn later, and
        // Combine does not say whose turn comes first. Settling its pending decision here makes
        // the order fixed: on a short Mac the smaller model is already chosen (or loads suspended)
        // before anything starts, so the big model never begins an uninterruptible load only to be
        // replaced.
        applyPendingFallback()
        // While memory is full the system-load fallback has already unloaded the runtime and
        // refuses loads; neither starting nor stopping it again here would change anything.
        guard runtimeModel.loadSuspensionReason == nil else { return }
        switch settings.effectiveEngine {
        case .llamaOpenSource:
            runtimeModel.startIfNeeded()
        case .appleIntelligence where settings.isAppleLanguageFallbackEnabled && settings.keepsFallbackModelLoaded:
            // The user chose to keep the fallback model ready, so an unsupported language gets a
            // suggestion without first waiting several seconds for the model to load.
            runtimeModel.startIfNeeded()
        case .appleIntelligence, .openAICompatible, .mlx:
            // Switching away must release Metal buffers and the mapped GGUF. Otherwise an Ollama
            // user still pays the duplicate memory cost the external endpoint is meant to avoid.
            // MLX loads its own copy of the weights in mlx_lm.server, so the llama model must not
            // stay resident beside it.
            runtimeModel.stop()
        }
    }
}
