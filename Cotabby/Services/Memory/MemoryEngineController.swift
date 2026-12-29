import AppKit
import Combine
import CoreGraphics
import CryptoKit
import Foundation
import Logging

/// File overview:
/// Owns conversation memory's lifecycle: on or off, the embedding model download, the encryption
/// key, and the `MemoryEngine` while memory is on.
///
/// Why separate from the engine: the engine does the work off the main actor; this is the
/// main-actor face the Memory pane, the field icon and the suggestion pipeline observe (`state`,
/// `status`) and drive (`setEnabled`, `downloadModel`). On its first start it removes what the
/// earlier Python service left on disk. Built once by `CotabbyAppEnvironment`; started by
/// `AppDelegate`.
@MainActor
final class MemoryEngineController: ObservableObject {
    enum State: Equatable {
        case disabled
        /// The embedding model is not on this Mac yet.
        case needsModel
        case starting
        case running
        case failed(String)
        /// The store or the settings were encrypted with a key this Mac's Keychain no longer has.
        case keyMismatch
        /// On, but held unloaded while the Mac's memory is full (`suspend(reason:)`); starts again
        /// on its own when memory recovers.
        case paused(String)
    }

    @Published private(set) var state: State = .disabled
    @Published private(set) var isEnabled: Bool
    @Published private(set) var status = MemoryEngineStatus()
    /// The running engine; nil while memory is off or starting.
    @Published private(set) var engine: MemoryEngine?
    /// Whether the store is being rewritten once by the start in flight (`MemoryStore.needsPreparation`),
    /// for the pane: that start can take tens of seconds. Follows the work, not `state`: memory can be
    /// switched off and on again while an earlier start is still at it.
    @Published private(set) var isPreparingStore = false

    let paths: MemoryPaths
    let downloads: ModelDownloadManager
    private let userDefaults: UserDefaults
    private let keyStore: any TypingHistoryKeyStore
    private let isOnACPower: @MainActor () -> Bool
    private let isGenerating: @MainActor () -> Bool
    private let makeEngine: EngineFactory
    private var cancellables: Set<AnyCancellable> = []
    /// Counts starts and stops. A start that finishes after a newer start or a stop is stale: its
    /// engine is stopped instead of attached, so two engines never run (or hold the store) at once.
    private var startGeneration = 0
    /// The newest start, stop or deletion. Each waits for the one before it, so an engine is only
    /// opened once the previous one is gone: the first open after an update can rewrite the whole
    /// store, and a second connection would find it locked, or rewrite it again. Never cleared;
    /// waiting for a finished one costs nothing.
    private var lifecycleTask: Task<Void, Never>?
    /// Whether this run already logged the sources whose "Use for answers" was never set.
    private var didLogUnsetAnswerSources = false
    /// Why the engine is held unloaded right now (the Mac's memory is full), or nil. Kept apart from
    /// `isEnabled`, which is the user's saved switch and is never touched by a suspension.
    private var suspensionReason: String?
    /// Whether launch still holds the engine for the first memory check (`holdForLaunch`).
    private var isHeldForLaunch = false

    /// Opens the store and starts an engine (off the main actor). Injected by tests.
    typealias EngineFactory = @Sendable (
        _ paths: MemoryEngine.Paths, _ key: SymmetricKey, _ modelURL: URL,
        _ conditions: @escaping @Sendable () async -> EmbeddingSchedulePolicy.Conditions
    ) throws -> MemoryEngine

    nonisolated static let defaultEngineFactory: EngineFactory = { paths, key, modelURL, conditions in
        let engine = try MemoryEngine(paths: paths, rootKey: key, modelURL: modelURL, conditions: conditions)
        try engine.start()
        return engine
    }

    nonisolated static let enabledDefaultsKey = "cotabbyMemoryEnabled"
    /// The key the switch was saved under before the rename to `enabledDefaultsKey`.
    nonisolated static let legacyEnabledDefaultsKey = "cotabbyMemoryServiceEnabled"

    /// Carries the switch over from the key earlier builds saved it under, once: the new key wins
    /// when both exist. The old key is left in place, so going back to an earlier build keeps the
    /// user's choice too.
    nonisolated static func migrateEnabledFlag(in userDefaults: UserDefaults) {
        guard userDefaults.object(forKey: enabledDefaultsKey) == nil,
              let legacy = userDefaults.object(forKey: legacyEnabledDefaultsKey) as? Bool else { return }
        userDefaults.set(legacy, forKey: enabledDefaultsKey)
    }

