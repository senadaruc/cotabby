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

    private func makeRig() throws -> Rig {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("LocalModelDemand-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        directories.append(directory)
        try Data(count: 1_000).write(to: directory.appendingPathComponent("model.gguf"))
        let suite = "LocalModelDemand-\(UUID().uuidString)"
        suites.append(suite)
        let defaults = UserDefaults(suiteName: suite)!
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
}
