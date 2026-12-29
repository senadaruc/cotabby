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

    private func makeEngine(embedding: any PassageEmbedding = EmbeddingCore()) throws -> MemoryEngine {
        try MemoryEngine(
            paths: paths, rootKey: key, modelURL: directory.appendingPathComponent("none.gguf"),
            conditions: {
                EmbeddingSchedulePolicy.Conditions(isOnACPower: true, isLowPowerMode: false, thermalState: .nominal,
                                                   userIdleSeconds: 60, isGenerating: false, pendingPassages: 0)
            },
            embedding: embedding
        )
    }

    private func record(_ text: String, daysAgo: Double, in conversation: String = "chat") -> MemoryIngestRecord {
        MemoryIngestRecord(
            sourceMessageID: text, conversationID: conversation, conversationTitle: "Chat", sender: "Ayşe", isFromMe: false,
            timestamp: Date().addingTimeInterval(-daysAgo * 86_400), text: text, participants: [], subject: nil
        )
    }

    /// A sealed file this key cannot open.
    private func writeForeignSealedFile() throws -> Data {
        let other = MemoryVault(rootKey: SymmetricKey(size: .bits256))
        try MemoryEngine.saveConfiguration(MemoryConfiguration(), to: paths.configuration, vault: other)
        return try Data(contentsOf: paths.configuration)
    }

    private func mode(_ url: URL) throws -> Int? {
        try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
    }

    private func storedMessages(_ engine: MemoryEngine) -> Int? {
        engine.sources().first { $0.id == "apple_mail" }?.stats.messages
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
        XCTAssertEqual(try mode(paths.configuration), 0o600)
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

    /// The plain file is then the only readable copy of the lists: it is used, and it stays through
    /// every launch until its values are in a sealed file that reads back.
    func test_anUnreadableSealedFileUsesThePlainOneAndKeepsBoth() throws {
        let before = try writeForeignSealedFile()
        try Data(plainJSON.utf8).write(to: paths.legacyConfiguration)

        for _ in 0..<2 {
            let engine = try makeEngine()
            XCTAssertTrue(engine.status.settingsUnreadable)
            XCTAssertTrue(engine.status.plainSettingsInUse)
            assertIsTheFixture(engine.configuration)
            XCTAssertThrowsError(try engine.updateConfiguration { $0.index.topK = 9 })
            assertIsTheFixture(engine.configuration)
            XCTAssertEqual(try Data(contentsOf: paths.configuration), before)
            XCTAssertEqual(try Data(contentsOf: paths.legacyConfiguration), Data(plainJSON.utf8))
        }

        let engine = try makeEngine()
        try engine.replaceUnreadableSettings()
        XCTAssertFalse(engine.status.settingsUnreadable)
        XCTAssertFalse(exists(paths.legacyConfiguration))
        XCTAssertEqual(try Data(contentsOf: paths.unreadableConfiguration), before)
        XCTAssertEqual(try mode(paths.unreadableConfiguration), 0o600)
        let next = MemoryEngine.loadConfiguration(paths, vault: vault)
        XCTAssertEqual(next.outcome, .sealed)
        XCTAssertEqual(next.configuration, engine.configuration)
    }

    /// The plain file may be older than the lost settings, so confirming the reset must neither
    /// apply its retention limit nor switch its sources on.
    func test_theResetKeepsTheListsDeletesNothingAndLeavesEverySourceOff() throws {
        let first = try makeEngine()
        try first.updateConfiguration {
            $0.sources["apple_mail"] = MemorySourceSettings(enabled: true)
            $0.privacy.retentionDays = 0
        }
        try first.ingest(source: "apple_mail", records: [record("from long ago", daysAgo: 800)], cursor: "1")
        _ = try writeForeignSealedFile()
        try Data(plainJSON.utf8).write(to: paths.legacyConfiguration)

        let engine = try makeEngine()
        XCTAssertEqual(engine.configuration.privacy.retentionDays, 90)
        XCTAssertEqual(engine.configuration.enabledSourceIDs, ["apple_mail"])
        try engine.replaceUnreadableSettings()

        XCTAssertEqual(storedMessages(engine), 1)
        XCTAssertEqual(engine.cursor(source: "apple_mail"), "1")
        let configuration = engine.configuration
        XCTAssertEqual(configuration.enabledSourceIDs, [])
        XCTAssertEqual(configuration.privacy.retentionDays, 0)
        XCTAssertEqual(configuration.privacy.excludedConversations, ["secret-chat@s.whatsapp.net"])
        XCTAssertEqual(configuration.privacy.excludedParticipants, ["Bob Example"])
        XCTAssertEqual(configuration.index.topK, 7)
        XCTAssertEqual(configuration.answers.disabledApps, ["com.apple.mail"])
        XCTAssertEqual(configuration.sources["apple_mail"]?.options, ["some_option": "a_value"])
        XCTAssertEqual(configuration.sources["apple_mail"]?.answerSource, true)

        // The next launch's purge applies the lists and no retention limit.
        let next = try makeEngine(embedding: IdleEmbedder())
        try next.start()
        defer { next.stop() }
        XCTAssertEqual(storedMessages(next), 1)
    }

    /// The lists the reset carries over delete nothing by themselves, as its dialog says; the next
    /// start applies them.
    func test_theResetLeavesMessagesOnTheKeptListsToTheNextStart() throws {
        let first = try makeEngine()
        try first.updateConfiguration {
            $0.sources["apple_mail"] = MemorySourceSettings(enabled: true)
            $0.privacy.retentionDays = 0
        }
        try first.ingest(source: "apple_mail", records: [
            record("on the list", daysAgo: 1, in: "secret-chat@s.whatsapp.net"), record("not on it", daysAgo: 1)
        ], cursor: "1")
        _ = try writeForeignSealedFile()
        try Data(plainJSON.utf8).write(to: paths.legacyConfiguration)

        let engine = try makeEngine(embedding: IdleEmbedder())
        try engine.start()
        XCTAssertEqual(storedMessages(engine), 2, "nothing is purged while the settings are unreadable")
        try engine.replaceUnreadableSettings()
        XCTAssertEqual(engine.configuration.privacy.excludedConversations, ["secret-chat@s.whatsapp.net"])
        XCTAssertEqual(storedMessages(engine), 2)
        engine.stop()

        let next = try makeEngine(embedding: IdleEmbedder())
        try next.start()
        defer { next.stop() }
        XCTAssertEqual(storedMessages(next), 1)
        XCTAssertEqual(next.latestMessages(source: "apple_mail", conversationID: "chat", limit: 5).map(\.text), ["not on it"])
    }

    /// The older plain file may have a source on that was switched off since, so no kind of search
    /// uses its sources.
    func test_unreadableSettingsSearchNothing() throws {
        let first = try makeEngine()
        try first.updateConfiguration {
            $0.sources["apple_mail"] = MemorySourceSettings(enabled: true)
            $0.privacy.retentionDays = 0
        }
        try first.ingest(source: "apple_mail", records: [record("the invoice", daysAgo: 1, in: "7|ayse@example.com")], cursor: "1")
        var everything = MemoryEngine.Scope()
        everything.global = true
        var exact = MemoryEngine.Scope()
        exact.conversation = ("apple_mail", "7|ayse@example.com")
        XCTAssertEqual(first.search(query: "invoice", scope: exact).hits.count, 1)
        _ = try writeForeignSealedFile()

        for hasPlain in [true, false] {
            if hasPlain {
                try Data(plainJSON.utf8).write(to: paths.legacyConfiguration)
            } else {
                try FileManager.default.removeItem(at: paths.legacyConfiguration)
            }
            let engine = try makeEngine(embedding: IdleEmbedder())
            XCTAssertEqual(engine.status.plainSettingsInUse, hasPlain)
            XCTAssertEqual(engine.configuration.enabledSourceIDs, hasPlain ? ["apple_mail"] : [])
            try engine.start()
            defer { engine.stop() }
            var next: Int64? = 0
            while let rowID = next { next = try engine.addKeywordPage(after: rowID) }
            XCTAssertTrue(engine.search(query: "invoice", scope: everything).hits.isEmpty)
            XCTAssertTrue(engine.search(query: "invoice", scope: exact).hits.isEmpty)
            XCTAssertTrue(engine.answerSearch(question: "invoice", sources: ["apple_mail"],
                                              currentConversation: ("apple_mail", "7|ayse@example.com"), excludingRecordIDs: []).hits.isEmpty)
            XCTAssertTrue(engine.findConversations(title: "Chat", sources: ["apple_mail"]).isEmpty)
            XCTAssertTrue(engine.recentConversations(sources: ["apple_mail"], limit: 5).isEmpty)
        }
    }

    /// A never-remember entry whose save fails is not in force, does not look it, and is still a
    /// change when it is tried again.
    func test_aFailedSaveChangesNothingAndTheRetryPurges() throws {
        let engine = try makeEngine()
        try engine.updateConfiguration {
            $0.sources["apple_mail"] = MemorySourceSettings(enabled: true)
            $0.privacy.retentionDays = 0
        }
        try engine.ingest(source: "apple_mail", records: [record("private", daysAgo: 1)], cursor: "1")
        let before = engine.configuration
        let onDisk = try Data(contentsOf: paths.configuration)

        // No new file can be made in the folder; the store's own files are open already.
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
        XCTAssertThrowsError(try engine.updateConfiguration { $0.privacy.excludedConversations = ["chat"] })
        XCTAssertEqual(engine.configuration, before)
        XCTAssertEqual(try Data(contentsOf: paths.configuration), onDisk)
        XCTAssertEqual(storedMessages(engine), 1)

        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        try engine.updateConfiguration { $0.privacy.excludedConversations = ["chat"] }
        XCTAssertEqual(storedMessages(engine), 0)
        XCTAssertEqual(MemoryEngine.loadConfiguration(paths, vault: vault).configuration.privacy.excludedConversations, ["chat"])
    }

    /// Wrong key or cut short, with nothing else to go by: writes are refused until the user starts
    /// over, and the old file is kept under another name, replacing an earlier one.
    func test_unreadableSettingsAreReplacedOnlyOnRequest() throws {
        for damage in ["another key", "truncated"] {
            var before = try writeForeignSealedFile()
            if damage == "truncated" {
                try MemoryEngine.saveConfiguration(MemoryConfiguration(), to: paths.configuration, vault: vault)
                before = try Data(contentsOf: paths.configuration).prefix(20)
                try before.write(to: paths.configuration)
            }
            let engine = try makeEngine()
            XCTAssertTrue(engine.status.settingsUnreadable, damage)
            XCTAssertThrowsError(try engine.updateConfiguration { $0.index.topK = 9 }, damage) {
                XCTAssertEqual($0 as? MemoryEngine.SettingsError, .unreadable)
            }
            XCTAssertEqual(try Data(contentsOf: paths.configuration), before, damage)

            try engine.replaceUnreadableSettings()
            XCTAssertEqual(try Data(contentsOf: paths.unreadableConfiguration), before, damage)
            XCTAssertEqual(engine.configuration.privacy.retentionDays, 0)
            XCTAssertEqual(MemoryEngine.loadConfiguration(paths, vault: vault).outcome, .sealed, damage)
            try engine.updateConfiguration { $0.index.topK = 9 }
            XCTAssertEqual(MemoryEngine.loadConfiguration(paths, vault: vault).configuration.index.topK, 9)
        }
    }

    /// A running engine with unreadable settings removes nothing, even with a retention limit from
    /// the plain file in force, and stores nothing.
    func test_aRunningEngineWithUnreadableSettingsNeitherPurgesNorStores() throws {
        let first = try makeEngine()
        try first.updateConfiguration {
            $0.sources["apple_mail"] = MemorySourceSettings(enabled: true)
            $0.privacy.retentionDays = 0
        }
        try first.ingest(source: "apple_mail", records: [record("from long ago", daysAgo: 800)], cursor: "1")
        _ = try writeForeignSealedFile()
        try Data(plainJSON.utf8).write(to: paths.legacyConfiguration)

        let engine = try makeEngine(embedding: IdleEmbedder())
        try engine.start()
        defer { engine.stop() }
        XCTAssertEqual(engine.configuration.privacy.retentionDays, 90)
        XCTAssertEqual(storedMessages(engine), 1)
        let result = try engine.ingest(source: "apple_mail", records: [record("new today", daysAgo: 0)], cursor: "2")
        XCTAssertEqual(result.stored, 0)
        XCTAssertEqual(engine.cursor(source: "apple_mail"), "1")
        XCTAssertEqual(try engine.forget(source: "apple_mail", conversationsNotIn: []), 0)
        XCTAssertEqual(storedMessages(engine), 1)
    }

    func test_aDamagedPlainFileIsKeptAndSetAsideOnlyOnRequest() throws {
        let damaged = Data("{ \"privacy\": ".utf8)
        try damaged.write(to: paths.legacyConfiguration)
        let engine = try makeEngine()
        XCTAssertTrue(engine.status.settingsUnreadable)
        XCTAssertThrowsError(try engine.updateConfiguration { $0.index.topK = 9 })
        XCTAssertFalse(exists(paths.configuration))
        try engine.replaceUnreadableSettings()
        XCTAssertEqual(try Data(contentsOf: paths.unreadableLegacyConfiguration), damaged)
        XCTAssertEqual(try mode(paths.unreadableLegacyConfiguration), 0o600)
        XCTAssertEqual(MemoryEngine.loadConfiguration(paths, vault: vault).outcome, .sealed)
    }

    func test_aPlainFileThatCannotBeRemovedOrReadIsReported() throws {
        try Data(plainJSON.utf8).write(to: paths.legacyConfiguration)
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: paths.legacyConfiguration.path)
        defer {
            try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: paths.legacyConfiguration.path)
        }
        let migrated = MemoryEngine.loadConfiguration(paths, vault: vault)
        XCTAssertEqual(migrated.outcome, .migrated)
        XCTAssertEqual(migrated.leftover, .notRemoved)
        XCTAssertEqual(MemoryEngine.loadConfiguration(paths, vault: vault).leftover, .notRemoved)

        try FileManager.default.setAttributes([.immutable: false], ofItemAtPath: paths.legacyConfiguration.path)
        try Data("{".utf8).write(to: paths.legacyConfiguration)
        XCTAssertEqual(try makeEngine().status.plainSettingsLeftover, .unreadable)
        XCTAssertTrue(exists(paths.legacyConfiguration))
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

/// Loads nothing and embeds nothing: enough to start an engine without a model.
private final class IdleEmbedder: PassageEmbedding, @unchecked Sendable {
    func load(modelPath: String) throws {}
    func unload() {}
    func embedQuery(_ text: String, task: EmbeddingCore.QueryTask) throws -> [Float] { [1] }
    func embedPassages(_ texts: [String]) throws -> [[Float]] { texts.map { _ in [1] } }
}
