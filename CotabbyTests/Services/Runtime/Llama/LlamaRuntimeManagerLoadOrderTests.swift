import Foundation
import XCTest
@testable import Cotabby

/// Pins what happens to a model load that a `stop()` or a newer load overtook. The native load does
/// not observe cancellation, so the abandoned load still finishes; its result must then be thrown
/// away: it must not report the runtime ready, fill the cache, or clear the newer load's task. The
/// system-load fallback stops the runtime mid-load on its own, so these paths are routine.
@MainActor
final class LlamaRuntimeManagerLoadOrderTests: XCTestCase {
    private static var retained: [AnyObject] = []
    private var directories: [URL] = []

    override func tearDown() {
        for url in directories { try? FileManager.default.removeItem(at: url) }
        directories.removeAll()
        super.tearDown()
    }

    private func makeDirectory(_ filenames: [String]) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("LlamaRuntimeManagerLoadOrder-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        directories.append(directory)
        for filename in filenames {
            try Data("not a real model".utf8).write(to: directory.appendingPathComponent(filename))
        }
        return directory
    }

    private func makeManager(_ loader: FakeLlamaLoader, files: [String]) throws -> LlamaRuntimeManager {
        let manager = loader.makeManager(directory: try makeDirectory(files))
        Self.retained.append(manager)
        return manager
    }

    func test_aLoadOvertakenByASuspendingStopIsNeitherReadyNorCached() async throws {
        let loader = FakeLlamaLoader()
        let manager = try makeManager(loader, files: ["a.gguf"])
        manager.configureSelectedModel(filename: "a.gguf")
        loader.hold("a.gguf")

        let first = Task { @MainActor in try await manager.prepare() }
        await waitUntil { loader.loads == ["a.gguf"] }
        manager.suspendLoads(reason: "Memory is full")
        manager.stop()
        loader.release("a.gguf")

        do {
            try await first.value
            XCTFail("a load the stop abandoned must not report success")
        } catch {}
        XCTAssertEqual(manager.state, .idle, "the stopped runtime is not ready")

        manager.suspendLoads(reason: nil)
        loader.release("a.gguf")
        try await manager.prepare()
        XCTAssertEqual(loader.loads, ["a.gguf", "a.gguf"], "recovery loads again instead of trusting a stale cache")
        if case .ready = manager.state {} else { XCTFail("expected ready, got \(manager.state)") }
    }

    func test_anOvertakenLoadDoesNotClearTheNewerLoad() async throws {
        let loader = FakeLlamaLoader()
        let manager = try makeManager(loader, files: ["a.gguf", "s.gguf"])
        loader.hold("s.gguf")
        loader.hold("a.gguf")

        manager.configureSelectedModel(filename: "s.gguf")
        let smallLoad = Task { @MainActor in try? await manager.prepare() }
        await waitUntil { loader.loads == ["s.gguf"] }

        // Memory recovers while the small model is still loading: back to the user's model.
        manager.stop()
        manager.configureSelectedModel(filename: "a.gguf")
        let bigLoad = Task { @MainActor in try await manager.prepare() }
        loader.release("s.gguf")
        await smallLoad.value
        await waitUntil { loader.loads == ["s.gguf", "a.gguf"] }

        // Another request arrives while the user's model is loading: it must join that load.
        let joining = Task { @MainActor in try await manager.prepare() }
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(loader.loads, ["s.gguf", "a.gguf"], "no second load of the same model")
        XCTAssertEqual(loader.maximumConcurrentLoads, 1)
        if case .ready = manager.state { XCTFail("the abandoned small load must not report ready") }

        // Released generously, so a regression that started a second load cannot hang the test.
        loader.release("a.gguf", count: 5)
        _ = try? await bigLoad.value
        _ = try? await joining.value
        XCTAssertEqual(manager.diagnostics.modelFilePath?.hasSuffix("a.gguf"), true)
        if case .ready = manager.state {} else { XCTFail("expected ready, got \(manager.state)") }
    }
}
