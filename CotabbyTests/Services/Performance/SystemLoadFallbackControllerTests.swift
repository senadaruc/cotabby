import Combine
import Foundation
import XCTest
@testable import Cotabby

/// Pins how the system-load fallback is applied: which targets change on each transition and in
/// which order (unload before routing to Apple Intelligence; route back before allowing loads), that
/// an unchanged decision touches nothing, that the status follows the level, and that Apple
/// Intelligence refusing the language moves a full memory to the smaller local model.
@MainActor
final class SystemLoadFallbackControllerTests: XCTestCase {
    private static var retained: [AnyObject] = []

    private let big = SystemLoadFallbackPolicy.InstalledModel(filename: "big.gguf", sizeBytes: 6_000_000_000)
    private let small = SystemLoadFallbackPolicy.InstalledModel(filename: "small.gguf", sizeBytes: 3_000_000_000)

    private var inputs: PassthroughSubject<SystemLoadFallbackPolicy.Input, Never>!
    private var calls: [String] = []
    private var statuses: [String?] = []
    private var reasons: [String?] = []
    private var controller: SystemLoadFallbackController!

    override func setUp() {
        super.setUp()
        inputs = PassthroughSubject()
        calls = []
        statuses = []
        reasons = []
        controller = SystemLoadFallbackController(
            inputs: inputs.eraseToAnyPublisher(),
            targets: .init(
                setEngineOverride: { [unowned self] engine in self.calls.append("engine:\(engine?.rawValue ?? "nil")") },
                applyRuntime: { [unowned self] model, suspend in
                    self.calls.append("runtime:\(model ?? "nil"):\(suspend == nil ? "loads" : "suspended")")
                },
                setMemorySuspension: { [unowned self] reason in self.calls.append("memory:\(reason == nil ? "on" : "paused")") },
                publishStatus: { [unowned self] status, reason in
                    self.statuses.append(status)
                    self.reasons.append(reason)
                }
            ),
            // Evaluated at once, so each send can be checked on the next line. The default (one
            // main-queue turn later) is pinned by `SystemLoadFallbackRuntimeTests`.
            schedule: { work in work() }
        )
        Self.retained.append(controller)
    }

    private func send(_ level: SystemLoadLevel, mode: PerformanceTuningMode = .balanced, apple: Bool = true) {
        inputs.send(SystemLoadFallbackPolicy.Input(
            level: level, mode: mode, selectedEngine: .llamaOpenSource, selectedModelFilename: big.filename,
            installedModels: [big, small], isAppleIntelligenceAvailable: apple
        ))
    }

    func test_enteringFullMemoryUnloadsBeforeRoutingToAppleIntelligence() {
        send(.normal)
        XCTAssertEqual(calls, [], "nothing to undo at normal")
        send(.memorySevere)
        XCTAssertEqual(calls, ["runtime:nil:suspended", "memory:paused", "engine:appleIntelligence"])
        XCTAssertEqual(controller.decision.engineOverride, .appleIntelligence)
        XCTAssertEqual(statuses.last, "Memory is full: using Apple Intelligence")
    }

    func test_recoveryRoutesBackBeforeAllowingLoadsAgain() {
        send(.memorySevere)
        calls = []
        send(.normal)
        XCTAssertEqual(calls, ["engine:nil", "memory:on", "runtime:nil:loads"])
        XCTAssertEqual(controller.decision, .none)
        XCTAssertEqual(statuses.last, "Normal")
        XCTAssertNil(reasons.last ?? nil)
    }

    func test_memoryShortOnlySwitchesTheModel() {
        send(.memoryShort)
        XCTAssertEqual(calls, ["engine:nil", "memory:on", "runtime:small.gguf:loads"])
        XCTAssertEqual(reasons.last, "Memory is short: using a smaller model (small)")
    }

    func test_anUnchangedDecisionTouchesNothingButTheStatusFollowsTheLevel() {
        send(.normal)
        send(.busy)
        send(.busy, mode: .batterySaver)
        XCTAssertEqual(calls, [], "busy only holds back; no override to apply")
        XCTAssertEqual(statuses, ["Normal", "Mac is busy", "Mac is busy"])
        send(.busy, mode: .off)
        XCTAssertEqual(statuses.count, 4)
        XCTAssertNil(statuses[3], "tuning off shows no load line")
    }

    func test_maxQualityWaitsForAFullMemory() {
        send(.memoryShort, mode: .maxQuality)
        XCTAssertEqual(calls, [])
        send(.memorySevere, mode: .maxQuality)
        XCTAssertEqual(calls.last, "engine:appleIntelligence")
    }

    func test_appleRefusingTheLanguageMovesAFullMemoryToTheSmallerModel() {
        send(.memorySevere)
        calls = []
        controller.noteAppleLanguageUnsupported()
        XCTAssertEqual(calls, ["engine:nil", "memory:paused", "runtime:small.gguf:loads"])
        XCTAssertEqual(controller.decision.modelOverrideFilename, "small.gguf")

        calls = []
        controller.noteAppleLanguageUnsupported()
        XCTAssertEqual(calls, [], "noted once per episode")

        // Leaving the full step forgets the refusal: the next full memory tries Apple again.
        send(.memoryShort)
        send(.memorySevere)
        XCTAssertEqual(controller.decision.engineOverride, .appleIntelligence)
    }

    func test_aRefusalOutsideTheOverrideIsIgnored() {
        send(.memoryShort)
        calls = []
        controller.noteAppleLanguageUnsupported()
        XCTAssertEqual(calls, [])
    }

    func test_installedModelsAreMeasuredOnDiskAndUnreadableOnesLeftOut() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("SystemLoadFallback-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("a.gguf")
        try Data(count: 4_096).write(to: file)
        let models = SystemLoadFallbackController.installedModels(from: [
            RuntimeModelOption(filename: "a.gguf", url: file),
            RuntimeModelOption(filename: "gone.gguf", url: directory.appendingPathComponent("gone.gguf"))
        ])
        XCTAssertEqual(models, [SystemLoadFallbackPolicy.InstalledModel(filename: "a.gguf", sizeBytes: 4_096)])
    }
}
