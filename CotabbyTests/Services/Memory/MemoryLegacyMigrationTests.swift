import Combine
import CryptoKit
import Foundation
import SQLite3
import XCTest
@testable import Cotabby

/// Pins the upgrade of a memory store and settings written by earlier builds of this fork, before
/// record ids were keyed and before mail conversations split by audience:
/// - the store opens with its key, nothing is deleted, and the sources whose conversations changed
///   are read again once (their cursors reset; the cloud drives' are not);
/// - a re-read message is renamed in place from its legacy id (no duplicate), keeps its vectors when
///   it did not move, and moves to its new conversation when it did, leaving no empty conversation
///   or stray participant behind;
/// - a message the source no longer has (an old Teams month) stays, and is renamed if read later;
/// - the memory switch moves from `cotabbyMemoryServiceEnabled` to `cotabbyMemoryEnabled`, the
///   settings file keeps every answer setting, and the store's paths are the ones earlier builds used;
/// - the keyword tables (HMAC tags of every word) are dropped and their space reclaimed, whatever
///   point an earlier attempt was interrupted at, with every message, vector and cursor kept.
///
/// The fixture is a store written through `MemoryStore` and then given the shape the earlier code
/// left on disk with plain SQL (its record ids, `legacyRecordID`, and no `record_ids` mark), since
/// the earlier code differs from today's only in those ids and in what its readers produced, which
/// the records here reproduce. Everything lives in a temporary folder with a fixed test key.
final class MemoryLegacyMigrationTests: XCTestCase {
    private var directory: URL!
    private let key = SymmetricKey(data: Data(0..<32))

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("memory-migration-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private var storeURL: URL { directory.appendingPathComponent("messages.sqlite") }

    /// `availableCapacity` is the free disk space the store is told of; plenty unless given.
    private func openStore(availableCapacity: Int64? = .max) throws -> MemoryStore {
        try MemoryStore(path: storeURL, vault: MemoryVault(rootKey: key), availableCapacity: { _ in availableCapacity })
    }

    private func record(
        _ id: String, _ conversation: String, _ text: String, sender: String = "Ayşe", me: Bool = false,
        title: String, participants: [String], subject: String? = nil, at seconds: TimeInterval = 1_790_000_000
    ) -> MemoryIngestRecord {
        MemoryIngestRecord(
            sourceMessageID: id, conversationID: conversation, conversationTitle: title, sender: sender, isFromMe: me,
            timestamp: Date(timeIntervalSince1970: seconds), text: text, participants: participants, subject: subject
        )
    }

    // MARK: - The earlier build's data

    /// What the earlier readers produced: Mail's thread id alone, a WhatsApp group without its
    /// marker, a Teams chat, and an old Teams message the cache no longer holds.
    private var oldMail: [MemoryIngestRecord] {
        [
            record("101", "7", "The invoice for September is attached", sender: "Ayşe Yılmaz", title: "Invoice",
                   participants: ["ayse@example.com"], subject: "Invoice"),
            record("102", "7", "Thanks, paid today", sender: "Alex", me: true, title: "Invoice",
                   participants: ["ayse@example.com"], subject: "Invoice")
        ]
    }

    private var oldWhatsApp: [MemoryIngestRecord] {
        [
            record("w1", "ayse@s.whatsapp.net", "see you at the station", title: "Ayşe", participants: ["ayse@s.whatsapp.net"]),
            record("w2", "trip@g.us", "the train leaves at nine", title: "Trip", participants: ["ayse@s.whatsapp.net"])
        ]
    }

    private var teams: [MemoryIngestRecord] {
        [
            record("chat/1", "chat", "the release moved to Friday", sender: "Sam Archer", title: "Sam Archer",
                   participants: ["8:orgid:sam"]),
            record("chat/0", "chat", "kick-off notes from the spring", sender: "Sam Archer", title: "Sam Archer",
                   participants: ["8:orgid:sam"], at: 1_760_000_000)
        ]
    }

    /// Writes the earlier build's store: its records, a vector per message, cursors for every
    /// source, and then the earlier record ids, the earlier participant rule for mail (the
    /// sender's display name was a participant), and no `record_ids` mark.
    private func writeEarlierBuildStore() throws {
        do {
            let store = try openStore()
            try store.upsert(source: "apple_mail", records: oldMail)
            try store.upsert(source: "whatsapp", records: oldWhatsApp)
            try store.upsert(source: "teams", records: teams)
            try store.upsert(source: "icloud_drive", records: [
                record("notes.txt#0", "notes.txt", "The office opens at eight", sender: "notes", me: true,
                       title: "notes", participants: [])
            ])
            let pending = try store.unindexedMessages(sources: ["apple_mail", "whatsapp", "teams", "icloud_drive"], limit: 100)
            try store.saveIndexEntries(pending.map { message in
                (message, [(passageID: message.recordID, vector: [UInt16](repeating: 15360, count: 4)),
                           (passageID: message.recordID + "#1", vector: [UInt16](repeating: 15360, count: 4))])
            }, model: "model@1")
            for source in ["apple_mail", "whatsapp", "teams", "icloud_drive", "outlook"] {
                try store.setCursor("cursor-\(source)", source: source)
            }
        }
        let database = try RawDatabase(storeURL)
        defer { database.close() }
        let all = [("apple_mail", oldMail), ("whatsapp", oldWhatsApp), ("teams", teams),
                   ("icloud_drive", [record("notes.txt#0", "notes.txt", "", title: "", participants: [])])]
        let store = try openStore()
        for (source, records) in all {
            for record in records {
                let keyed = store.recordID(source: source, sourceMessageID: record.sourceMessageID)
                let legacy = MemoryStore.legacyRecordID(source: source, sourceMessageID: record.sourceMessageID)
                try database.exec("UPDATE messages SET record_id = '\(legacy)' WHERE record_id = '\(keyed)'")
                try database.exec("""
                    UPDATE vectors SET record_id = '\(legacy)', passage_id = '\(legacy)' || substr(passage_id, \(keyed.count + 1))
                    WHERE record_id = '\(keyed)'
                    """)
            }
        }
        try addKeywordTables(to: database)
        // The earlier rule also made a mail sender's display name a participant of the thread.
        let thread = store.conversationKey(source: "apple_mail", conversationID: "7")
        let name = ParticipantNormalizer.normalize("Ayşe Yılmaz")
        let sealed = try store.vault.seal(name).map { String(format: "%02x", $0) }.joined()
        try database.exec("""
            INSERT INTO participants(source, conv_key, participant_tag, participant)
            VALUES ('apple_mail', '\(thread)', '\(store.participantTag(name))', x'\(sealed)')
            """)
        try database.exec("DELETE FROM meta WHERE key = 'record_ids'")
    }

    /// The keyword tables as earlier builds had them, with rows for every message, and no mark that
    /// they were ever removed.
    private func addKeywordTables(to database: RawDatabase, termsPerMessage: Int = 400) throws {
        try database.exec("""
            CREATE TABLE terms (tag TEXT NOT NULL, record_id TEXT NOT NULL, tf INTEGER NOT NULL,
                                PRIMARY KEY (tag, record_id)) WITHOUT ROWID;
            CREATE INDEX terms_record ON terms(record_id);
            CREATE TABLE term_documents (record_id TEXT PRIMARY KEY, source TEXT NOT NULL, length INTEGER NOT NULL);
            WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < \(termsPerMessage))
            INSERT INTO terms SELECT 'oldtermtag' || i, record_id, 1 FROM messages, n;
            INSERT INTO term_documents SELECT record_id, source, \(termsPerMessage) FROM messages;
            DELETE FROM meta WHERE key IN ('keyword_index', 'vacuum_pending');
            """)
    }

    // MARK: - Keyword tables

    /// Everything in the store that is not about keywords, as one string per table.
    private func contents() throws -> [String: String] {
        let database = try MemoryDatabase(path: storeURL.path)
        var contents: [String: String] = [:]
        for table in ["messages", "conversations", "participants", "cursors", "sync_checks", "vectors"] {
            let rows = try database.rows("SELECT * FROM \(table)").map { row in
                row.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value.data?.base64EncodedString() ?? "\($0.value)")" }.joined(separator: ",")
            }
            contents[table] = rows.sorted().joined(separator: "\n")
        }
        return contents
    }

