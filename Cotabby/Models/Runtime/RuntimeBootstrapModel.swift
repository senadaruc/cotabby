import Combine
import Foundation
import Logging

/// File overview:
/// Owns app-facing runtime lifecycle state and republishes diagnostics from the in-process
/// llama runtime. SwiftUI views depend on this type instead of performing bootstrap directly.
///
/// Keeps process lifecycle separate from SwiftUI view lifecycle.
@MainActor
final class RuntimeBootstrapModel: ObservableObject {
    /// `@Published` automatically notifies SwiftUI views when these values change.
    @Published private(set) var state: RuntimeBootstrapState
    @Published private(set) var diagnostics: LlamaRuntimeDiagnostics
    @Published private(set) var availableModels: [RuntimeModelOption]
    /// The user's chosen model, persisted. Never changed by the system-load fallback.
    @Published private(set) var selectedModelFilename: String?
    /// The smaller model the system-load fallback runs instead of the user's while memory is short,
    /// or nil. Never persisted: when memory recovers the user's own selection is loaded again.
    @Published private(set) var modelOverrideFilename: String?
    /// Why no local model may load right now (memory is full), or nil. While set the runtime stays
    /// unloaded and `startIfNeeded` does nothing.
    @Published private(set) var loadSuspensionReason: String?
    /// Whether launch still holds loads for the first memory check (`holdLoadsForLaunch`).
    private(set) var isHeldForLaunch = false

    /// The model the runtime should hold: the override while one is active, else the user's.
    var effectiveModelFilename: String? {
        modelOverrideFilename ?? selectedModelFilename
    }

    /// The model the runtime holds or is mapping right now, or nil when it holds none. A load in
    /// progress counts: the load monitor measures what the model still needs on top of this, and a
    /// model that is being mapped must not count against itself (its pages arriving would make the
    /// Mac look too tight for the very model that is filling it).
    var residentOrLoadingModelFilename: String? {
        switch state {
        case .starting, .loading, .ready: return effectiveModelFilename
        case .idle, .failed: return nil
        }
    }

    private let runtimeManager: LlamaRuntimeManager
    private let userDefaults: UserDefaults
    private var cancellables = Set<AnyCancellable>()
    private var runtimeTask: Task<Void, Never>?
    /// Counts the runtime tasks started. A task clears `runtimeTask` on its way out only while it
    /// is still the current one: a stopped task can finish after a newer one started (its load is
    /// not interruptible), and clearing then would let a second start run beside the newer task.
    private var runtimeTaskGeneration = 0

    /// Called immediately before the runtime begins switching models so suggestion state can reset.
    var onWillReloadModel: (() -> Void)?

    private static let selectedModelDefaultsKey = "cotabbySelectedModelFilename"

    init(
        runtimeManager: LlamaRuntimeManager,
        userDefaults: UserDefaults = .standard
    ) {
        self.runtimeManager = runtimeManager
        self.userDefaults = userDefaults
        state = runtimeManager.state
        diagnostics = runtimeManager.diagnostics
        availableModels = runtimeManager.availableModels
        let persistedFilename = userDefaults.string(forKey: Self.selectedModelDefaultsKey)
        let initialSelection = RuntimeBootstrapModel.initialSelectedModelFilename(
            persistedFilename,
            availableModels: runtimeManager.availableModels
        )
        selectedModelFilename = initialSelection
        persistSelectedModelFilename(initialSelection)
        runtimeManager.configureSelectedModel(filename: initialSelection)

        // `sink` subscribes to publisher updates; storing cancellables keeps subscriptions alive.
        runtimeManager.$state
            .sink { [weak self] state in
                self?.state = state
            }
            .store(in: &cancellables)

        runtimeManager.$diagnostics
            .sink { [weak self] diagnostics in
                self?.diagnostics = diagnostics
            }
            .store(in: &cancellables)

        runtimeManager.$availableModels
            .sink { [weak self] availableModels in
                self?.applyAvailableModels(availableModels)
            }
            .store(in: &cancellables)
    }

    /// Triggers a fresh scan of local model files after downloads complete.
    func refreshAvailableModels() {
        runtimeManager.refreshAvailableModels()
    }

