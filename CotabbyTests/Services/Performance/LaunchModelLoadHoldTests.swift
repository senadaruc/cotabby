import Combine
import Foundation
import XCTest
@testable import Cotabby

/// Pins what launch does with model loads while the load monitor's first verdict is pending: a
/// keystroke's generation or prewarm (the suggestion pipeline is already running) loads nothing and
/// fails soft; a verdict that allows loads then loads the model once; a severe verdict means the
/// model was never loaded at all. Real runtime model and manager, real monitor and fallback; only
/// the native load (`FakeLlamaLoader`) and the machine readings are stand-ins.
@MainActor
final class LaunchModelLoadHoldTests: XCTestCase {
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

    /// A verdict the test hands out.
    private final class Verdict {
        private var isIn = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func wait() async {
            guard !isIn else { return }
            await withCheckedContinuation { waiters.append($0) }
        }

        func arrive() {
            isIn = true
            waiters.forEach { $0.resume() }
            waiters.removeAll()
        }
    }

    private struct Rig {
        let loader: FakeLlamaLoader
        let manager: LlamaRuntimeManager
        let runtimeModel: RuntimeBootstrapModel
        let engine: LlamaSuggestionEngine
    }

    private func makeRig() throws -> Rig {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("LaunchModelLoadHold-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        directories.append(directory)
        try Data(count: 1_000).write(to: directory.appendingPathComponent("model.gguf"))
        let suite = "LaunchModelLoadHold-\(UUID().uuidString)"
        suites.append(suite)
        let defaults = UserDefaults(suiteName: suite)!
        defaults.set("model.gguf", forKey: "cotabbySelectedModelFilename")
        let loader = FakeLlamaLoader()
        let manager = loader.makeManager(directory: directory)
        let runtimeModel = RuntimeBootstrapModel(runtimeManager: manager, userDefaults: defaults)
        let engine = LlamaSuggestionEngine(runtimeManager: manager)
        Self.retained.append(runtimeModel)
        Self.retained.append(engine)
        return Rig(loader: loader, manager: manager, runtimeModel: runtimeModel, engine: engine)
    }

    private func hold(_ rig: Rig, verdict: @escaping @MainActor () async -> Void,
                      applyFallbackDecision: @escaping @MainActor () -> Void = {}) -> LaunchModelLoadHold {
        LaunchModelLoadHold(
            waitForVerdict: verdict,
            applyFallbackDecision: applyFallbackDecision,
            setLoadsHeld: { [weak runtimeModel = rig.runtimeModel] held in runtimeModel?.holdLoadsForLaunch(held) },
            startModels: { [weak runtimeModel = rig.runtimeModel] in runtimeModel?.startIfNeeded() }
        )
    }

    /// What the suggestion pipeline does on the first keystrokes: a prewarm, a generation, and the
    /// local-model observer starting the runtime. All of it must load nothing and fail soft.
    private func typeDuringTheHold(_ rig: Rig) async {
        let request = CotabbyTestFixtures.suggestionRequest(prefixText: "Dear team", prompt: "Dear team")
        await rig.engine.prewarm(for: request)
        do {
            _ = try await rig.engine.generateSuggestion(for: request)
            XCTFail("nothing can generate before the verdict")
        } catch SuggestionClientError.cancelled {
            // Fail soft: the pipeline treats this like a superseded request, no error state.
        } catch {
            XCTFail("a held launch must fail soft, not with \(error)")
        }
        rig.runtimeModel.startIfNeeded()
        try? await Task.sleep(nanoseconds: 50_000_000)
        if case .failed = rig.runtimeModel.state { XCTFail("no failed state for a deferred load") }
    }

    func test_nothingLoadsDuringAHeldLaunchAndAnAllowingVerdictLoadsOnce() async throws {
        let rig = try makeRig()
        let verdict = Verdict()
        let launch = hold(rig, verdict: { await verdict.wait() }).begin()

        await typeDuringTheHold(rig)
        XCTAssertEqual(rig.loader.loads, [], "no model during the launch hold")

        verdict.arrive()
        await launch.value
        await waitUntil { if case .ready = rig.runtimeModel.state { return true } else { return false } }
        XCTAssertEqual(rig.loader.loads, ["model.gguf"], "the normal start, once")
    }

    func test_aSevereVerdictMeansTheModelWasNeverLoaded() async throws {
        let rig = try makeRig()
        let monitor = try await launch(rig, readings: SystemLoadFixtures.overloadedSamples(at: [0, 2, 8, 14, 20, 26]))
        XCTAssertEqual(monitor.level, .memorySevere)
        XCTAssertNotNil(rig.runtimeModel.loadSuspensionReason)
        XCTAssertEqual(rig.loader.loads, [], "a Mac out of memory at launch never maps the model")
        monitor.setActive(false)
    }

    /// Session s963 replayed: the first two-second window read 0 MB/s on a Mac whose compressor and
    /// swap were full, and the 6.2 GB model loaded into it. Now nothing loads before the verdict,
    /// and the verdict is the memory step.
    func test_aStrainedMacWithBurstyCompressionNeverLoadsTheModel() async throws {
        let rig = try makeRig()
        let monitor = try await launch(rig, readings: SystemLoadFixtures.burstyStrainedLaunch())
        XCTAssertEqual(monitor.level, .memorySevere)
        XCTAssertEqual(rig.loader.loads, [], "no load into a Mac compressing at 100 to 200 MB/s")
        monitor.setActive(false)
    }

    /// A strained but calm Mac gets its model once the longer window is calm.
    func test_aStrainedButCalmMacLoadsTheModelOnceAtTheEndOfTheWindow() async throws {
        let rig = try makeRig()
        let monitor = try await launch(rig, readings: SystemLoadFixtures.calmStrainedLaunch())
        XCTAssertEqual(monitor.level, .normal)
        await waitUntil { if case .ready = rig.runtimeModel.state { return true } else { return false } }
        XCTAssertEqual(rig.loader.loads, ["model.gguf"])
        monitor.setActive(false)
    }

    /// Runs a launch against a real monitor reading `readings` and a real fallback, typing during
    /// the hold, and returns the monitor once the launch has started the models.
    private func launch(_ rig: Rig, readings: [SystemLoadSample]) async throws -> SystemLoadMonitor {
        let samples = Locked(readings)
        // The hold readings come a tenth of a second apart, so the keystrokes below land while the
        // verdict is still pending.
        let monitor = SystemLoadMonitor(read: { samples.next() }, sleep: { seconds in
            let hold = seconds >= SystemLoadMonitor.sampleIntervalSeconds ? 3_600_000_000_000 : 100_000_000
            try await Task.sleep(nanoseconds: UInt64(hold))
        })
        let controller = SystemLoadFallbackController(
            inputs: SystemLoadFallbackController.inputs(
                level: monitor.$level.eraseToAnyPublisher(),
                mode: Just(.balanced).eraseToAnyPublisher(),
                selectedEngine: Just(.llamaOpenSource).eraseToAnyPublisher(),
                selectedModel: rig.runtimeModel.$selectedModelFilename.eraseToAnyPublisher(),
                availableModels: rig.runtimeModel.$availableModels.eraseToAnyPublisher(),
                appleIntelligenceAvailable: Just(true).eraseToAnyPublisher()
            ),
            targets: .init(
                setEngineOverride: { _ in },
                applyRuntime: { [weak runtimeModel = rig.runtimeModel] model, reason in
                    runtimeModel?.applySystemLoadOverride(modelFilename: model, suspendReason: reason)
                },
                setMemorySuspension: { _ in },
                publishStatus: { _, _ in },
                isModelLoadable: { _ in true }
            )
        )
        Self.retained.append(monitor)
        Self.retained.append(controller)
        monitor.setActive(true)
        let launch = hold(rig, verdict: { await monitor.waitForLaunchVerdict() },
                          applyFallbackDecision: { controller.flushPendingInput() }).begin()
        await typeDuringTheHold(rig)
        await launch.value
        try? await Task.sleep(nanoseconds: 50_000_000)
        return monitor
    }

    private final class Locked: @unchecked Sendable {
        private let lock = NSLock()
        private var samples: [SystemLoadSample]
        init(_ samples: [SystemLoadSample]) { self.samples = samples }
        func next() -> SystemLoadSample? {
            lock.withLock { samples.count > 1 ? samples.removeFirst() : samples.first }
        }
    }

    private func waitUntil(timeout: TimeInterval = 5, _ condition: () -> Bool,
                           file: StaticString = #filePath, line: UInt = #line) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else { return XCTFail("timed out", file: file, line: line) }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }
}