    private func assertNoKeywordTables(pending: Int, file: StaticString = #filePath, line: UInt = #line) throws {
        let database = try RawDatabase(storeURL)
        defer { database.close() }
        XCTAssertEqual(try database.count("SELECT COUNT(*) FROM sqlite_master WHERE name LIKE '%term%'"), 0, file: file, line: line)
        XCTAssertEqual(try database.count("SELECT COUNT(*) FROM meta WHERE key = 'keyword_index'"), 1, file: file, line: line)
        XCTAssertEqual(try database.count("SELECT COUNT(*) FROM meta WHERE key = 'vacuum_pending'"), pending, file: file, line: line)
    }

    /// Whether a tag of the old tables can be read in the store's files, as someone holding them could.
    private func holdsOldTags() -> Bool {
        ["", "-wal"].contains { suffix in
            FileManager.default.contents(atPath: storeURL.path + suffix)?.range(of: Data("oldtermtag".utf8)) != nil
        }
    }

    private func openEngine() throws -> MemoryEngine {
        try MemoryEngine(
            paths: MemoryEngine.Paths(dataDirectory: directory), rootKey: key,
            modelURL: directory.appendingPathComponent("none.gguf"),
            conditions: {
                EmbeddingSchedulePolicy.Conditions(isOnACPower: true, isLowPowerMode: false, thermalState: .nominal,
                                                   userIdleSeconds: 60, isGenerating: false, pendingPassages: 0)
            },
            embedding: StillEmbedder()
        )
    }

    private func assertIntact(_ before: [String: String], file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertEqual(try contents(), before, file: file, line: line)
        let check = try MemoryDatabase(path: storeURL.path).rows("PRAGMA integrity_check")
        XCTAssertEqual(check, [["integrity_check": .text("ok")]], file: file, line: line)
    }

    private func fileSize() throws -> Int {
        try XCTUnwrap(FileManager.default.attributesOfItem(atPath: storeURL.path)[.size] as? Int)
    }

    /// A store of today with its record ids already keyed, and the keyword tables put back.
    /// `indexingAll` gives every message but the set-aside one a vector of `model`.
    private func writeStoreWithKeywordTables(model: String = "model@1", indexingAll: Bool = false) throws {
        do {
            let store = try openStore()
            try store.upsert(source: "teams", records: teams)
            try store.upsert(source: "apple_mail", records: oldMail)
            try store.setAside(recordIDs: [store.recordID(source: "apple_mail", sourceMessageID: "101")])
            let messages = try store.unindexedMessages(sources: indexingAll ? ["teams", "apple_mail"] : ["teams"], limit: 10)
            try store.saveIndexEntries(messages.map { ($0, [($0.recordID, [UInt16](repeating: 15360, count: 4))]) }, model: model)
            try store.setCursor("12", source: "teams")
            try store.setChecked(source: "teams", at: Date(timeIntervalSince1970: 100))
        }
        let database = try RawDatabase(storeURL)
        defer { database.close() }
        try addKeywordTables(to: database, termsPerMessage: 5000)
        try database.exec("PRAGMA wal_checkpoint(TRUNCATE)")
    }

    func test_theKeywordTablesAreDroppedAndNothingElseIs() throws {
        try writeStoreWithKeywordTables()
        let before = try contents()
        let sizeBefore = try fileSize()
        do {
            let store = try openStore()
            XCTAssertEqual(store.keywordTableRemoval, .reclaimedSpace)
            XCTAssertEqual(try store.sourceStats("teams").pending, 0)
            XCTAssertEqual(try store.setAsideCount(sources: ["apple_mail"]), 1)
            XCTAssertEqual(try store.cursor(source: "teams"), "12")
        }
        try assertNoKeywordTables(pending: 0)
        XCTAssertEqual(try contents(), before)
        XCTAssertLessThan(try fileSize(), sizeBefore / 4, "the space is given back")
        XCTAssertFalse(holdsOldTags())

        XCTAssertEqual(try openStore().keywordTableRemoval, .nothingToDo, "opening again is a no-op")
        XCTAssertEqual(try contents(), before)
    }