    /// Starts runtime preparation exactly once and keeps duplicate launch attempts idempotent.
    /// Idempotent bootstrap ensures only one launch flow is active.
    /// Holds every local-model load while launch waits for the load monitor's first verdict
    /// (`LaunchModelLoadHold`): `startIfNeeded` does nothing and a model choice is saved but not
    /// loaded, as under a suspension. Lifting it loads nothing; launch starts the runtime next.
    func holdLoadsForLaunch(_ held: Bool) {
        isHeldForLaunch = held
        runtimeManager.holdLoadsForLaunch(held)
    }

    func startIfNeeded() {
        guard runtimeTask == nil, !availableModels.isEmpty, loadSuspensionReason == nil, !isHeldForLaunch else {
            return
        }

        // A Task lets us call async startup from non-async app lifecycle methods.
        runtimeTaskGeneration += 1
        let generation = runtimeTaskGeneration
        runtimeTask = Task { [weak self] in
            guard let self else {
                return
            }

            defer {
                if self.runtimeTaskGeneration == generation { self.runtimeTask = nil }
            }

            // Stopped before it got to run (a model choice or a suspension overtook it): starting
            // the load now would map the previous model beside the one that replaced it.
            guard !Task.isCancelled else { return }
            do {
                try await self.runtimeManager.prepare()
            } catch {
                CotabbyLogger.runtime.error("Runtime startup failed: \(error.localizedDescription)")
            }
        }
    }

    /// Persists the user's chosen model and reloads the existing runtime manager in place.
    /// Keeping one runtime owner avoids rebuilding the app dependency graph on every switch.
    func selectModel(_ filename: String) async {
        guard availableModels.contains(where: { $0.filename == filename }) else {
            return
        }

        if selectedModelFilename == filename, case .ready = state {
            return
        }

        // Already starting this very model: nothing to change.
        if selectedModelFilename == filename, runtimeTask != nil {
            return
        }

        selectedModelFilename = filename
        persistSelectedModelFilename(filename)

        // While the system-load fallback holds the runtime (a smaller model, or nothing loaded),
        // the choice is saved but not loaded: `SystemLoadFallbackController` sees the new selection,
        // decides again, and the user's model loads once memory allows it. During the launch hold
        // it is saved the same way and loads with the launch's own start after the verdict.
        if modelOverrideFilename != nil || loadSuspensionReason != nil || isHeldForLaunch {
            runtimeManager.configureSelectedModel(filename: effectiveModelFilename)
            return
        }
        // A start already in flight (launch, or the local-model observer reacting to the engine
        // switch that came with this choice) is loading the previous selection. It used to make
        // this choice a no-op, silently dropping a model picked together with an engine switch.
        // Abandon it through `stop()` instead: its native load cannot be interrupted, and `stop()`
        // chains the unload after it, so the new model's load waits and only one maps at a time.
        if runtimeTask != nil {
            stop()
        }
        onWillReloadModel?()

        runtimeTaskGeneration += 1
        let generation = runtimeTaskGeneration
        runtimeTask = Task { [weak self] in
            guard let self else {
                return
            }

            defer {
                if self.runtimeTaskGeneration == generation { self.runtimeTask = nil }
            }

            guard !Task.isCancelled else { return }
            do {
                try await self.runtimeManager.selectModel(filename: filename)
            } catch {
                CotabbyLogger.runtime.error("Runtime model switch failed: \(error.localizedDescription)")
            }
        }

        await runtimeTask?.value
    }

