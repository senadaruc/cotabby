import Combine
import Foundation
import Logging

/// File overview:
/// Publishes runtime bootstrap state and user-facing diagnostics for the menu bar and startup UI.
/// The manager does not talk to native llama.cpp APIs directly anymore; it delegates that work to
/// `LlamaRuntimeCore`, which keeps pointer ownership and generation serialization in a separate file.
///
/// `@MainActor` keeps the published state SwiftUI-friendly while the heavy inference work runs
/// inside `LlamaRuntimeCore`, a thread-safe class backed by the C++ `CotabbyInferenceEngine`.
@MainActor
final class LlamaRuntimeManager: ObservableObject {
    @Published private(set) var state: RuntimeBootstrapState = .idle
    @Published private(set) var diagnostics = LlamaRuntimeDiagnostics()
    @Published private(set) var availableModels: [RuntimeModelOption] = []

    private let configuration: LlamaRuntimeConfiguration
    private let runtimeLocator: BundledRuntimeLocator
    private let core: LlamaRuntimeCore
    private var startupTask: Task<PreparedLlamaRuntime, Error>?
    private var startupModelFilename: String?
    /// Which load the manager is waiting for. Bumped by every new load and by everything that
    /// abandons one (`stop()`, a model switch). The native load cannot be interrupted, so an
    /// abandoned load still finishes; its awaiter compares the epoch it started with against this
    /// one and, when they differ, throws its result away instead of reporting the runtime ready,
    /// filling the cache or clearing the task of the load that replaced it.
    private var loadEpoch = 0
    private var cachedRuntime: PreparedLlamaRuntime?
    /// The unload the latest `stop()` started. Every load waits for it first: the core still
    /// holds the old model until it runs, so a load that went ahead would find that model, report
    /// it ready, and then have the unload free it under a manager that believes it is loaded.
    /// Each stop chains onto the previous one, so unloads also run one at a time.
    private var pendingUnload: Task<Void, Never>?
    private var selectedModelFilename: String?
    /// Why no model may load right now (the Mac's memory is full, `SystemLoadFallbackController`),
    /// or nil. Checked where a load would start, so no caller (autocomplete, the Apple language
    /// fallback, a rewrite, an answer draft) can bring a model back while it is set. A model that is
    /// still loaded keeps serving until the `stop()` that follows the suspension unloads it.
    private(set) var loadSuspensionReason: String?
    /// Whether launch is still waiting for the load monitor's first verdict (`LaunchModelLoadHold`).
    /// Kept apart from `loadSuspensionReason`, which the fallback sets and clears from its own
    /// decisions and would otherwise lift the hold the moment it decided "nothing to change".
    private(set) var isHeldForLaunch = false
    static let launchHoldReason = "Waiting for the first memory check before loading the model"

    /// Read-only view of the model currently selected for autocomplete generation. Used by
    /// downstream observers (the performance metrics recorder) that want to label a recorded
    /// request with the actual GGUF filename, e.g. `Qwen3-0.6B-Q8_0.gguf`. Returns nil when no
    /// model has been configured yet.
    var currentModelFilename: String? {
        selectedModelFilename
    }

    convenience init() {
        self.init(
            configuration: .default,
            runtimeLocator: BundledRuntimeLocator()
        )
    }

    /// Loads a resolved model and answers what was loaded. Runs detached, off the main actor.
    typealias Loader = @Sendable (ResolvedLlamaRuntime, LlamaRuntimeConfiguration) throws -> PreparedLlamaRuntime

    /// The native load, `LlamaRuntimeCore.prepare`, unless a test injects a stand-in. It is the
    /// only seam: tests that need a load to be slow, or to finish after a stop, swap this one call
    /// and keep the manager's real task, cache and unload bookkeeping around it.
    private let load: Loader

    init(
        configuration: LlamaRuntimeConfiguration,
        runtimeLocator: BundledRuntimeLocator,
        load: Loader? = nil
    ) {
        self.configuration = configuration
        self.runtimeLocator = runtimeLocator
        let core = LlamaRuntimeCore()
        self.core = core
        self.load = load ?? { resolvedRuntime, configuration in
            try core.prepare(resolvedRuntime: resolvedRuntime, configuration: configuration)
        }
        refreshAvailableModels()
    }