    /// Stopped after the drop was committed and before the VACUUM (or its mark) was: the next open
    /// finishes, the tables being gone already.
    func test_aKeywordTableRemovalInterruptedBeforeTheVacuumIsFinishedLater() throws {
        try writeStoreWithKeywordTables()
        let before = try contents()
        let sizeBefore = try fileSize()
        do {
            let database = try RawDatabase(storeURL)
            defer { database.close() }
            try database.exec("""
                BEGIN; DROP TABLE terms; DROP TABLE term_documents;
                INSERT INTO meta(key, value) VALUES ('keyword_index', x'00'), ('vacuum_pending', x'31'); COMMIT;
                """)
        }
        XCTAssertEqual(try openStore().keywordTableRemoval, .reclaimedSpace)
        try assertNoKeywordTables(pending: 0)
        XCTAssertEqual(try contents(), before)
        XCTAssertLessThan(try fileSize(), sizeBefore / 4)
        XCTAssertEqual(try openStore().keywordTableRemoval, .nothingToDo)
    }

    /// A VACUUM that fails leaves a store that opens and works, without the old tags in its free
    /// pages; the next open tries again.
    func test_aFailedVacuumDoesNotKeepTheStoreFromOpening() throws {
        try writeStoreWithKeywordTables()
        let before = try contents()
        let sizeBefore = try fileSize()
        XCTAssertTrue(holdsOldTags())
        let database = try RawDatabase(storeURL)
        try database.makeVacuumFail()
        for _ in 0..<2 {
            let store = try openStore()
            guard case .spaceNotReclaimed(let reason) = store.keywordTableRemoval else { return XCTFail("the VACUUM should have failed") }
            XCTAssertTrue(reason.contains(RawDatabase.functionName), reason)
            XCTAssertFalse(store.holdsOldWordTags)
            XCTAssertFalse(holdsOldTags())
            try assertNoKeywordTables(pending: 1)
            XCTAssertEqual(try contents(), before)
            XCTAssertLessThan(try fileSize(), sizeBefore + 100_000, "overwriting the free pages does not grow the file")
        }
        try database.letVacuumSucceed()
        database.close()
        XCTAssertEqual(try openStore().keywordTableRemoval, .reclaimedSpace)
        try assertNoKeywordTables(pending: 0)
        XCTAssertEqual(try contents(), before)
    }

    /// Without room for a VACUUM none is tried: the tables go, their bytes are overwritten once, and
    /// the space is given back by the first open that has room.
    func test_withTooLittleDiskSpaceTheTagsAreOverwrittenAndTheVacuumWaits() throws {
        try writeStoreWithKeywordTables()
        let before = try contents()
        let sizeBefore = try fileSize()
        guard case .spaceNotReclaimed(let reason) = try openStore(availableCapacity: 1).keywordTableRemoval else {
            return XCTFail("there was no room for a VACUUM")
        }
        XCTAssertTrue(reason.contains("free disk space"), reason)
        XCTAssertFalse(holdsOldTags())
        try assertNoKeywordTables(pending: 1)
        try assertIntact(before)
        XCTAssertGreaterThanOrEqual(try fileSize(), sizeBefore, "not shrunk")

        let scrubbed = try Data(contentsOf: storeURL)
        guard case .spaceNotReclaimed = try openStore(availableCapacity: 1).keywordTableRemoval else { return XCTFail("still no room") }
        XCTAssertEqual(try Data(contentsOf: storeURL), scrubbed, "overwritten once, not at every open")

        XCTAssertEqual(try openStore().keywordTableRemoval, .reclaimedSpace)
        try assertNoKeywordTables(pending: 0)
        try assertIntact(before)
        XCTAssertLessThan(try fileSize(), sizeBefore / 4)
    }

    /// A volume that does not say how much is free gets its VACUUM tried.
    func test_withUnknownDiskSpaceTheVacuumIsTried() throws {
        try writeStoreWithKeywordTables()
        let before = try contents()
        XCTAssertEqual(try openStore(availableCapacity: nil).keywordTableRemoval, .reclaimedSpace)
        try assertNoKeywordTables(pending: 0)
        try assertIntact(before)
    }

    /// Stopped while the free pages were being overwritten: the scratch table is there and the mark
    /// is not. The next open starts over and finishes, with or without room for a VACUUM.
    func test_anInterruptedOverwriteIsFinishedAtTheNextOpen() throws {
        try writeStoreWithKeywordTables()
        let before = try contents()
        do {
            let database = try RawDatabase(storeURL)
            defer { database.close() }
            try database.exec("PRAGMA secure_delete = OFF")
            try database.exec("""
                BEGIN; DROP TABLE terms; DROP TABLE term_documents;
                INSERT INTO meta(key, value) VALUES ('keyword_index', x'00'), ('vacuum_pending', x'31'); COMMIT;
                CREATE TABLE free_page_scrub (id INTEGER PRIMARY KEY, zeros BLOB NOT NULL);
                INSERT INTO free_page_scrub(zeros) VALUES (zeroblob(200000));
                PRAGMA wal_checkpoint(TRUNCATE);
                """)
        }
        XCTAssertTrue(holdsOldTags())
        guard case .spaceNotReclaimed = try openStore(availableCapacity: 1).keywordTableRemoval else { return XCTFail("no room") }
        XCTAssertFalse(holdsOldTags())
        try assertNoKeywordTables(pending: 1)
        do {
            let database = try RawDatabase(storeURL)
            defer { database.close() }
            XCTAssertEqual(try database.count("SELECT COUNT(*) FROM sqlite_master WHERE name = 'free_page_scrub'"), 0)
            XCTAssertEqual(try database.count("SELECT COUNT(*) FROM meta WHERE key = 'scrubbed'"), 1)
        }
        try assertIntact(before)
        XCTAssertEqual(try openStore().keywordTableRemoval, .reclaimedSpace)
        try assertIntact(before)
    }

    /// While another connection reads an older state of the store, nothing in its file can be
    /// replaced: neither the VACUUM nor the overwriting takes effect, and the store says so instead
    /// of taking either for done. (Each waits out SQLite's five-second busy timeout.)
    func test_tagsThatCannotBeRemovedAreReportedAndTriedAgain() throws {
        try writeStoreWithKeywordTables()
        let before = try contents()
        let reader = try RawDatabase(storeURL)
        try reader.exec("BEGIN; SELECT COUNT(*) FROM terms")
        let engine = try openEngine()
        XCTAssertTrue(engine.status.holdsOldWordTags, "for the pane")
        XCTAssertTrue(holdsOldTags())
        try assertNoKeywordTables(pending: 1)
        XCTAssertEqual(try contents(), before)
        try reader.exec("COMMIT")
        reader.close()

        // "Delete All" shrinks the file too, and so finishes the removal without a relaunch.
        try engine.deleteEverything()
        XCTAssertFalse(engine.status.holdsOldWordTags)
        XCTAssertFalse(holdsOldTags())
        try assertNoKeywordTables(pending: 0)
        try assertIntact(try contents())
    }