    /// Applies the system-load fallback's override: `modelFilename` runs instead of the user's
    /// selection (nil runs theirs), and `suspendReason` keeps every local model unloaded (nil allows
    /// loads again). Nothing is persisted.
    ///
    /// Ordering is what keeps this safe on a Mac that is already short of memory. Suspending stops
    /// the runtime at once; the unload runs detached and waits for in-flight generations to drain
    /// (`LlamaRuntimeCore.shutdown`). Switching models stops first and then starts the new one, and
    /// the new load waits for that unload (`LlamaRuntimeManager.pendingUnload`), so two models are
    /// never mapped at once. `onWillReloadModel` clears the suggestion pipeline first, so a result
    /// from the old model cannot render. Lifting a suspension loads nothing here: the app delegate
    /// starts the runtime again when the effective engine needs it.
    ///
    /// It reads this object's live selection and model list, so it must not run inside one of this
    /// object's own `@Published` emissions (those fire before the property changes). The fallback
    /// controller therefore applies its decisions one main-queue turn after its inputs change.
    func applySystemLoadOverride(modelFilename: String?, suspendReason: String?) {
        let override = modelFilename.flatMap { name in availableModels.contains { $0.filename == name } ? name : nil }
        let previousEffective = effectiveModelFilename
        let wasSuspended = loadSuspensionReason != nil
        // A runtime that holds or is getting a model is reloaded on a change; an idle one just
        // loads the right model the next time something starts it.
        let wasRunning: Bool
        switch state {
        case .ready, .loading, .starting: wasRunning = true
        case .idle, .failed: wasRunning = runtimeTask != nil
        }

        modelOverrideFilename = override
        loadSuspensionReason = suspendReason
        runtimeManager.suspendLoads(reason: suspendReason)
        runtimeManager.configureSelectedModel(filename: effectiveModelFilename)

        if suspendReason != nil {
            guard !wasSuspended else { return }
            onWillReloadModel?()
            stop()
            return
        }
        guard !wasSuspended, wasRunning, effectiveModelFilename != previousEffective else { return }
        onWillReloadModel?()
        stop()
        startIfNeeded()
    }

    /// Cancels pending startup work and forwards shutdown to the underlying runtime manager.
    func stop() {
        runtimeTask?.cancel()
        runtimeTask = nil
        runtimeTaskGeneration += 1
        runtimeManager.stop()
    }

    /// Synchronously releases the runtime on the calling thread, bounded by `timeoutSeconds`.
    /// Used by `applicationWillTerminate` so llama Metal resources are torn down before `exit()`
    /// runs C++ static destructors. See `LlamaRuntimeManager.shutdownSync` for rationale.
    func shutdownSync(timeoutSeconds: TimeInterval) {
        runtimeTask?.cancel()
        runtimeTask = nil
        runtimeManager.shutdownSync(timeoutSeconds: timeoutSeconds)
    }

    /// Returns the selected model when present, otherwise falls back to the first discovered option.
    private static func initialSelectedModelFilename(
        _ persistedFilename: String?,
        availableModels: [RuntimeModelOption]
    ) -> String? {
        guard !availableModels.isEmpty else {
            return nil
        }

        if let persistedFilename,
           availableModels.contains(where: { $0.filename == persistedFilename }) {
            return persistedFilename
        }

        return availableModels.first?.filename
    }

    /// Stores the last chosen runtime model so the next launch reuses the same selection.
    private func persistSelectedModelFilename(_ filename: String?) {
        userDefaults.set(filename, forKey: Self.selectedModelDefaultsKey)
    }

    /// Reconciles persisted/current selection with the newest discovered model list.
    private func applyAvailableModels(_ availableModels: [RuntimeModelOption]) {
        self.availableModels = availableModels

        let persistedFilename = userDefaults.string(forKey: Self.selectedModelDefaultsKey)
        let resolvedSelection = RuntimeBootstrapModel.resolvedSelectedModelFilename(
            currentSelection: selectedModelFilename,
            persistedSelection: persistedFilename,
            availableModels: availableModels
        )

        selectedModelFilename = resolvedSelection
        persistSelectedModelFilename(resolvedSelection)
        // An override whose file went away is dropped; the fallback controller sees the new list
        // and decides again.
        if let override = modelOverrideFilename, !availableModels.contains(where: { $0.filename == override }) {
            modelOverrideFilename = nil
        }
        runtimeManager.configureSelectedModel(filename: effectiveModelFilename)
    }

    private static func resolvedSelectedModelFilename(
        currentSelection: String?,
        persistedSelection: String?,
        availableModels: [RuntimeModelOption]
    ) -> String? {
        guard !availableModels.isEmpty else {
            return nil
        }

        if let currentSelection,
           availableModels.contains(where: { $0.filename == currentSelection }) {
            return currentSelection
        }

        if let persistedSelection,
           availableModels.contains(where: { $0.filename == persistedSelection }) {
            return persistedSelection
        }

        return availableModels.first?.filename
    }
}
