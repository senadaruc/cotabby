import Combine
import Foundation
import XCTest
@testable import Cotabby

/// Drives the system-load fallback against a real `RuntimeBootstrapModel` and `LlamaRuntimeManager`
/// (only the native load is a stand-in, `FakeLlamaLoader`), through the real `@Published` model
/// selection and model list. Those publish before the property changes, so these tests pin that the
/// fallback never acts on half-changed state: the user picking the fallback model loads nothing
/// else, a newly downloaded smaller model is actually used, and an override or suspension that
/// arrives mid-load leaves one load at a time and a truthful state.
@MainActor
final class SystemLoadFallbackRuntimeTests: XCTestCase {
    private static var retained: [AnyObject] = []
    private var directories: [URL] = []
    private var suites: [String] = []

    override func tearDown() {
        for url in directories { try? FileManager.default.removeItem(at: url) }
        for suite in suites { UserDefaults.standard.removePersistentDomain(forName: suite) }
        directories.removeAll()
        suites.removeAll()
        super.tearDown()
    }

    private struct Rig {
        let directory: URL
        let loader: FakeLlamaLoader
        let runtimeModel: RuntimeBootstrapModel
        let level: CurrentValueSubject<SystemLoadLevel, Never>
        let controller: SystemLoadFallbackController
    }

    /// `files` maps a model filename to its size in bytes; the selection is `selected`.
    private func makeRig(files: [String: Int], selected: String, level: SystemLoadLevel = .normal) throws -> Rig {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SystemLoadFallbackRuntime-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        directories.append(directory)
        for (name, size) in files {
            try Data(count: size).write(to: directory.appendingPathComponent(name))
        }
        let suite = "SystemLoadFallbackRuntime-\(UUID().uuidString)"
        suites.append(suite)
        let defaults = UserDefaults(suiteName: suite)!
        defaults.set(selected, forKey: "cotabbySelectedModelFilename")

        let loader = FakeLlamaLoader()
        let runtimeModel = RuntimeBootstrapModel(runtimeManager: loader.makeManager(directory: directory), userDefaults: defaults)
        let levelSubject = CurrentValueSubject<SystemLoadLevel, Never>(level)
        let controller = SystemLoadFallbackController(
            inputs: SystemLoadFallbackController.inputs(
                level: levelSubject.eraseToAnyPublisher(),
                mode: Just(.balanced).eraseToAnyPublisher(),
                selectedEngine: Just(.llamaOpenSource).eraseToAnyPublisher(),
                selectedModel: runtimeModel.$selectedModelFilename.eraseToAnyPublisher(),
                availableModels: runtimeModel.$availableModels.eraseToAnyPublisher(),
                appleIntelligenceAvailable: Just(true).eraseToAnyPublisher()
            ),
            targets: .init(
                setEngineOverride: { _ in },
                applyRuntime: { [weak runtimeModel] model, reason in
                    runtimeModel?.applySystemLoadOverride(modelFilename: model, suspendReason: reason)
                },
                setMemorySuspension: { _ in },
                publishStatus: { _, _ in },
                isModelLoadable: { [weak runtimeModel] name in
                    runtimeModel?.availableModels.contains { $0.filename == name } ?? false
                }
            )
        )
        Self.retained.append(runtimeModel)
        Self.retained.append(controller)
        return Rig(directory: directory, loader: loader, runtimeModel: runtimeModel, level: levelSubject, controller: controller)
    }

    private func isReady(_ model: RuntimeBootstrapModel) -> Bool {
        if case .ready = model.state { return true }
        return false
    }

    /// Lets every queued main-actor turn and detached load settle.
    private func settle() async {
        try? await Task.sleep(nanoseconds: 150_000_000)
    }

    // MARK: - Finding: willSet ordering

    func test_selectingTheFallbackModelLoadsNothingElse() async throws {
        let rig = try makeRig(files: ["big.gguf": 2_000, "small.gguf": 1_000], selected: "big.gguf")
        rig.runtimeModel.startIfNeeded()
        await waitUntil { self.isReady(rig.runtimeModel) && rig.loader.loads == ["big.gguf"] }

        rig.level.send(.memoryShort)
        await waitUntil { self.isReady(rig.runtimeModel) && rig.loader.loads == ["big.gguf", "small.gguf"] }
        XCTAssertEqual(rig.runtimeModel.modelOverrideFilename, "small.gguf")

        // The user (or a power profile) now picks the model the fallback is already running.
        await rig.runtimeModel.selectModel("small.gguf")
        await settle()

        XCTAssertEqual(rig.loader.loads, ["big.gguf", "small.gguf"], "the big model must not load on a short Mac")
        XCTAssertEqual(rig.loader.maximumConcurrentLoads, 1)
        XCTAssertEqual(rig.runtimeModel.selectedModelFilename, "small.gguf")
        XCTAssertEqual(rig.runtimeModel.effectiveModelFilename, "small.gguf")
        XCTAssertNil(rig.runtimeModel.modelOverrideFilename)
        XCTAssertNil(rig.controller.decision.modelOverrideFilename, "nothing is smaller than the user's own choice")
        XCTAssertTrue(isReady(rig.runtimeModel))
    }