    /// Going back to an earlier build creates and fills the tables again; coming forward drops them
    /// again, although the store already has the mark.
    func test_keywordTablesAnEarlierBuildPutBackAreDroppedAgain() throws {
        _ = try openStore()
        try writeStoreWithKeywordTables()
        do {
            let database = try RawDatabase(storeURL)
            defer { database.close() }
            try database.exec("INSERT INTO meta(key, value) VALUES ('keyword_index', x'00')")
        }
        let before = try contents()
        XCTAssertEqual(try openStore().keywordTableRemoval, .reclaimedSpace)
        try assertNoKeywordTables(pending: 0)
        XCTAssertEqual(try contents(), before)
    }

    func test_aNewStoreHasNoKeywordTablesToRemove() throws {
        XCTAssertEqual(try openStore().keywordTableRemoval, .nothingToDo)
        try assertNoKeywordTables(pending: 0)
    }

    /// When the file cannot be shrunk, "Delete All" still empties memory: the error is reported, but
    /// the indexes and the caches' generation follow what was deleted.
    func test_deletingEverythingEmptiesTheIndexesEvenWhenTheVacuumFails() throws {
        let engine = try openEngine()
        try engine.updateConfiguration { $0.sources["teams"] = MemorySourceSettings(enabled: true) }
        do {
            // One message with a vector, so that loading the engine puts something in both indexes.
            let store = try openStore()
            try store.upsert(source: "teams", records: [record("1", "chat", "the release moved", title: "Sam", participants: [], at: Date().timeIntervalSince1970)])
            let message = try XCTUnwrap(try store.unindexedMessages(sources: ["teams"], limit: 1).first)
            try store.saveIndexEntries([(message, [(message.recordID, HalfPrecision.encode([1, 0, 0, 0]))])], model: engine.modelIdentifier)
        }
        try engine.start()
        defer { engine.stop() }
        XCTAssertEqual(engine.status.passages, 1)
        XCTAssertNil(try engine.addKeywordPage(after: 0))
        XCTAssertEqual(engine.keywords.documentCount, 1)

        let database = try RawDatabase(storeURL)
        defer { database.close() }
        try database.makeVacuumFail()
        let generation = engine.dataGeneration
        XCTAssertThrowsError(try engine.deleteEverything())
        XCTAssertEqual(try database.count("SELECT COUNT(*) FROM messages"), 0)
        XCTAssertEqual(engine.status.passages, 0)
        XCTAssertEqual(engine.keywords.documentCount, 0)
        XCTAssertEqual(engine.dataGeneration, generation + 2, "before the removal and after")
    }

    /// The whole upgrade as the app runs it: an earlier build's store and plain settings, opened by
    /// the controller, stopped, and started again. Nothing the user has is lost or changed, and the
    /// second start finds nothing left to migrate.
    @MainActor
    func test_theControllerUpgradesAnEarlierStoreOnceAndLosesNothing() async throws {
        let memory = MemoryPaths(root: directory)
        directory = memory.dataDirectory  // Where this file's helpers find the store.
        addTeardownBlock { try? FileManager.default.removeItem(at: memory.root) }
        for folder in [memory.dataDirectory, memory.modelsDirectory] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let modelFile = MemoryEngineController.embeddingModel.filename
        try Data("GGUF".utf8).write(to: memory.modelsDirectory.appendingPathComponent(modelFile))
        // As the engine names it (the file's name and size), or the vectors would be another model's.
        try writeStoreWithKeywordTables(model: (modelFile as NSString).deletingPathExtension + "@4", indexingAll: true)
        let paths = MemoryEngine.Paths(dataDirectory: memory.dataDirectory)
        let plain = Data("""
        {
          "answers": { "disabled_apps": ["com.apple.mail"], "enabled": true, "minimum_confidence": 0.61 },
          "index": { "chunk_overlap": 24, "chunk_size": 128, "top_k": 7, "vector_weight": 0.35 },
          "privacy": { "excluded_conversations": ["other@s.whatsapp.net"], "excluded_participants": ["Bob Example"],
                       "retention_days": 0 },
          "sources": { "apple_mail": { "answer_source": true, "enabled": true, "options": {} },
                       "teams": { "enabled": true, "options": {} } }
        }
        """.utf8)
        try plain.write(to: paths.legacyConfiguration)
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let settings = try decoder.decode(MemoryConfiguration.self, from: plain)
        XCTAssertNotEqual(settings, MemoryConfiguration())
        let before = try contents()
        XCTAssertEqual(before["vectors"]?.split(separator: "\n").count, 3)
        XCTAssertTrue(holdsOldTags())

        let suite = "cotabby-memory-migration-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: MemoryEngineController.enabledDefaultsKey)
        let embedder = ChoosyEmbedder(refusing: "The invoice for September is attached")
        let controller = MemoryEngineController(
            paths: memory, userDefaults: defaults, keyStore: FixedKeyStore(key: key), isOnACPower: { true },
            makeEngine: { paths, key, modelURL, _ in
                let engine = try MemoryEngine(paths: paths, rootKey: key, modelURL: modelURL, conditions: {
                    EmbeddingSchedulePolicy.Conditions(isOnACPower: true, isLowPowerMode: false, thermalState: .nominal,
                                                       userIdleSeconds: 60, isGenerating: false, pendingPassages: 0)
                }, embedding: embedder)
                try engine.start()
                return engine
            }
        )
        Self.retained.append(controller)
        var preparations = 0
        let observation = controller.$isPreparingStore.sink { if $0 { preparations += 1 } }
        defer { observation.cancel() }

        var schemaVersion: Int?
        for launch in 1...2 {
            controller.startIfEnabled()
            let deadline = Date().addingTimeInterval(20)
            func isSettled() -> Bool {
                guard let status = controller.engine?.status else { return false }
                return status.keywordIndexReady && status.setAsideMessages == 1 && status.pendingMessages == 0
                    && !status.isIndexing && embedder.refusals == launch
            }
            while !isSettled(), Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
            XCTAssertTrue(isSettled(), "launch \(launch), \(controller.state)")
            XCTAssertEqual(controller.engine?.configuration, settings)
            XCTAssertEqual(controller.engine?.status.passages, 3)
            XCTAssertEqual(controller.engine?.cursor(source: "teams"), "12")
            XCTAssertEqual(controller.engine?.keywords.documentCount, 4)
            await controller.stop().value

            XCTAssertEqual(preparations, 1, "launch \(launch): said while the file is rewritten, and only then")
            XCTAssertEqual(embedder.refusals, launch, "the set-aside message is tried once per launch")
            try assertIntact(before)
            try assertNoKeywordTables(pending: 0)
            XCTAssertFalse(holdsOldTags())
            XCTAssertFalse(FileManager.default.fileExists(atPath: paths.legacyConfiguration.path))
            let sealed = MemoryEngine.loadConfiguration(paths, vault: MemoryVault(rootKey: key))
            XCTAssertEqual(sealed.outcome, .sealed)
            XCTAssertEqual(sealed.configuration, settings)
            // Every VACUUM and every dropped or created table moves it.
            let database = try RawDatabase(storeURL)
            defer { database.close() }
            let version = try database.count("PRAGMA schema_version")
            if let schemaVersion { XCTAssertEqual(version, schemaVersion, "the second start rewrites nothing") }
            schemaVersion = version
        }
    }