    /// Re-scans local runtime directories for GGUF files and republishes discovered options.
    /// This is called after model downloads so selection UI updates without app restart.
    func refreshAvailableModels() {
        availableModels = runtimeLocator.availableModels(configuration: configuration)
        selectedModelFilename = normalizedModelFilename(selectedModelFilename)
        CotabbyLogger.runtime.info("Discovered \(self.availableModels.count) model(s)")
    }

    /// Records which discovered model should be loaded when preparation starts.
    /// This keeps persisted UI state separate from the runtime loading lifecycle.
    func configureSelectedModel(filename: String?) {
        selectedModelFilename = normalizedModelFilename(filename)
        CotabbyLogger.runtime.info("Configured selected model: \(self.selectedModelFilename ?? "none")")
    }

    /// Refuses (with `reason`) or allows again every model load. Suspending does not unload by
    /// itself; the caller stops the runtime after it, so the unload goes through the same
    /// `pendingUnload` chain every later load waits for.
    func suspendLoads(reason: String?) {
        guard loadSuspensionReason != reason else { return }
        loadSuspensionReason = reason
        CotabbyLogger.runtime.info(
            reason == nil ? "Model loads allowed again" : "Model loads suspended",
            metadata: ["stage": "system-load", "reason": .string(reason ?? "")]
        )
    }

    /// Holds (or allows) every load while launch waits for the load monitor's verdict. Nothing is
    /// loaded at that point, so there is nothing to stop; lifting the hold loads nothing either:
    /// the launch starts the runtime itself once the fallback has applied the verdict.
    func holdLoadsForLaunch(_ held: Bool) {
        guard held != isHeldForLaunch else { return }
        isHeldForLaunch = held
        CotabbyLogger.runtime.info(
            held ? "Model loads held until the first memory check" : "Launch model hold lifted",
            metadata: ["stage": "system-load"]
        )
    }

    /// Ensures the selected local model is resolved and prepared before any generation requests run.
    func prepare() async throws {
        _ = try await preparedRuntime()
    }

    /// Reloads the runtime in place with a newly selected local model.
    /// The manager instance stays alive; only the loaded model changes.
    func selectModel(filename: String) async throws {
        CotabbyLogger.runtime.info("Selecting model: \(filename)")
        guard let normalizedFilename = normalizedModelFilename(filename) else {
            let error = LlamaRuntimeError.unavailable(
                "The selected model \(filename) is unavailable.")
            diagnostics.lastError = error.localizedDescription
            throw error
        }

        selectedModelFilename = normalizedFilename

        if cachedRuntime?.resolvedRuntime.modelFileURL.lastPathComponent == normalizedFilename {
            return
        }

        startupTask?.cancel()
        startupTask = nil
        startupModelFilename = nil
        cachedRuntime = nil
        loadEpoch += 1

        _ = try await preparedRuntime()
    }

    /// Forwards one generation request to the runtime core after ensuring preparation.
    /// `cachedPrefixBytes` is a caller-provided reuse hint, not a correctness guarantee; the core
    /// still validates the token prefix before trusting any native KV state.
    func generate(
        prompt: String,
        cachedPrefixBytes: Int? = nil,
        options: LlamaGenerationOptions
    ) async throws -> LlamaGenerationOutput {
        try await generate(
            prompt: prompt,
            cachedPrefixBytes: cachedPrefixBytes,
            options: options,
            onPartialRawText: nil
        )
    }

