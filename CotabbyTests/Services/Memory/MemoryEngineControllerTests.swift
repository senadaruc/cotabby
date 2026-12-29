import CryptoKit
import Foundation
import XCTest
@testable import Cotabby

/// Pins the memory controller's lifecycle around engines that take a while to start: a start
/// made stale by a stop or a newer start never attaches, the store is never opened while an earlier
/// engine still has it, and
/// stored memory can be deleted while memory is off, with no engine or model involved.
///
/// The engine factory is injected: the engines here are opened without loading a model, and the
/// first one can be held back to stand in for a slow model load.
@MainActor
final class MemoryEngineControllerTests: XCTestCase {
    private var root: URL!
    private var defaults: UserDefaults!
    private var suiteName = ""

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("memory-controller-\(UUID().uuidString)")
        let paths = MemoryPaths(root: root)
        try FileManager.default.createDirectory(at: paths.modelsDirectory, withIntermediateDirectories: true)
        // The controller only checks that the model file is there.
        FileManager.default.createFile(
            atPath: paths.modelsDirectory.appendingPathComponent(MemoryEngineController.embeddingModel.filename).path,
            contents: Data("GGUF".utf8)
        )
        suiteName = "memory-controller-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDownWithError() throws {
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: root)
    }

    private func makeController(
        keyStore: any TypingHistoryKeyStore = FixedKeyStore(), factory: @escaping MemoryEngineController.EngineFactory
    ) -> MemoryEngineController {
        let controller = MemoryEngineController(
            paths: MemoryPaths(root: root), userDefaults: defaults, keyStore: keyStore,
            isOnACPower: { true }, makeEngine: factory
        )
        Self.retained.append(controller)
        return controller
    }

    /// Off and on again (twice) while the first engine is still opening the store, as it is for tens
    /// of seconds after an update: nothing opens the store until the first one has stopped, and only
    /// the newest start opens it then.
    func test_aStartMadeStaleByAStopNeverAttaches() async throws {
        let gate = Gate()
        let made = EngineLog()
        let overlaps = Counter()
        let controller = makeController { paths, key, modelURL, conditions in
            if made.first.map({ !$0.isStopped }) == true { overlaps.increment() }
            let engine = try MemoryEngine(paths: paths, rootKey: key, modelURL: modelURL, conditions: conditions)
            if made.append(engine) == 1 { gate.wait() }
            return engine
        }
        controller.setEnabled(true)
        try await waitUntil { made.count == 1 }
        for _ in 0..<2 {
            controller.setEnabled(false)
            controller.setEnabled(true)
        }
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(made.count, 1, "the first one still has the store")
        XCTAssertEqual(controller.state, .starting)
        XCTAssertNil(controller.engine)

        gate.open()
        try await waitUntil { controller.state == .running }
        XCTAssertEqual(made.count, 2, "the start in between was stale before it opened anything")
        XCTAssertEqual(overlaps.value, 0)
        XCTAssertEqual(made.first?.isStopped, true)
        XCTAssertFalse(controller.engine === made.first, "the late engine is never the running one")
        XCTAssertEqual(controller.engine?.isStopped, false)
    }

    /// The same while memory is paused and resumed for the system's load: the resumed start waits too.
    func test_aResumeWaitsForTheEngineTheSuspensionInterrupted() async throws {
        let gate = Gate()
        let made = EngineLog()
        let controller = makeController { paths, key, modelURL, conditions in
            let engine = try MemoryEngine(paths: paths, rootKey: key, modelURL: modelURL, conditions: conditions)
            if made.append(engine) == 1 { gate.wait() }
            return engine
        }
        controller.setEnabled(true)
        try await waitUntil { made.count == 1 }
        controller.suspend(reason: "Memory is full")
        XCTAssertEqual(controller.state, .paused("Memory is full"))
        controller.resume()
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(made.count, 1)
        XCTAssertEqual(controller.state, .starting)
        gate.open()
        try await waitUntil { controller.state == .running }
        XCTAssertEqual(made.count, 2)
        XCTAssertEqual(made.first?.isStopped, true)
    }

    /// Off and on again while the store is being deleted: the new engine opens after the files are
    /// gone, never the files being removed.
    func test_aStartDuringADeletionOpensTheNewStore() async throws {
        let made = EngineLog()
        let controller = makeController { paths, key, modelURL, conditions in
            let engine = try MemoryEngine(paths: paths, rootKey: key, modelURL: modelURL, conditions: conditions)
            made.append(engine)
            return engine
        }
        controller.setEnabled(true)
        try await waitUntil { controller.state == .running }
        let deletion = controller.deleteMemoryData()
        controller.setEnabled(false)
        controller.setEnabled(true)
        await deletion.value
        try await waitUntil { controller.state == .running }
        XCTAssertEqual(made.count, 2)
        XCTAssertTrue(controller.hasStoredMemory, "the running engine's file is the one on disk")
    }

    /// Sealed settings and no key in the Keychain: nothing makes a new key behind the user's back.
    /// Deleting the memory is the consent; the old settings file stays.
    func test_aLostKeyIsNotReplacedUntilTheMemoryIsDeleted() async throws {
        let paths = MemoryEngine.Paths(dataDirectory: MemoryPaths(root: root).dataDirectory)
        try FileManager.default.createDirectory(at: paths.dataDirectory, withIntermediateDirectories: true)
        let lost = MemoryVault(rootKey: SymmetricKey(size: .bits256))
        try MemoryEngine.saveConfiguration(MemoryConfiguration(), to: paths.configuration, vault: lost)
        let sealed = try Data(contentsOf: paths.configuration)
        let keys = EmptyKeyStore()
        let controller = makeController(keyStore: keys) { paths, key, modelURL, conditions in
            try MemoryEngine(paths: paths, rootKey: key, modelURL: modelURL, conditions: conditions)
        }

        controller.setEnabled(true)
        try await waitUntil { controller.state == .keyMismatch }
        XCTAssertNil(try keys.existingKey())

        await controller.deleteMemoryData().value
        try await waitUntil { controller.state == .running }
        XCTAssertNotNil(try keys.existingKey())
        XCTAssertTrue(controller.status.settingsUnreadable)
        XCTAssertThrowsError(try XCTUnwrap(controller.engine).updateConfiguration { $0.index.topK = 9 })
        XCTAssertEqual(try Data(contentsOf: paths.configuration), sealed)
    }

    /// Memory switched off still lets the user delete what it stored; nothing starts.
    func test_storedMemoryCanBeDeletedWhileMemoryIsOff() async throws {
        let made = EngineLog()
        let controller = makeController { paths, key, modelURL, conditions in
            let engine = try MemoryEngine(paths: paths, rootKey: key, modelURL: modelURL, conditions: conditions)
            made.append(engine)
            return engine
        }
        let store = MemoryEngine.Paths(dataDirectory: MemoryPaths(root: root).dataDirectory).store
        try FileManager.default.createDirectory(at: store.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: store.path, contents: Data("db".utf8))
        FileManager.default.createFile(atPath: store.path + "-wal", contents: Data("wal".utf8))
        XCTAssertTrue(controller.hasStoredMemory)

        await controller.deleteMemoryData().value
        XCTAssertFalse(controller.hasStoredMemory)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.path + "-wal"))
        XCTAssertEqual(controller.state, .disabled)
        XCTAssertEqual(made.count, 0, "deleting needs no engine")
    }

    /// A full memory unloads the engine without touching the user's switch; recovery starts it
    /// again, and nothing starts it while paused.
    func test_aSuspensionUnloadsWithoutTurningMemoryOffAndResumeStartsItAgain() async throws {
        let made = EngineLog()
        let controller = makeController { paths, key, modelURL, conditions in
            let engine = try MemoryEngine(paths: paths, rootKey: key, modelURL: modelURL, conditions: conditions)
            made.append(engine)
            return engine
        }
        controller.setEnabled(true)
        try await waitUntil { controller.state == .running }
        let first = try XCTUnwrap(controller.engine)

        controller.suspend(reason: "Memory is full")
        XCTAssertEqual(controller.state, .paused("Memory is full"))
        XCTAssertTrue(controller.isEnabled, "the saved switch stays on")
        try await waitUntil { first.isStopped }

        controller.setEnabled(false)
        controller.setEnabled(true)
        XCTAssertEqual(controller.state, .paused("Memory is full"), "the switch cannot start it while paused")
        XCTAssertEqual(made.count, 1)

        controller.resume()
        try await waitUntil { controller.state == .running }
        XCTAssertEqual(made.count, 2)
    }

    /// Memory switched off stays off through a suspension and its end.
    func test_aSuspensionWhileMemoryIsOffChangesNothing() {
        let controller = makeController { _, _, _, _ in
            XCTFail("no engine may start")
            throw TimedOut()
        }
        controller.suspend(reason: "Memory is full")
        XCTAssertEqual(controller.state, .disabled)
        controller.resume()
        XCTAssertEqual(controller.state, .disabled)
    }

    /// While launch waits for the load monitor's verdict, nothing starts the embedding model, not
    /// even the user's switch; the launch's own start after the verdict does.
    func test_aLaunchHoldDefersEveryStartUntilItIsReleased() async throws {
        let made = EngineLog()
        let controller = makeController { paths, key, modelURL, conditions in
            let engine = try MemoryEngine(paths: paths, rootKey: key, modelURL: modelURL, conditions: conditions)
            made.append(engine)
            return engine
        }
        controller.holdForLaunch(true)
        controller.setEnabled(true)
        controller.restart()
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(made.count, 0, "no embedding model during the launch hold")
        XCTAssertNotEqual(controller.state, .running)

        controller.holdForLaunch(false)
        controller.startIfEnabled()
        try await waitUntil { controller.state == .running }
        XCTAssertEqual(made.count, 1)
    }

    private struct TimedOut: Error {}

    private func waitUntil(timeout: TimeInterval = 5, _ condition: () -> Bool,
                           file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else {
                XCTFail("timed out", file: file, line: line)
                throw TimedOut()
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    private static var retained: [AnyObject] = []
}

/// A key store with one fixed key (no Keychain).
private nonisolated struct FixedKeyStore: TypingHistoryKeyStore {
    func existingKey() throws -> SymmetricKey? { SymmetricKey(data: Data(0..<32)) }
    func createKey() throws -> SymmetricKey { SymmetricKey(data: Data(0..<32)) }
    func deleteKey() throws {}
}

/// A Keychain that has no key until one is created.
private nonisolated final class EmptyKeyStore: TypingHistoryKeyStore, @unchecked Sendable {
    private let lock = NSLock()
    private var key: SymmetricKey?

    func existingKey() throws -> SymmetricKey? { lock.withLock { key } }
    func createKey() throws -> SymmetricKey {
        lock.withLock {
            let created = SymmetricKey(size: .bits256)
            key = created
            return created
        }
    }
    func deleteKey() throws { lock.withLock { key = nil } }
}

/// Holds the first engine's start back until the test opens it.
private nonisolated final class Gate: @unchecked Sendable {
    private let semaphore = DispatchSemaphore(value: 0)
    func wait() { semaphore.wait() }
    func open() { semaphore.signal() }
}

private nonisolated final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
}

/// The engines the factory made, in order.
private nonisolated final class EngineLog: @unchecked Sendable {
    private let lock = NSLock()
    private var engines: [MemoryEngine] = []

    @discardableResult
    func append(_ engine: MemoryEngine) -> Int {
        lock.lock()
        defer { lock.unlock() }
        engines.append(engine)
        return engines.count
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return engines.count
    }

    var first: MemoryEngine? {
        lock.lock()
        defer { lock.unlock() }
        return engines.first
    }
}