    // MARK: - Record ids

    /// The id earlier builds derived, as their own known-answer test pinned it.
    func test_theLegacyRecordIDIsTheOneEarlierBuildsWrote() throws {
        XCTAssertEqual(MemoryStore.legacyRecordID(source: "whatsapp", sourceMessageID: "A1"), "whatsapp:86da5e534dac21b0e09b")
        let keyed = try openStore().recordID(source: "whatsapp", sourceMessageID: "A1")
        XCTAssertEqual(keyed.count, "whatsapp:".count + 32, "keyed ids are longer, so the two shapes never collide")
    }

    func test_anEarlierBuildsStoreOpensWithItsKeyAndRereadsOnlyTheSourcesThatChanged() throws {
        try writeEarlierBuildStore()
        let before = try RawDatabase(storeURL)
        let messagesBefore = try before.count("SELECT COUNT(*) FROM messages")
        let vectorsBefore = try before.count("SELECT COUNT(*) FROM vectors")
        before.close()

        let store = try openStore()
        XCTAssertEqual(store.openingMigration.rereadSources, ["apple_mail", "whatsapp", "teams"],
                       "outlook has no legacy rows here, and the cloud drives are never re-read")
        XCTAssertEqual(store.openingMigration.legacyRecords, 7)
        XCTAssertNil(try store.cursor(source: "apple_mail"))
        XCTAssertNil(try store.cursor(source: "whatsapp"))
        XCTAssertNil(try store.cursor(source: "teams"))
        XCTAssertEqual(try store.cursor(source: "icloud_drive"), "cursor-icloud_drive", "no download of every cloud file")
        XCTAssertEqual(try store.cursor(source: "outlook"), "cursor-outlook")

        let after = try RawDatabase(storeURL)
        defer { after.close() }
        XCTAssertEqual(try after.count("SELECT COUNT(*) FROM messages"), messagesBefore, "opening deletes nothing")
        XCTAssertEqual(try after.count("SELECT COUNT(*) FROM vectors"), vectorsBefore)
        XCTAssertEqual(try after.count("SELECT COUNT(*) FROM meta WHERE key = 'record_ids'"), 1)

        // A second open is not a second migration: the cursors the re-read writes stay.
        try store.setCursor("12", source: "apple_mail")
        let reopened = try openStore()
        XCTAssertEqual(reopened.openingMigration.rereadSources, [])
        XCTAssertEqual(try reopened.cursor(source: "apple_mail"), "12")
    }

    func test_rereadingRenamesInPlaceKeepsVectorsAndMovesMailWithoutDuplicatesOrOrphans() throws {
        try writeEarlierBuildStore()
        let store = try openStore()
        // Before: the group and the 1:1 chat had the same people, so each could stand for the other.
        let ayse = ["ayse@s.whatsapp.net", "Ayşe"]
        XCTAssertEqual(try store.conversationsSeenBy(audience: ayse, excluding: nil).count, 2)

        // Today's readers: mail split by audience, the WhatsApp group with its marker. The old Teams
        // month is gone from the cache, so only the newer message is read.
        let audience = MailAudience.conversationID(thread: "7", people: ["ayse@example.com"])
        let newMail = oldMail.map {
            record($0.sourceMessageID, audience, $0.text, sender: $0.sender, me: $0.isFromMe, title: $0.conversationTitle,
                   participants: $0.participants, subject: $0.subject)
        }
        let newWhatsApp = [
            oldWhatsApp[0],
            record("w2", "trip@g.us", "the train leaves at nine", title: "Trip",
                   participants: ["ayse@s.whatsapp.net", WhatsAppHistoryReader.groupMarker + "trip@g.us"])
        ]
        let mail = try store.upsert(source: "apple_mail", records: newMail)
        let chats = try store.upsert(source: "whatsapp", records: newWhatsApp)
        let work = try store.upsert(source: "teams", records: [teams[0]])

        // Renamed, never duplicated.
        let database = try RawDatabase(storeURL)
        defer { database.close() }
        XCTAssertEqual(try database.count("SELECT COUNT(*) FROM messages"), 7)
        XCTAssertEqual(mail.legacyRecordIDs.count, 2)
        XCTAssertEqual(Set(mail.adoptedRecordIDs), Set(newMail.map { store.recordID(source: "apple_mail", sourceMessageID: $0.sourceMessageID) }))
        XCTAssertEqual(try database.count(
            "SELECT COUNT(*) FROM messages WHERE length(record_id) = length(source) + 21"), 2,
            "left with legacy ids: the Teams message the cache no longer has, and the cloud file not read again")

        // Unmoved chats keep their vectors (renamed with their passages) and stay indexed.
        XCTAssertEqual(chats.changed, 0)
        XCTAssertEqual(work.changed, 0)
        let teamsID = store.recordID(source: "teams", sourceMessageID: "chat/1")
        XCTAssertEqual(Set(try store.vectors(model: "model@1", recordIDs: [teamsID]).map(\.passageID)), [teamsID, teamsID + "#1"])
        XCTAssertEqual(try store.sourceStats("teams").pending, 0)
        XCTAssertEqual(try store.sourceStats("whatsapp").pending, 0)

        // Mail moved to its audience conversation: indexed again there, and the old thread (with the
        // display-name participant the earlier rule added) is gone.
        XCTAssertEqual(Set(mail.replacedRecordIDs), Set(mail.adoptedRecordIDs))
        XCTAssertEqual(try store.sourceStats("apple_mail").pending, 2)
        XCTAssertEqual(try store.sourceStats("apple_mail").conversations, 1)
        XCTAssertNil(try store.conversation(source: "apple_mail", conversationID: "7"))
        XCTAssertEqual(try store.conversation(source: "apple_mail", conversationID: audience)?.participants, ["ayse@example.com"])
        XCTAssertEqual(try database.count("SELECT COUNT(*) FROM participants WHERE source = 'apple_mail'"), 1)
        XCTAssertEqual(try database.count("""
            SELECT COUNT(*) FROM conversations c WHERE NOT EXISTS
            (SELECT 1 FROM messages m WHERE m.source = c.source AND m.conv_key = c.conv_key)
            """), 0, "no empty conversation left anywhere")

        // The group now has its marker, so it never stands for the 1:1 chat with Ayşe.
        let seen = try store.conversationsSeenBy(audience: ayse, excluding: nil)
        XCTAssertEqual(seen.map(\.conversationKey), [store.conversationKey(source: "whatsapp", conversationID: "ayse@s.whatsapp.net")])

        // The old Teams month stays searchable, and is renamed when it is read again.
        XCTAssertEqual(try store.keywordSearch(query: "kick-off notes", conversations: [
            ("teams", store.conversationKey(source: "teams", conversationID: "chat"))
        ], limit: 5).map(\.text), ["kick-off notes from the spring"])
        let late = try store.upsert(source: "teams", records: [teams[1]])
        XCTAssertEqual(late.adoptedRecordIDs, [store.recordID(source: "teams", sourceMessageID: "chat/0")])
        XCTAssertEqual(try database.count("SELECT COUNT(*) FROM messages WHERE source = 'teams'"), 2)
    }