    /// Streaming variant: `onPartialRawText` is invoked from the decode thread with the cumulative
    /// raw completion after each sampled token; see `LlamaRuntimeGenerating`.
    func generate(
        prompt: String,
        cachedPrefixBytes: Int? = nil,
        options: LlamaGenerationOptions,
        onPartialRawText: (@Sendable (String) -> Void)?
    ) async throws -> LlamaGenerationOutput {
        _ = try await preparedRuntime()

        let core = self.core
        let operationID = UUID()
        do {
            // `Task.detached` does not inherit the caller's cancellation, so an outer cancel
            // would otherwise leave `core.generate` running to its full prediction budget while
            // holding `autocompleteLock`. The handler forwards the cancel signal, and the loop
            // inside `core.generate` polls `Task.isCancelled` between sampleNext calls.
            let task = Task.detached {
                try core.generate(
                    prompt: prompt,
                    cachedPrefixBytes: cachedPrefixBytes,
                    options: options,
                    operationID: operationID,
                    onPartialRawText: onPartialRawText
                )
            }
            return try await withTaskCancellationHandler {
                // `core.generate` cooperates with cancellation by returning the partial buffer it
                // accumulated instead of throwing, which is the right behavior for the inference
                // layer (the abort target must clear and the lock must release on the way out;
                // cache restoration waits until the next request's prefix is known).
                // The manager surfaces the cancellation as a thrown `CancellationError` so the
                // `catch` below stays reachable and so callers see the same vocabulary as a
                // throwing path. The outer task is the one that was cancelled (that is why
                // `onCancel` ran), so `Task.checkCancellation()` throws here.
                let partial = try await task.value
                try Task.checkCancellation()
                return partial
            } onCancel: {
                task.cancel()
                // Task cancellation is only polled between sampled tokens, so an in-flight prompt
                // prefill would otherwise run to completion while holding the autocomplete lock,
                // making the superseding request wait out the whole stale decode. The engine-level
                // flag stops before the next prompt batch; an already-submitted batch finishes.
                core.abortInFlightGeneration(operationID: operationID)
            }
        } catch is CancellationError {
            CotabbyLogger.runtime.debug("Generation cancelled")
            throw LlamaRuntimeError.cancelled
        } catch let error as LlamaRuntimeError {
            CotabbyLogger.runtime.error("Generation runtime error: \(error.localizedDescription)")
            diagnostics.lastError = error.localizedDescription
            if case .modelNotLoaded = error {
                forgetStaleLoadedModel()
            }
            throw error
        } catch {
            CotabbyLogger.runtime.error("Generation failed: \(error.localizedDescription)")
            let runtimeError = LlamaRuntimeError.generationFailed(error.localizedDescription)
            diagnostics.lastError = runtimeError.localizedDescription
            throw runtimeError
        }
    }

    /// Clears the native prompt KV cache without unloading the model.
    func resetPromptCache() {
        core.resetPromptCache()
    }

    /// Decodes `prompt` into the native prompt cache without sampling (the llama half of
    /// prewarm-on-focus). Best-effort by contract: cancellation is silent and failures only log,
    /// because a missed warmup just means the next generate pays the cold prefill it would have
    /// paid anyway. Errors are deliberately kept out of `diagnostics.lastError`.
    func prefill(
        prompt: String,
        cachedPrefixBytes: Int? = nil,
        options: LlamaGenerationOptions
    ) async throws {
        _ = try await preparedRuntime()

        let core = self.core
        let operationID = UUID()
        let task = Task.detached {
            try core.prefill(
                prompt: prompt,
                cachedPrefixBytes: cachedPrefixBytes,
                options: options,
                operationID: operationID
            )
        }
        do {
            try await withTaskCancellationHandler {
                try await task.value
                try Task.checkCancellation()
            } onCancel: {
                task.cancel()
                // A prefill is superseded the moment a real generation arrives; abort its native
                // work between batches so generation need not wait for the entire stale prompt.
                core.abortInFlightGeneration(operationID: operationID)
            }
        } catch LlamaRuntimeError.modelNotLoaded {
            forgetStaleLoadedModel()
            throw LlamaRuntimeError.modelNotLoaded
        }
    }

    /// Cancels any retained prepared runtime and releases backend resources.
    /// Shutdown runs on a detached thread so it does not block the main actor; the next load
    /// waits for it (see `pendingUnload`).
    func stop() {
        CotabbyLogger.runtime.info("Runtime stop requested")
        // A load in flight keeps running natively after it is cancelled (loading does not observe
        // cancellation), so the unload waits for it rather than freeing the engine mid-load.
        let abandonedLoad = startupTask
        prepareForStop()
        let previousUnload = pendingUnload
        pendingUnload = Task.detached { [core] in
            await previousUnload?.value
            _ = try? await abandonedLoad?.value
            core.shutdown()
        }
    }

    /// Synchronously releases the llama runtime on the current thread, bounded by `timeoutSeconds`.
    /// This is the termination-time path: C++ static destructors during `exit()` tear down the Metal
    /// device, so llama contexts must be released first to avoid `ggml_metal_rsets_free`. Returning
    /// quickly also keeps macOS's "Quit & Reopen" TCC handshake working after a permission grant —
    /// the previous `.terminateLater` approach delayed exit long enough that the relaunched process
    /// never picked up the new permission.
    func shutdownSync(timeoutSeconds: TimeInterval) {
        prepareForStop()
        core.shutdown(timeoutSeconds: timeoutSeconds)
    }

