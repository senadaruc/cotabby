import Foundation
@testable import Cotabby

/// Stands in for the native llama.cpp load (`LlamaRuntimeManager.Loader`) so runtime-lifecycle tests
/// can run the manager's real task, cache and unload bookkeeping without a GGUF. It records every
/// load and how many ran at once, and can hold a model's loads until the test releases them, which
/// is how a test makes a load finish after a `stop()` or a newer load.
///
/// Locked because loads run on detached tasks.
nonisolated final class FakeLlamaLoader: @unchecked Sendable {
    private let lock = NSLock()
    private var gates: [String: DispatchSemaphore] = [:]
    private var loadedNames: [String] = []
    private var active = 0
    private var peak = 0

    /// Every load started, by model filename, in order.
    var loads: [String] { lock.withLock { loadedNames } }
    /// The most loads that ever ran at the same time.
    var maximumConcurrentLoads: Int { lock.withLock { peak } }

    /// Makes every later load of `filename` wait until `release(_:)`.
    func hold(_ filename: String) {
        lock.withLock { gates[filename] = DispatchSemaphore(value: 0) }
    }

    /// Lets `count` held loads of `filename` finish.
    func release(_ filename: String, count: Int = 1) {
        let gate = lock.withLock { gates[filename] }
        for _ in 0..<count { gate?.signal() }
    }

    func load(_ resolved: ResolvedLlamaRuntime, _ configuration: LlamaRuntimeConfiguration) throws -> PreparedLlamaRuntime {
        let name = resolved.modelFileURL.lastPathComponent
        let gate: DispatchSemaphore? = lock.withLock {
            loadedNames.append(name)
            active += 1
            peak = max(peak, active)
            return gates[name]
        }
        gate?.wait()
        lock.withLock { active -= 1 }
        return PreparedLlamaRuntime(
            resolvedRuntime: resolved,
            contextWindowTokens: Int(configuration.contextWindowTokens),
            batchSize: Int(configuration.batchSize),
            threadCount: 1,
            gpuLayerCount: 0,
            backendName: "fake"
        )
    }

    /// A manager over `directory` whose loads go through this loader.
    @MainActor
    func makeManager(directory: URL) -> LlamaRuntimeManager {
        LlamaRuntimeManager(
            configuration: LlamaRuntimeConfiguration(
                runtimeDirectoryPath: directory.path, preferredModelNames: [],
                contextWindowTokens: 512, batchSize: 128, gpuLayerCount: 0
            ),
            runtimeLocator: BundledRuntimeLocator(),
            load: { [self] in try load($0, $1) }
        )
    }
}