    /// Qwen3-Embedding-0.6B, quantized to 8 bits by Qwen (multilingual, 1024 dimensions). Pinned to a
    /// repository commit, and by
    /// size and SHA-256, which `ModelDownloadManager` verifies before installing the file.
    static let embeddingModel = DownloadableRuntimeModel(
        filename: "Qwen3-Embedding-0.6B-Q8_0.gguf",
        displayName: "Qwen3 Embedding 0.6B",
        downloadURL: URL(string: "https://huggingface.co/Qwen/Qwen3-Embedding-0.6B-GGUF/resolve/370f27d7550e0def9b39c1f16d3fbaa13aa67728/Qwen3-Embedding-0.6B-Q8_0.gguf")!,
        approximateSizeInGigabytes: 0.64,
        expectedSizeBytes: 639_150_592,
        sha256: "06507c7b42688469c4e7298b0a1e16deff06caf291cf0a5b278c308249c3e439"
    )

    init(
        paths: MemoryPaths = .standard(),
        userDefaults: UserDefaults = .standard,
        keyStore: (any TypingHistoryKeyStore)? = nil,
        isOnACPower: @escaping @MainActor () -> Bool,
        isGenerating: @escaping @MainActor () -> Bool = { false },
        makeEngine: @escaping EngineFactory = MemoryEngineController.defaultEngineFactory
    ) {
        self.paths = paths
        self.userDefaults = userDefaults
        // The store's encryption key: its own Keychain item, per app identity, so the dev build and
        // the released app never share (or overwrite) each other's key.
        self.keyStore = keyStore ?? KeychainTypingHistoryKeyStore(
            service: "\(Bundle.main.bundleIdentifier ?? "com.jacobfu.tabby").memory",
            label: "Cotabby conversation memory key"
        )
        self.isOnACPower = isOnACPower
        self.isGenerating = isGenerating
        self.makeEngine = makeEngine
        downloads = ModelDownloadManager(runtimeDirectoryURL: paths.modelsDirectory)
        Self.migrateEnabledFlag(in: userDefaults)
        isEnabled = userDefaults.bool(forKey: Self.enabledDefaultsKey)
        // Start as soon as the model download finishes, if memory is on and waiting for it.
        downloads.$modelStates
            .map { $0[Self.embeddingModel.id] }
            .removeDuplicates()
            .sink { [weak self] modelState in
                guard let self, modelState == .downloaded, self.isEnabled, self.state == .needsModel else { return }
                self.start()
            }
            .store(in: &cancellables)
    }

    // All stored state is safe to release from any thread (Combine publishers, closures, task
    // handles, values). A nonisolated deinit keeps teardown off the back-deployment main-actor
    // executor shim, which over-releases on macOS 26 (same as `SuggestionSettingsModel`).
    nonisolated deinit {}

    var modelURL: URL { paths.modelsDirectory.appendingPathComponent(Self.embeddingModel.filename) }

    var isModelInstalled: Bool { downloads.isModelInstalled(Self.embeddingModel) }

    // MARK: - Controls

    /// Called once at launch: brings memory up if the user left it on.
    /// Holds every start of the engine (and so of its embedding model) while launch waits for the
    /// load monitor's first verdict (`LaunchModelLoadHold`); the switch, Try Again and a finished
    /// download all wait. Lifting the hold starts nothing: launch calls `startIfEnabled` next.
    func holdForLaunch(_ held: Bool) {
        isHeldForLaunch = held
    }

    func startIfEnabled() {
        removeObsoleteFiles()
        if isEnabled { start() } else { state = .disabled }
    }

    func setEnabled(_ enabled: Bool) {
        guard enabled != isEnabled else { return }
        isEnabled = enabled
        userDefaults.set(enabled, forKey: Self.enabledDefaultsKey)
        if enabled { start() } else { stop() }
    }

    func downloadModel() {
        downloads.download(Self.embeddingModel)
    }

    func restart() {
        stop()
        if isEnabled { start() }
    }

    /// Stops the engine (its model and indexing). `restart` and `deleteMemoryData` start it again.
    /// The returned task finishes once the engine has stopped. A sync still holding the engine
    /// cannot write any more from the moment this returns (`MemoryEngine.markStopped`).
    /// A start still in flight is made stale (its engine is stopped when it arrives), and the
    /// returned task waits for that too.
    @discardableResult
    func stop() -> Task<Void, Never> {
        let engine = engine
        engine?.markStopped()
        self.engine = nil
        startGeneration += 1
        let pending = lifecycleTask
        status = MemoryEngineStatus()
        state = .disabled
        let stopping = Task.detached(priority: .utility) {
            await engine?.stopAndWait()
            await pending?.value
        }
        lifecycleTask = stopping
        return stopping
    }