    private func prepareForStop() {
        startupTask?.cancel()
        startupTask = nil
        startupModelFilename = nil
        cachedRuntime = nil
        loadEpoch += 1

        diagnostics.lastLoadStatus = "Stopped"
        state = .idle
    }

    /// The core answered that it holds no model while this manager holds one as loaded. Forget it,
    /// so the next request loads again instead of every later request failing the same way until
    /// the app restarts. A load in flight is already replacing it, so only a settled cache counts.
    private func forgetStaleLoadedModel() {
        guard cachedRuntime != nil, startupTask == nil else {
            return
        }
        CotabbyLogger.runtime.error("The runtime core holds no model; it will be loaded again on the next request")
        cachedRuntime = nil
    }

    /// Returns cached runtime metadata when available or performs one full preparation flow otherwise.
    private func preparedRuntime() async throws -> PreparedLlamaRuntime {
        let resolvedRuntime = try resolveSelectedRuntime()
        let requestedModelFilename = resolvedRuntime.modelFileURL.lastPathComponent

        if let cachedRuntime,
            cachedRuntime.resolvedRuntime.modelFileURL == resolvedRuntime.modelFileURL {
            CotabbyLogger.runtime.trace("Using cached runtime for \(requestedModelFilename)")
            return cachedRuntime
        }

        // A loaded model is reused above; anything past here waits for a load. While memory is
        // full no load may start, and waiting on one already in flight would only hand out a model
        // the stop that follows the suspension is about to unload. This check sits before the
        // in-flight handling on purpose: it never cancels a startup task, so `stop()` still finds
        // that task and chains the unload after it. The state is left as it is (idle after the
        // stop) rather than failed: nothing is broken, the load is deferred. The launch hold
        // refuses the same way, for the seconds before the first verdict.
        if let reason = loadSuspensionReason ?? (isHeldForLaunch ? Self.launchHoldReason : nil) {
            CotabbyLogger.runtime.debug("Refused a model load while loads are suspended", metadata: ["stage": "system-load"])
            throw LlamaRuntimeError.loadsSuspended(reason)
        }

        // Deduplicate concurrent prepare calls for the same selected model, but cancel and
        // replace the task if the requested model changed while startup was already in flight.
        if let startupTask {
            if startupModelFilename == requestedModelFilename {
                CotabbyLogger.runtime.debug("Reusing in-flight startup for \(requestedModelFilename)")
                return try await awaitPreparedRuntime(startupTask, epoch: loadEpoch)
            }

            CotabbyLogger.runtime.info("Model changed to \(requestedModelFilename), cancelling previous startup")
            startupTask.cancel()
            self.startupTask = nil
            startupModelFilename = nil
        }

        cachedRuntime = nil
        loadEpoch += 1
        let epoch = loadEpoch

        state = .starting("Initializing the in-process llama runtime.")
        diagnostics.lastError = nil
        diagnostics.lastLoadStatus = "Starting"
        diagnostics.modelFilePath = resolvedRuntime.modelFileURL.path
        let unloadToFinish = pendingUnload
        let startupTask = Task.detached { [load, configuration] in
            // A stop just before this load (Low Power Mode toggling, a settings change) may not
            // have unloaded yet; loading first would return the model that unload then frees.
            await unloadToFinish?.value
            return try load(resolvedRuntime, configuration)
        }
        self.startupTask = startupTask
        startupModelFilename = requestedModelFilename
        CotabbyLogger.runtime.info("Loading \(resolvedRuntime.modelDisplayName) into memory")
        state = .loading("Loading \(resolvedRuntime.modelDisplayName) into memory.")

        return try await awaitPreparedRuntime(startupTask, epoch: epoch)
    }

    /// Resolves either the explicitly selected model or the default preferred model order.
    private func resolveSelectedRuntime() throws -> ResolvedLlamaRuntime {
        do {
            return try runtimeLocator.resolve(
                configuration: configuration,
                selectedModelFilename: selectedModelFilename
            )
        } catch {
            let runtimeError = LlamaRuntimeError.unavailable(error.localizedDescription)
            diagnostics.lastError = runtimeError.localizedDescription
            diagnostics.lastLoadStatus = "Failed"
            state = .failed(runtimeError.localizedDescription)
            throw runtimeError
        }
    }

