import CryptoKit
import Foundation
import XCTest
@testable import Cotabby

/// Pins memory's settings file: sealed like the store, migrated once from the plain file earlier
/// builds wrote without ever losing it, and never overwritten when it cannot be read.
final class MemoryConfigurationFileTests: XCTestCase {
    private var directory: URL!
    private let key = SymmetricKey(data: Data(0..<32))
    private var vault: MemoryVault { MemoryVault(rootKey: key) }
    private var paths: MemoryEngine.Paths { MemoryEngine.Paths(dataDirectory: directory) }

    /// Every field away from its default.
    private let plainJSON = """
    {
      "answers": { "disabled_apps": ["com.apple.mail"], "enabled": true, "minimum_confidence": 0.61 },
      "index": { "chunk_overlap": 24, "chunk_size": 128, "top_k": 7, "vector_weight": 0.35 },
      "privacy": { "excluded_conversations": ["secret-chat@s.whatsapp.net"], "excluded_participants": ["Bob Example"],
                   "retention_days": 90 },
      "sources": {
        "apple_mail": { "answer_source": true, "enabled": true, "options": { "some_option": "a_value" } },
        "documents": { "answer_source": false, "enabled": false, "options": { "folder": "/tmp/notes" } }
      }
    }
    """

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("memory-settings-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        try? FileManager.default.removeItem(at: directory)
    }

    private func makeEngine() throws -> MemoryEngine {
        try MemoryEngine(
            paths: paths, rootKey: key, modelURL: directory.appendingPathComponent("none.gguf"),
            conditions: {
                EmbeddingSchedulePolicy.Conditions(isOnACPower: true, isLowPowerMode: false, thermalState: .nominal,
                                                   userIdleSeconds: 60, isGenerating: false, pendingPassages: 0)
            }
        )
    }

    private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    private func assertIsTheFixture(_ configuration: MemoryConfiguration, line: UInt = #line) {
        XCTAssertEqual(configuration.index.topK, 7, line: line)
        XCTAssertEqual(configuration.index.vectorWeight, 0.35, line: line)
        XCTAssertEqual(configuration.index.chunkSize, 128, line: line)
        XCTAssertEqual(configuration.index.chunkOverlap, 24, line: line)
        XCTAssertEqual(configuration.privacy.excludedConversations, ["secret-chat@s.whatsapp.net"], line: line)
        XCTAssertEqual(configuration.privacy.excludedParticipants, ["Bob Example"], line: line)
        XCTAssertEqual(configuration.privacy.retentionDays, 90, line: line)
        XCTAssertEqual(configuration.answers.enabled, true, line: line)
        XCTAssertEqual(configuration.answers.minimumConfidence, 0.61, line: line)
        XCTAssertEqual(configuration.answers.disabledApps, ["com.apple.mail"], line: line)
        XCTAssertEqual(configuration.sources.keys.sorted(), ["apple_mail", "documents"], line: line)
        XCTAssertEqual(configuration.sources["apple_mail"],
                       MemorySourceSettings(enabled: true, options: ["some_option": "a_value"], answerSource: true),
                       line: line)
        XCTAssertEqual(configuration.sources["documents"],
                       MemorySourceSettings(enabled: false, options: ["folder": "/tmp/notes"], answerSource: false),
                       line: line)
    }