    func test_aSmallerModelDownloadedWhileMemoryIsShortIsActuallyUsed() async throws {
        let rig = try makeRig(files: ["big.gguf": 2_000], selected: "big.gguf", level: .memoryShort)
        rig.runtimeModel.startIfNeeded()
        await waitUntil { self.isReady(rig.runtimeModel) && rig.loader.loads == ["big.gguf"] }
        XCTAssertEqual(rig.controller.decision.reason, "Memory is short: no smaller model installed")

        try Data(count: 1_000).write(to: rig.directory.appendingPathComponent("small.gguf"))
        rig.runtimeModel.refreshAvailableModels()
        await waitUntil { self.isReady(rig.runtimeModel) && rig.loader.loads == ["big.gguf", "small.gguf"] }

        XCTAssertEqual(rig.runtimeModel.modelOverrideFilename, "small.gguf")
        XCTAssertEqual(rig.controller.decision.modelOverrideFilename, rig.runtimeModel.modelOverrideFilename,
                       "what the pane says is what the runtime runs")
    }

    // MARK: - Overrides arriving mid-load

    func test_aSwitchToTheSmallerModelDuringALoadLoadsOneAtATime() async throws {
        let rig = try makeRig(files: ["big.gguf": 2_000, "small.gguf": 1_000], selected: "big.gguf")
        rig.loader.hold("big.gguf")
        defer { rig.loader.release("big.gguf", count: 5) }
        rig.runtimeModel.startIfNeeded()
        await waitUntil { rig.loader.loads == ["big.gguf"] }

        rig.level.send(.memoryShort)
        await waitUntil { rig.runtimeModel.modelOverrideFilename == "small.gguf" }
        rig.loader.release("big.gguf")
        await waitUntil { self.isReady(rig.runtimeModel) && rig.loader.loads == ["big.gguf", "small.gguf"] }
        await settle()

        XCTAssertEqual(rig.loader.loads, ["big.gguf", "small.gguf"])
        XCTAssertEqual(rig.loader.maximumConcurrentLoads, 1, "the small load waits for the big one to be unloaded")
        XCTAssertEqual(rig.runtimeModel.diagnostics.modelFilePath?.hasSuffix("small.gguf"), true)
    }

    func test_aModelBeingLoadedCountsAsResident() async throws {
        let rig = try makeRig(files: ["big.gguf": 2_000, "small.gguf": 1_000], selected: "big.gguf")
        XCTAssertNil(rig.runtimeModel.residentOrLoadingModelFilename)
        rig.loader.hold("big.gguf")
        defer { rig.loader.release("big.gguf", count: 5) }
        rig.runtimeModel.startIfNeeded()
        await waitUntil { rig.loader.loads == ["big.gguf"] }
        XCTAssertEqual(rig.runtimeModel.residentOrLoadingModelFilename, "big.gguf",
                       "a load in progress must not count against itself")
        rig.loader.release("big.gguf")
        await waitUntil { self.isReady(rig.runtimeModel) }
        XCTAssertEqual(rig.runtimeModel.residentOrLoadingModelFilename, "big.gguf")
    }

    func test_aSuspensionDuringALoadLeavesTheRuntimeUnloadedAndRecoveryLoadsAgain() async throws {
        let rig = try makeRig(files: ["big.gguf": 2_000, "small.gguf": 1_000], selected: "big.gguf")
        rig.loader.hold("big.gguf")
        defer { rig.loader.release("big.gguf", count: 5) }
        rig.runtimeModel.startIfNeeded()
        await waitUntil { rig.loader.loads == ["big.gguf"] }

        rig.level.send(.memorySevere)
        await waitUntil { rig.runtimeModel.loadSuspensionReason != nil }
        rig.loader.release("big.gguf")
        await settle()
        XCTAssertEqual(rig.runtimeModel.state, .idle, "an abandoned load must not report ready")

        // Recovery lifts the suspension; the app delegate then starts the runtime again.
        rig.level.send(.normal)
        await waitUntil { rig.runtimeModel.loadSuspensionReason == nil }
        rig.loader.release("big.gguf")
        rig.runtimeModel.startIfNeeded()
        await waitUntil { self.isReady(rig.runtimeModel) }
        XCTAssertEqual(rig.loader.loads, ["big.gguf", "big.gguf"], "the model is loaded again, not taken from a stale cache")
        XCTAssertEqual(rig.loader.maximumConcurrentLoads, 1)
    }