    /// Validates the chosen filename against discovered local models and falls back to the first
    /// available option when the caller passes `nil` or a missing filename.
    private func normalizedModelFilename(_ filename: String?) -> String? {
        guard !availableModels.isEmpty else {
            return nil
        }

        guard let filename else {
            return availableModels.first?.filename
        }

        if availableModels.contains(where: { $0.filename == filename }) {
            return filename
        }

        return availableModels.first?.filename
    }

    /// Awaits the prepared runtime task and applies the published diagnostics on success.
    ///
    /// `epoch` is the `loadEpoch` the load started under. Everything after the `await` first checks
    /// it is still current: a load that a `stop()` or a newer load overtook finishes anyway (the
    /// native load ignores cancellation), and committing it would report a model ready that the
    /// pending unload is about to free, or clear the newer load's task so the next request starts a
    /// second load beside it. Such a result is answered as a cancellation and touches no state.
    /// Only a load abandoned through `stop()` is freed for sure: `stop()` chains its unload after
    /// that load, so whatever it mapped goes. A load overtaken by `selectModel` (the "Model
    /// changed" path) is not chained into `pendingUnload`, so nothing here frees what it mapped.
    private func awaitPreparedRuntime(
        _ startupTask: Task<PreparedLlamaRuntime, Error>,
        epoch: Int
    ) async throws -> PreparedLlamaRuntime {
        let result: Result<PreparedLlamaRuntime, Error>
        do {
            // `Task.value` rethrows if startup failed; the failures become bootstrap state below.
            result = .success(try await startupTask.value)
        } catch {
            result = .failure(error)
        }
        guard epoch == loadEpoch else {
            CotabbyLogger.runtime.debug("Discarded the result of a load that was stopped or replaced")
            throw LlamaRuntimeError.cancelled
        }
        // Several callers can await one load (`Reusing in-flight startup`); the first to resume
        // commits it and clears the task, the others find it committed and only read the cache.
        if self.startupTask == startupTask {
            self.startupTask = nil
            startupModelFilename = nil
        }

        switch result {
        case .success(let preparedRuntime):
            if cachedRuntime?.resolvedRuntime.modelFileURL != preparedRuntime.resolvedRuntime.modelFileURL {
                cachedRuntime = preparedRuntime
                apply(preparedRuntime)
            }
            return preparedRuntime
        case .failure(let error) where error is CancellationError:
            throw LlamaRuntimeError.cancelled
        case .failure(let error as LlamaRuntimeError):
            diagnostics.lastError = error.localizedDescription
            diagnostics.lastLoadStatus = "Failed"
            state = .failed(error.localizedDescription)
            throw error
        case .failure(let error):
            let runtimeError = LlamaRuntimeError.unavailable(error.localizedDescription)
            diagnostics.lastError = runtimeError.localizedDescription
            diagnostics.lastLoadStatus = "Failed"
            state = .failed(runtimeError.localizedDescription)
            throw runtimeError
        }
    }

    /// Copies prepared runtime metadata into published diagnostics for the menu and startup UI.
    private func apply(_ preparedRuntime: PreparedLlamaRuntime) {
        let model = preparedRuntime.resolvedRuntime.modelDisplayName
        let ctx = preparedRuntime.contextWindowTokens
        CotabbyLogger.runtime.info(
            "Runtime ready: model=\(model) ctx=\(ctx) threads=\(preparedRuntime.threadCount) gpu=\(preparedRuntime.gpuLayerCount)"
        )
        diagnostics.runtimeDirectoryPath = preparedRuntime.resolvedRuntime.runtimeDirectoryURL.path
        diagnostics.modelFilePath = preparedRuntime.resolvedRuntime.modelFileURL.path
        diagnostics.backendName = preparedRuntime.backendName
        diagnostics.contextWindowTokens = preparedRuntime.contextWindowTokens
        diagnostics.batchSize = preparedRuntime.batchSize
        diagnostics.threadCount = preparedRuntime.threadCount
        diagnostics.gpuLayerCount = preparedRuntime.gpuLayerCount
        diagnostics.lastLoadStatus = "Loaded"
        diagnostics.lastError = nil

        state = .ready("Loaded \(preparedRuntime.resolvedRuntime.modelDisplayName) in-process.")
    }
}

extension LlamaRuntimeManager: LlamaRuntimeGenerating {}