    /// The engine's side: a store from an earlier build ingests through `MemoryEngine` without a
    /// duplicate, and a lookup by meaning keeps finding the renamed rows' vectors.
    func test_theEngineIngestsAnEarlierStoreWithoutDuplicates() throws {
        try writeEarlierBuildStore()
        let paths = MemoryEngine.Paths(dataDirectory: directory)
        XCTAssertEqual(paths.store, storeURL)
        let engine = try MemoryEngine(
            paths: paths, rootKey: key, modelURL: directory.appendingPathComponent("none.gguf"),
            conditions: {
                EmbeddingSchedulePolicy.Conditions(isOnACPower: true, isLowPowerMode: false, thermalState: .nominal,
                                                   userIdleSeconds: 60, isGenerating: false, pendingPassages: 0)
            }
        )
        try engine.updateConfiguration {
            $0.sources["whatsapp"] = MemorySourceSettings(enabled: true)
            $0.privacy.retentionDays = 0
        }
        XCTAssertNil(engine.cursor(source: "whatsapp"), "read again from the start")
        // The keyword index is built from the rows under their legacy ids; the renames follow.
        XCTAssertNil(try engine.addKeywordPage(after: 0))
        let legacy = MemoryStore.legacyRecordID(source: "whatsapp", sourceMessageID: "w1")
        XCTAssertEqual(engine.keywords.search(query: "station", sources: ["whatsapp"], limit: 5), [legacy])
        try engine.ingest(source: "whatsapp", records: oldWhatsApp, cursor: "2")
        try engine.ingest(source: "whatsapp", records: oldWhatsApp, cursor: "2")
        let keyed = try openStore().recordID(source: "whatsapp", sourceMessageID: "w1")
        XCTAssertEqual(engine.keywords.search(query: "station", sources: ["whatsapp"], limit: 5), [keyed])
        XCTAssertEqual(engine.keywords.documentCount, 7)
        XCTAssertEqual(engine.sources().first { $0.id == "whatsapp" }?.stats.messages, 2)
        var scope = MemoryEngine.Scope()
        scope.title = "Ayşe"
        scope.sources = ["whatsapp"]
        XCTAssertEqual(engine.search(query: "station", scope: scope).hits.map(\.text), ["see you at the station"])
    }