    // MARK: - Ordering against the local-model observer

    /// Memory is short and the user switches from Apple Intelligence to Open Source. Both the
    /// fallback and the local-model observer react to the same engine property, in an order
    /// Combine does not specify; the observer must act on the fallback's up-to-date decision, so
    /// the big model never starts mapping only to be replaced by the smaller one.
    func test_switchingToOpenSourceWhileMemoryIsShortLoadsOnlyTheSmallerModel() async throws {
        try await switchToOpenSourceWhileShort(observerSubscribesFirst: true)
        try await switchToOpenSourceWhileShort(observerSubscribesFirst: false)
    }

    private func switchToOpenSourceWhileShort(observerSubscribesFirst: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SystemLoadFallbackOrder-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        directories.append(directory)
        try Data(count: 2_000).write(to: directory.appendingPathComponent("big.gguf"))
        try Data(count: 1_000).write(to: directory.appendingPathComponent("small.gguf"))
        let suite = "SystemLoadFallbackOrder-\(UUID().uuidString)"
        suites.append(suite)
        let defaults = UserDefaults(suiteName: suite)!
        defaults.set("big.gguf", forKey: "cotabbySelectedModelFilename")
        let settings = SuggestionSettingsModel(configuration: .standard, userDefaults: defaults)
        settings.selectEngine(.appleIntelligence)
        let loader = FakeLlamaLoader()
        let runtimeModel = RuntimeBootstrapModel(runtimeManager: loader.makeManager(directory: directory), userDefaults: defaults)

        // Run in both subscription orders: whichever Combine delivers first, the outcome is the same.
        var controller: SystemLoadFallbackController?
        let observer = LocalModelDemandObserver(
            settings: settings, runtimeModel: runtimeModel,
            applyPendingFallback: { controller?.flushPendingInput() }
        )
        if observerSubscribesFirst { observer.start() }
        controller = SystemLoadFallbackController(
            inputs: SystemLoadFallbackController.inputs(
                level: Just(.memoryShort).eraseToAnyPublisher(),
                mode: Just(.balanced).eraseToAnyPublisher(),
                selectedEngine: settings.$selectedEngine.eraseToAnyPublisher(),
                selectedModel: runtimeModel.$selectedModelFilename.eraseToAnyPublisher(),
                availableModels: runtimeModel.$availableModels.eraseToAnyPublisher(),
                appleIntelligenceAvailable: Just(true).eraseToAnyPublisher()
            ),
            targets: .init(
                setEngineOverride: { [weak settings] in settings?.setEngineOverride($0) },
                applyRuntime: { [weak runtimeModel] model, reason in
                    runtimeModel?.applySystemLoadOverride(modelFilename: model, suspendReason: reason)
                },
                setMemorySuspension: { _ in },
                publishStatus: { _, _ in },
                isModelLoadable: { [weak runtimeModel] name in
                    runtimeModel?.availableModels.contains { $0.filename == name } ?? false
                }
            ),
            // The fallback's own turn comes well after the observer's (and after the runtime task
            // the observer starts has run): the worst delivery order Combine permits. Only the
            // observer settling the fallback first keeps the big model from loading.
            schedule: { work in
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { MainActor.assumeIsolated(work) }
            }
        )
        Self.retained.append(settings)
        Self.retained.append(runtimeModel)
        Self.retained.append(observer)
        Self.retained.append(controller!)
        if !observerSubscribesFirst { observer.start() }
        await settle()

        settings.selectEngine(.llamaOpenSource)
        await waitUntil { self.isReady(runtimeModel) }
        await settle()

        XCTAssertEqual(loader.loads, ["small.gguf"],
                       "the big model must never start mapping on a short Mac (observer first: \(observerSubscribesFirst))")
        XCTAssertEqual(runtimeModel.modelOverrideFilename, "small.gguf")
    }
}
