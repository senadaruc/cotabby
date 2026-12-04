import Foundation
import XCTest
@testable import Cotabby

/// Pins the app-level rule that keeps the local model loaded only while the answering engine needs
/// it, including the system-load fallback's two hand-offs: a full memory routes to Apple
/// Intelligence and suspends loads (the model goes), and recovery lifts both (the model comes back
/// without anyone asking). Real settings and runtime; only the native load is a stand-in.
@MainActor
final class LocalModelDemandObserverTests: XCTestCase {
    private static var retained: [AnyObject] = []
    private var directories: [URL] = []
    private var suites: [String] = []

    override func tearDown() {
        for url in directories { try? FileManager.default.removeItem(at: url) }
        for suite in suites { UserDefaults.standard.removePersistentDomain(forName: suite) }
        super.tearDown()
    }

    private struct Rig {
        let settings: SuggestionSettingsModel
        let runtimeModel: RuntimeBootstrapModel
        let loader: FakeLlamaLoader
        let observer: LocalModelDemandObserver
    }

    private func makeRig(files: [String: Int] = ["model.gguf": 1_000], selected: String? = nil) throws -> Rig {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("LocalModelDemand-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        directories.append(directory)
        for (name, size) in files {
            try Data(count: size).write(to: directory.appendingPathComponent(name))
        }
        let suite = "LocalModelDemand-\(UUID().uuidString)"
        suites.append(suite)
        let defaults = UserDefaults(suiteName: suite)!
        if let selected { defaults.set(selected, forKey: "cotabbySelectedModelFilename") }
        let settings = SuggestionSettingsModel(configuration: .standard, userDefaults: defaults)
        settings.selectEngine(.llamaOpenSource)
        let loader = FakeLlamaLoader()
        let runtimeModel = RuntimeBootstrapModel(runtimeManager: loader.makeManager(directory: directory), userDefaults: defaults)
        let observer = LocalModelDemandObserver(settings: settings, runtimeModel: runtimeModel)
        Self.retained.append(settings)
        Self.retained.append(runtimeModel)
        Self.retained.append(observer)
        return Rig(settings: settings, runtimeModel: runtimeModel, loader: loader, observer: observer)
    }

    private func isReady(_ model: RuntimeBootstrapModel) -> Bool {
        if case .ready = model.state { return true }
        return false
    }

    func test_liftingASuspensionLoadsTheModelAgain() async throws {
        let rig = try makeRig()
        let (settings, runtimeModel, loader, observer) = (rig.settings, rig.runtimeModel, rig.loader, rig.observer)
        observer.start()
        observer.apply()
        await waitUntil { self.isReady(runtimeModel) && loader.loads.count == 1 }

        // Memory full: the fallback suspends loads and routes to Apple Intelligence.
        runtimeModel.applySystemLoadOverride(modelFilename: nil, suspendReason: "Memory is full")
        settings.setEngineOverride(.appleIntelligence)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(runtimeModel.state, .idle)
        XCTAssertEqual(loader.loads.count, 1, "nothing loads while suspended")

        // Recovery: the fallback routes back, then lifts the suspension; nobody calls start.
        settings.setEngineOverride(nil)
        runtimeModel.applySystemLoadOverride(modelFilename: nil, suspendReason: nil)
        await waitUntil { self.isReady(runtimeModel) }
        XCTAssertEqual(loader.loads.count, 2)
    }

    func test_anEngineOverrideToAppleIntelligenceUnloadsUnlessTheFallbackModelIsKept() async throws {
        let rig = try makeRig()
        let (settings, runtimeModel, loader, observer) = (rig.settings, rig.runtimeModel, rig.loader, rig.observer)
        settings.setAppleLanguageFallbackEnabled(true)
        settings.setKeepsFallbackModelLoaded(false)
        observer.start()
        observer.apply()
        await waitUntil { self.isReady(runtimeModel) }

        settings.setEngineOverride(.appleIntelligence)
        await waitUntil { runtimeModel.state == .idle }

        settings.setEngineOverride(nil)
        await waitUntil { self.isReady(runtimeModel) }
        XCTAssertEqual(loader.loads.count, 2)
    }

    // MARK: - A selection arriving with an engine switch

    /// The power profile (and onboarding) switch the engine to Open Source and pick a model in the
    /// same turn. The observer's start for the old model is queued first; the selection must still
    /// win: recorded, persisted, loaded, one load at a time.
    func test_aModelSelectedTogetherWithAnEngineSwitchIsHonoured() async throws {
        let rig = try makeRig(files: ["a.gguf": 2_000, "b.gguf": 1_000], selected: "a.gguf")
        let (settings, runtimeModel, loader, observer) = (rig.settings, rig.runtimeModel, rig.loader, rig.observer)
        settings.selectEngine(.appleIntelligence)
        observer.start()
        loader.hold("a.gguf")
        defer { loader.release("a.gguf", count: 5) }

        // What `CotabbyAppEnvironment.applyPowerProfile` does for a `.llama("b.gguf")` profile.
        settings.selectEngine(.llamaOpenSource)
        let selection = Task { await runtimeModel.selectModel("b.gguf") }
        await waitUntil { !loader.loads.isEmpty }
        loader.release("a.gguf")
        await selection.value
        await waitUntil { self.isReady(runtimeModel) && runtimeModel.diagnostics.modelFilePath?.hasSuffix("b.gguf") == true }

        XCTAssertEqual(runtimeModel.selectedModelFilename, "b.gguf")
        XCTAssertEqual(UserDefaults(suiteName: suites.last!)?.string(forKey: "cotabbySelectedModelFilename"), "b.gguf")
        XCTAssertEqual(loader.loads.last, "b.gguf")
        XCTAssertEqual(loader.maximumConcurrentLoads, 1)
    }
}