    /// A never-remember entry saved under a mail thread's earlier id keeps covering the audience
    /// conversations the thread is split into now, so a re-read never brings that mail back.
    func test_aNeverRememberedThreadStaysForgottenAfterItSplitsByAudience() throws {
        XCTAssertTrue(MemoryEngine.isExcluded(conversationID: "7|ayse@example.com", by: ["7"]))
        XCTAssertTrue(MemoryEngine.isExcluded(conversationID: "thread-7|ayse@example.com", by: ["thread-7"]))
        XCTAssertTrue(MemoryEngine.isExcluded(conversationID: "hx-topic:invoice|ayse@example.com", by: ["hx-topic:invoice"]))
        XCTAssertTrue(MemoryEngine.isExcluded(conversationID: "ayse@s.whatsapp.net", by: ["ayse@s.whatsapp.net"]))
        XCTAssertFalse(MemoryEngine.isExcluded(conversationID: "17|ayse@example.com", by: ["7"]))
        XCTAssertFalse(MemoryEngine.isExcluded(conversationID: "ayse@s.whatsapp.net", by: []))
        // "|" is legal in an address's local part and in a sender someone else chose: the thread
        // entry must still cover the conversation, whichever "|" ends the thread.
        XCTAssertTrue(MemoryEngine.isExcluded(conversationID: "7|a|b@example.com,c@example.org", by: ["7"]))
        XCTAssertTrue(MemoryEngine.isExcluded(
            conversationID: MailAudience.conversationID(thread: "7", people: ["x|y@example.com"]), by: ["7"]
        ))
        XCTAssertTrue(MemoryEngine.isExcluded(conversationID: "hx-topic:invoice|evil|ayse@example.com", by: ["hx-topic:invoice"]))
        // A sender containing "|", in the id New Outlook's reader builds.
        let fromSender = OutlookHistoryReader.hxConversation(
            messageID: "m1", topic: "Invoice", sender: "mallory|x@example.org", isOwnAddress: false
        ).id
        XCTAssertTrue(MemoryEngine.isExcluded(conversationID: fromSender, by: ["hx-topic:invoice"]))
        // A thread or topic that itself contains "|".
        XCTAssertTrue(MemoryEngine.isExcluded(conversationID: "hx-topic:q3|budget|ayse@example.com", by: ["hx-topic:q3|budget"]))
        XCTAssertTrue(MemoryEngine.isExcluded(conversationID: "thread|7|ayse@example.com", by: ["thread|7"]))
        XCTAssertFalse(MemoryEngine.isExcluded(conversationID: "hx-topic:q3|budget|ayse@example.com", by: ["hx-topic:q3|b"]))

        let engine = try MemoryEngine(
            paths: MemoryEngine.Paths(dataDirectory: directory), rootKey: key,
            modelURL: directory.appendingPathComponent("none.gguf"),
            conditions: {
                EmbeddingSchedulePolicy.Conditions(isOnACPower: true, isLowPowerMode: false, thermalState: .nominal,
                                                   userIdleSeconds: 60, isGenerating: false, pendingPassages: 0)
            }
        )
        try engine.updateConfiguration {
            $0.sources["apple_mail"] = MemorySourceSettings(enabled: true)
            $0.privacy.excludedConversations = ["7"]
            $0.privacy.retentionDays = 0
        }
        let audience = MailAudience.conversationID(thread: "7", people: ["ayse@example.com"])
        let result = try engine.ingest(source: "apple_mail", records: [
            record("101", audience, "The invoice for September is attached", title: "Invoice",
                   participants: ["ayse@example.com"], subject: "Invoice")
        ], cursor: nil)
        XCTAssertEqual(result.stored, 0)
        XCTAssertEqual(result.dropped, 1)
        let spoofed = MailAudience.conversationID(thread: "7", people: ["mallory|x@example.org"])
        let second = try engine.ingest(source: "apple_mail", records: [
            record("102", spoofed, "Please resend the invoice", title: "Invoice",
                   participants: ["mallory|x@example.org"], subject: "Invoice")
        ], cursor: nil)
        XCTAssertEqual(second.stored, 0, "a \"|\" in a participant does not get excluded mail stored")
    }

    /// Two rows for one message (the legacy one and a keyed one) leave one, and no empty
    /// conversation behind.
    func test_aLegacyDuplicateIsDroppedWithItsEmptyConversation() throws {
        do {
            let store = try openStore()
            try store.upsert(source: "teams", records: [teams[0]])
        }
        // Give the same message a second, legacy row in a conversation of its own.
        let database = try RawDatabase(storeURL)
        defer { database.close() }
        let probe = try openStore()
        let keyed = probe.recordID(source: "teams", sourceMessageID: "chat/1")
        let legacy = MemoryStore.legacyRecordID(source: "teams", sourceMessageID: "chat/1")
        let oldKey = probe.conversationKey(source: "teams", conversationID: "old-chat")
        try database.exec("""
            INSERT INTO messages SELECT '\(legacy)', source, '\(oldKey)', sender, is_from_me, timestamp, subject, text,
            text_tag, indexed FROM messages WHERE record_id = '\(keyed)'
            """)
        try database.exec("""
            INSERT INTO conversations SELECT source, '\(oldKey)', conversation_id, title, title_tag, last_timestamp
            FROM conversations WHERE source = 'teams'
            """)
        try database.exec("DELETE FROM meta WHERE key = 'record_ids'")
        XCTAssertEqual(try database.count("SELECT COUNT(*) FROM conversations"), 2)

        let store = try openStore()
        let result = try store.upsert(source: "teams", records: [teams[0]])
        XCTAssertEqual(result.legacyRecordIDs, [legacy])
        XCTAssertEqual(result.adoptedRecordIDs, [])
        XCTAssertEqual(try database.count("SELECT COUNT(*) FROM messages"), 1)
        XCTAssertEqual(try database.count("SELECT COUNT(*) FROM conversations"), 1)
    }

    // MARK: - Settings and paths

    func test_theMemorySwitchMovesToItsNewKeyAndKeepsTheUsersValue() throws {
        let suite = "cotabby-memory-migration-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        defaults.set(true, forKey: MemoryEngineController.legacyEnabledDefaultsKey)
        MemoryEngineController.migrateEnabledFlag(in: defaults)
        XCTAssertEqual(defaults.object(forKey: MemoryEngineController.enabledDefaultsKey) as? Bool, true)
        XCTAssertEqual(defaults.object(forKey: MemoryEngineController.legacyEnabledDefaultsKey) as? Bool, true,
                       "kept for going back to an earlier build")

        // The new key, once written, wins.
        defaults.set(false, forKey: MemoryEngineController.enabledDefaultsKey)
        MemoryEngineController.migrateEnabledFlag(in: defaults)
        XCTAssertEqual(defaults.object(forKey: MemoryEngineController.enabledDefaultsKey) as? Bool, false)

        // Never set: stays unset (off).
        let fresh = "cotabby-memory-migration-\(UUID().uuidString)"
        let empty = try XCTUnwrap(UserDefaults(suiteName: fresh))
        defer { empty.removePersistentDomain(forName: fresh) }
        MemoryEngineController.migrateEnabledFlag(in: empty)
        XCTAssertNil(empty.object(forKey: MemoryEngineController.enabledDefaultsKey))
    }

    @MainActor
    func test_theControllerReadsTheSwitchAnEarlierBuildSaved() throws {
        let suite = "cotabby-memory-migration-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "cotabbyMemoryServiceEnabled")
        let controller = MemoryEngineController(
            paths: MemoryPaths(root: directory), userDefaults: defaults, keyStore: FixedKeyStore(key: key),
            isOnACPower: { true }
        )
        Self.retained.append(controller)
        XCTAssertTrue(controller.isEnabled)
    }