    func test_aFreshStartWritesOnlyTheSealedFile() throws {
        let engine = try makeEngine()
        XCTAssertFalse(exists(paths.configuration), "nothing to save yet")
        try engine.updateConfiguration { $0.privacy.excludedParticipants = ["Bob Example"] }
        XCTAssertTrue(exists(paths.configuration))
        XCTAssertFalse(exists(paths.legacyConfiguration))
        let onDisk = try Data(contentsOf: paths.configuration)
        XCTAssertNil(onDisk.range(of: Data("Bob Example".utf8)))
        let mode = try FileManager.default.attributesOfItem(atPath: paths.configuration.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
    }

    func test_aPlainFileIsSealedWithEveryValueAndRemoved() throws {
        try Data(plainJSON.utf8).write(to: paths.legacyConfiguration)
        assertIsTheFixture(try makeEngine().configuration)
        XCTAssertFalse(exists(paths.legacyConfiguration))
        XCTAssertTrue(exists(paths.configuration))
        let reloaded = MemoryEngine.loadConfiguration(paths, vault: vault)
        XCTAssertEqual(reloaded.outcome, .sealed)
        assertIsTheFixture(reloaded.configuration)
    }

    /// A migration cut short between writing the sealed file and removing the plain one.
    func test_theSealedFileWinsOverALeftoverPlainOne() throws {
        var sealed = MemoryConfiguration()
        sealed.privacy.retentionDays = 30
        try MemoryEngine.saveConfiguration(sealed, to: paths.configuration, vault: vault)
        try Data(plainJSON.utf8).write(to: paths.legacyConfiguration)
        XCTAssertEqual(MemoryEngine.loadConfiguration(paths, vault: vault).configuration, sealed)
        XCTAssertFalse(exists(paths.legacyConfiguration))
    }

    func test_aSealedFileMadeWithAnotherKeyIsLeftAsItIs() throws {
        let other = MemoryVault(rootKey: SymmetricKey(size: .bits256))
        try MemoryEngine.saveConfiguration(MemoryConfiguration(), to: paths.configuration, vault: other)
        try Data(plainJSON.utf8).write(to: paths.legacyConfiguration)
        let before = try Data(contentsOf: paths.configuration)

        let engine = try makeEngine()
        XCTAssertTrue(engine.status.settingsUnreadable)
        XCTAssertEqual(engine.configuration.privacy.retentionDays, 0, "stand-in settings remove nothing")
        XCTAssertEqual(engine.configuration.enabledSourceIDs, [])
        XCTAssertEqual(try Data(contentsOf: paths.configuration), before)
        XCTAssertTrue(exists(paths.legacyConfiguration))

        try engine.updateConfiguration { $0.index.topK = 9 }
        XCTAssertFalse(engine.status.settingsUnreadable)
        XCTAssertEqual(MemoryEngine.loadConfiguration(paths, vault: vault).configuration.index.topK, 9)
    }

    func test_aDamagedPlainFileIsNeverRemoved() throws {
        let damaged = Data("{ \"privacy\": ".utf8)
        try damaged.write(to: paths.legacyConfiguration)
        let loaded = MemoryEngine.loadConfiguration(paths, vault: vault)
        XCTAssertEqual(loaded.outcome, .unreadable)
        XCTAssertFalse(exists(paths.configuration))
        try MemoryEngine.saveConfiguration(loaded.configuration, to: paths.configuration, vault: vault)
        XCTAssertEqual(MemoryEngine.loadConfiguration(paths, vault: vault).outcome, .sealed)
        XCTAssertEqual(try Data(contentsOf: paths.legacyConfiguration), damaged)
    }

    func test_aMigrationThatCannotWriteKeepsThePlainFileAndUsesIt() throws {
        try Data(plainJSON.utf8).write(to: paths.legacyConfiguration)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
        let loaded = MemoryEngine.loadConfiguration(paths, vault: vault)
        XCTAssertEqual(loaded.outcome, .migrationFailed)
        assertIsTheFixture(loaded.configuration)
        XCTAssertTrue(exists(paths.legacyConfiguration))
        XCTAssertFalse(exists(paths.configuration))
    }

    func test_aSettingsChangeReachesTheNextEngine() throws {
        try makeEngine().updateConfiguration {
            $0.privacy.excludedConversations = ["chat"]
            $0.sources["apple_mail"] = MemorySourceSettings(enabled: true)
        }
        let second = try makeEngine()
        XCTAssertEqual(second.configuration.privacy.excludedConversations, ["chat"])
        XCTAssertEqual(second.configuration.enabledSourceIDs, ["apple_mail"])
        XCTAssertFalse(second.status.settingsUnreadable)
    }
}