    /// Unloads the engine (its embedding model, indexing and searches) while the Mac's memory is
    /// full, without changing the user's switch. Every path that would start it (launch, the
    /// switch, Try Again, a finished model download, deleting the data) stays paused until
    /// `resume()`. Called by `SystemLoadFallbackController`.
    func suspend(reason: String) {
        guard suspensionReason != reason else { return }
        let wasSuspended = suspensionReason != nil
        suspensionReason = reason
        guard isEnabled else { return }
        if !wasSuspended {
            CotabbyLogger.app.info("Memory paused while the Mac's memory is full", metadata: ["stage": "system-load"])
            stop()
        }
        state = .paused(reason)
    }

    /// Lifts a suspension and starts the engine again if memory is switched on.
    func resume() {
        guard suspensionReason != nil else { return }
        suspensionReason = nil
        guard isEnabled else { return }
        CotabbyLogger.app.info("Memory resumed", metadata: ["stage": "system-load"])
        start()
    }

    /// Whether the store holds anything to delete (its database file exists).
    var hasStoredMemory: Bool {
        FileManager.default.fileExists(atPath: MemoryEngine.Paths(dataDirectory: paths.dataDirectory).store.path)
    }

    /// Deletes the stored messages and, when memory is on, starts again. Settings stay. Offered
    /// after a key mismatch, and while memory is off or cannot start (the pane's delete needs no
    /// model). The files are removed only after any engine, a starting one included, has stopped,
    /// so a closing connection can never touch the new store's journal. The returned task finishes
    /// once they are gone.
    ///
    /// Sealed settings whose key is lost hold `start` back (`rootKey`), so deleting is also where the
    /// user agrees to a new key. The old file stays and cannot be opened with it: the engine starts
    /// locked, writing and syncing nothing, until the user confirms the reset in the Memory pane.
    @discardableResult
    func deleteMemoryData() -> Task<Void, Never> {
        let stopping = stop()
        let paths = MemoryEngine.Paths(dataDirectory: self.paths.dataDirectory)
        let keyStore = keyStore
        let deletion = Task {
            await stopping.value
            for suffix in ["", "-wal", "-shm"] {
                try? FileManager.default.removeItem(atPath: paths.store.path + suffix)
            }
            await Task.detached {
                guard FileManager.default.fileExists(atPath: paths.configuration.path) else { return }
                // A Keychain that fails to answer (not: has no key) creates nothing.
                do {
                    if try keyStore.existingKey() == nil { _ = try keyStore.createKey() }
                } catch {
                    CotabbyLogger.app.error("Memory: could not create a new key: \(error.localizedDescription)",
                                            metadata: ["category": .string("memory")])
                }
            }.value
            objectWillChange.send()
            if isEnabled { start() }
        }
        // A start asked for meanwhile must not open the files being removed. The one above comes
        // after this task too, but does not hold it up: `start` returns at once.
        lifecycleTask = deletion
        return deletion
    }

    // MARK: - Starting

    private func start() {
        guard isEnabled, !isHeldForLaunch else { return }
        if let suspensionReason {
            // Loading the embedding model now would take memory the Mac does not have.
            state = .paused(suspensionReason)
            return
        }
        guard isModelInstalled else {
            state = .needsModel
            return
        }
        state = .starting
        startGeneration += 1
        let generation = startGeneration
        let paths = MemoryEngine.Paths(dataDirectory: self.paths.dataDirectory)
        let modelURL = modelURL
        let keyStore = keyStore
        let conditions = conditionsProvider()
        let makeEngine = makeEngine
        let previous = lifecycleTask
        lifecycleTask = Task {
            // One engine at a time: an earlier start (stale by now) or stop finishes first.
            await previous?.value
            // Stale already: opening the store only to close it again would hold up the next start.
            guard isEnabled, generation == startGeneration else { return }
            isPreparingStore = await Task.detached(priority: .userInitiated) {
                MemoryStore.needsPreparation(at: paths.store)
            }.value
            defer { isPreparingStore = false }
            do {
                let engine = try await Task.detached(priority: .userInitiated) { () throws -> MemoryEngine in
                    let key = try Self.rootKey(keyStore, paths: paths)
                    return try makeEngine(paths, key, modelURL, conditions)
                }.value
                guard isEnabled, generation == startGeneration else {
                    engine.markStopped()
                    await Task.detached { await engine.stopAndWait() }.value
                    return
                }
                attach(engine)
            } catch MemoryVault.VaultError.keyMismatch {
                if generation == startGeneration { state = .keyMismatch }
            } catch {
                if generation == startGeneration { state = .failed(error.localizedDescription) }
            }
        }
    }