    func test_thePathsAreTheOnesEarlierBuildsUsed() {
        let paths = MemoryPaths(root: URL(fileURLWithPath: "/Users/someone/Library/Application Support/Cotabby Dev/Memory"))
        XCTAssertEqual(paths.dataDirectory.path, "/Users/someone/Library/Application Support/Cotabby Dev/Memory/data")
        XCTAssertEqual(paths.modelsDirectory.path, "/Users/someone/Library/Application Support/Cotabby Dev/Memory/Models")
        XCTAssertEqual(MemoryEngine.Paths(dataDirectory: paths.dataDirectory).store.lastPathComponent, "messages.sqlite")
        XCTAssertEqual(MemoryEngine.Paths(dataDirectory: paths.dataDirectory).configuration.lastPathComponent, "config.sealed")
        XCTAssertEqual(MemoryEngine.Paths(dataDirectory: paths.dataDirectory).legacyConfiguration.lastPathComponent,
                       "config.json")
        XCTAssertTrue(MemoryPaths.standard().root.path.hasSuffix("/Memory"))
        // The Python leftovers never include the store, its settings or the model.
        let doomed = Set(paths.obsoleteItems.map(\.path))
        XCTAssertFalse(doomed.contains { $0.hasPrefix(paths.modelsDirectory.path) })
        XCTAssertFalse(doomed.contains(MemoryEngine.Paths(dataDirectory: paths.dataDirectory).store.path))
        XCTAssertFalse(doomed.contains(paths.dataDirectory.path))
    }

    /// A settings file as the earlier build wrote it, with answer settings and per-source choices:
    /// everything survives a load and save by this build.
    func test_anEarlierSettingsFileKeepsEveryChoice() throws {
        let paths = MemoryEngine.Paths(dataDirectory: directory)
        let vault = MemoryVault(rootKey: SymmetricKey(data: Data(0..<32)))
        try Data("""
        {
          "answers": { "disabled_apps": ["com.apple.mail"], "enabled": true, "minimum_confidence": 0.6 },
          "index": { "chunk_overlap": 20, "chunk_size": 120, "top_k": 5, "vector_weight": 0.5 },
          "privacy": { "excluded_conversations": ["x@s.whatsapp.net"], "excluded_participants": ["bob"], "retention_days": 90 },
          "sources": {
            "teams": { "answer_source": true, "enabled": true, "options": {} },
            "whatsapp": { "enabled": true, "options": {} },
            "documents": { "answer_source": false, "enabled": false, "options": { "folder": "/tmp/notes" } }
          }
        }
        """.utf8).write(to: paths.legacyConfiguration)
        let loaded = MemoryEngine.loadConfiguration(paths, vault: vault).configuration
        try MemoryEngine.saveConfiguration(loaded, to: paths.configuration, vault: vault)
        let saved = MemoryEngine.loadConfiguration(paths, vault: vault).configuration
        XCTAssertEqual(saved, loaded)
        XCTAssertEqual(saved.answers.enabled, true)
        XCTAssertEqual(saved.answers.minimumConfidence, 0.6)
        XCTAssertEqual(saved.answers.disabledApps, ["com.apple.mail"])
        XCTAssertEqual(saved.sources["teams"]?.answerSource, true)
        XCTAssertNil(saved.sources["whatsapp"]?.answerSource, "an untouched choice stays untouched")
        XCTAssertEqual(saved.sources["documents"]?.answerSource, false)
        XCTAssertEqual(saved.sources["documents"]?.options["folder"], "/tmp/notes")
        XCTAssertEqual(saved.enabledSourceIDs, ["teams", "whatsapp"])
        XCTAssertEqual(saved.privacy.retentionDays, 90)
        XCTAssertEqual(saved.index.topK, 5)
    }

    @MainActor private static var retained: [AnyObject] = []
}

/// A key store that always has the test key and never touches the Keychain.
private struct FixedKeyStore: TypingHistoryKeyStore {
    let key: SymmetricKey
    func existingKey() throws -> SymmetricKey? { key }
    func createKey() throws -> SymmetricKey { key }
    func deleteKey() throws {}
}

/// An embedding model that never manages anything: indexing waits, and the test's vectors stay as they are.
private final class StillEmbedder: PassageEmbedding, @unchecked Sendable {
    func load(modelPath: String) throws {}
    func unload() {}
    func embedQuery(_ text: String, task: EmbeddingCore.QueryTask) throws -> [Float] { [1, 0, 0, 0] }
    func embedPassages(_ texts: [String]) throws -> [[Float]] { throw EmbeddingCore.EmbeddingError.notLoaded }
}

/// A model that manages every text except those containing `refusing`.
private final class ChoosyEmbedder: PassageEmbedding, @unchecked Sendable {
    private let refusing: String
    private let lock = NSLock()
    private var refusalCount = 0

    init(refusing: String) { self.refusing = refusing }

    var refusals: Int { lock.withLock { refusalCount } }

    func load(modelPath: String) throws {}
    func unload() {}
    func embedQuery(_ text: String, task: EmbeddingCore.QueryTask) throws -> [Float] { [1, 0, 0, 0] }
    func embedPassages(_ texts: [String]) throws -> [[Float]] {
        if texts.contains(where: { $0.contains(refusing) }) {
            lock.withLock { refusalCount += 1 }
            throw EmbeddingCore.EmbeddingError.failed
        }
        return texts.map { _ in [1, 0, 0, 0] }
    }
}

/// The fixture's direct line to the SQLite file, standing in for what the earlier code wrote.
private final class RawDatabase {
    private var handle: OpaquePointer?

    init(_ url: URL) throws {
        guard sqlite3_open(url.path, &handle) == SQLITE_OK else { throw NSError(domain: "sqlite", code: 1) }
    }

    func exec(_ sql: String) throws {
        guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else {
            throw NSError(domain: "sqlite", code: 2, userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(handle))])
        }
    }

    static let functionName = "known_only_to_the_fixture"

    /// Makes every VACUUM by another connection fail, and nothing else: it recreates each index, and
    /// this one (on a table of its own) uses a function only this connection has.
    func makeVacuumFail() throws {
        sqlite3_create_function_v2(handle, Self.functionName, 1, SQLITE_UTF8 | SQLITE_DETERMINISTIC, nil,
                                   { context, _, _ in sqlite3_result_int(context, 1) }, nil, nil, nil)
        try exec("CREATE TABLE blocker(x); CREATE INDEX blocker_index ON blocker(\(Self.functionName)(x))")
    }

    func letVacuumSucceed() throws {
        try exec("DROP TABLE blocker")
    }

    func count(_ sql: String) throws -> Int {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK else { throw NSError(domain: "sqlite", code: 3) }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else { return 0 }
        return Int(sqlite3_column_int64(statement, 0))
    }

    func close() {
        sqlite3_close(handle)
        handle = nil
    }
}