    /// The Keychain's key, created on first use. Never created while sealed settings are there: a
    /// new key could not open them, and would hide that the old one is missing.
    nonisolated private static func rootKey(
        _ keyStore: any TypingHistoryKeyStore, paths: MemoryEngine.Paths
    ) throws -> SymmetricKey {
        if let key = try keyStore.existingKey() { return key }
        guard !FileManager.default.fileExists(atPath: paths.configuration.path) else {
            throw MemoryVault.VaultError.keyMismatch
        }
        return try keyStore.createKey()
    }

    /// Makes a started engine the running one and mirrors its status for the pane.
    private func attach(_ engine: MemoryEngine) {
        // The engine reports from its own thread; the relay hops to the main actor without the
        // callback holding the controller (a weak reference that crosses threads safely).
        let relay = StatusRelay(controller: self)
        engine.onStatusChange = { status in
            Task { @MainActor in relay.controller?.status = status }
        }
        status = engine.status
        self.engine = engine
        state = .running
        logUnsetAnswerSourcesOnce(engine.configuration)
    }

    /// An unset "Use for answers" means off (`MemorySourceCatalog.isAnswerSource`); earlier builds
    /// of this fork read it as on for most sources. Said once per run, at info level (Console, and
    /// `cotabby.jsonl` under `-cotabby-debug`), so the user can find which sources answers stopped
    /// drawing on. Nothing is written to the settings: the choice stays the user's to make.
    private func logUnsetAnswerSourcesOnce(_ configuration: MemoryConfiguration) {
        guard !didLogUnsetAnswerSources else { return }
        didLogUnsetAnswerSources = true
        let unset = MemorySourceCatalog.sourcesWithUnsetAnswerChoice(in: configuration)
        guard !unset.isEmpty else { return }
        let titles = unset.map { MemorySourceCatalog.descriptor($0)?.title ?? $0 }
        let message = "Memory: answers do not use \(titles.joined(separator: ", ")): their \"Use for answers\" was "
            + "never set, and unset is off. Turn it on per source in Settings → Memory → Sources."
        CotabbyLogger.app.info(
            "\(message)",
            metadata: [
                "category": "memory", "answers_enabled": .string("\(configuration.answers.enabled)"),
                "unset_answer_sources": .string(unset.joined(separator: ","))
            ]
        )
    }

    /// What the indexing policy needs, read on the main actor (the power monitor lives there).
    private func conditionsProvider() -> @Sendable () async -> EmbeddingSchedulePolicy.Conditions {
        let isOnACPower = isOnACPower
        let isGenerating = isGenerating
        return {
            await MainActor.run {
                // kCGAnyInputEventType (~0): the time since any keyboard or mouse input.
                let anyInput = CGEventType(rawValue: ~0) ?? .null
                return EmbeddingSchedulePolicy.Conditions(
                    isOnACPower: isOnACPower(),
                    isLowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled,
                    thermalState: ProcessInfo.processInfo.thermalState,
                    userIdleSeconds: CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInput),
                    isGenerating: isGenerating(),
                    pendingPassages: 0
                )
            }
        }
    }
}

extension MemoryEngineController {
    /// The Python service's virtual environment (1.4 GB), LEANN index folders, socket and logs are
    /// no longer used. Deleted once, in the background; `MemoryPaths.obsoleteItems` never names the
    /// store, its settings or the model.
    private func removeObsoleteFiles() {
        let items = paths.obsoleteItems
        Task.detached(priority: .background) {
            for item in items where FileManager.default.fileExists(atPath: item.path) {
                try? FileManager.default.removeItem(at: item)
            }
        }
    }
}

/// Holds the controller weakly for the engine's status callback (see `attach`). Read only on the
/// main actor, which is what makes the unchecked `Sendable` sound.
nonisolated private final class StatusRelay: @unchecked Sendable {
    weak var controller: MemoryEngineController?

    init(controller: MemoryEngineController) {
        self.controller = controller
    }
}
