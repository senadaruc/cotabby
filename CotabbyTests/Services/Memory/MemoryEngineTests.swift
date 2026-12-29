import CryptoKit
import Foundation
import XCTest
@testable import Cotabby

/// Pins conversation memory's engine: the ingest pipeline, the scope rule suggestions rely on
/// (this conversation, then exactly the same people, never a guess), the Playground's exploring
/// search, what answers may draw on, and with the embedding model present, indexing and search by
/// meaning end to end.
///
/// Without a model the engine searches by keywords only (the index is empty), which pins every
/// scope rule exactly and runs in milliseconds. `buildKeywords` does what `start` does in the
/// background; without it, scoped searches use the store's decrypt-and-rank fallback.
final class MemoryEngineTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("memory-engine-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func makeEngine(
        sources: [String], modelURL: URL? = nil, embedding: any PassageEmbedding = EmbeddingCore(),
        now: @escaping @Sendable () -> Date = { Date() }
    ) throws -> MemoryEngine {
        let engine = try MemoryEngine(
            paths: MemoryEngine.Paths(dataDirectory: directory),
            rootKey: SymmetricKey(data: Data(0..<32)),
            modelURL: modelURL ?? directory.appendingPathComponent("none.gguf"),
            conditions: {
                EmbeddingSchedulePolicy.Conditions(isOnACPower: true, isLowPowerMode: false, thermalState: .nominal,
                                                   userIdleSeconds: 60, isGenerating: false, pendingPassages: 0)
            },
            embedding: embedding, now: now
        )
        try engine.updateConfiguration { configuration in
            for source in sources { configuration.sources[source] = MemorySourceSettings(enabled: true) }
            configuration.index.vectorWeight = modelURL == nil ? 0 : 0.7
        }
        return engine
    }

    /// Runs the keyword index's build to its end, `pageSize` messages at a time.
    private func buildKeywords(_ engine: MemoryEngine, pageSize: Int = MemoryEngine.messagesPerKeywordPage) throws {
        var next: Int64? = 0
        while let rowID = next { next = try engine.addKeywordPage(after: rowID, limit: pageSize) }
    }

    private var everything: MemoryEngine.Scope {
        var scope = MemoryEngine.Scope()
        scope.global = true
        return scope
    }

    private func record(
        _ conversation: String, _ text: String, sender: String = "Ayşe", me: Bool = false, title: String? = nil,
        participants: [String] = [], at timestamp: Date = Date(), subject: String? = nil
    ) -> MemoryIngestRecord {
        MemoryIngestRecord(
            sourceMessageID: "\(conversation):\(text)", conversationID: conversation, conversationTitle: title ?? conversation,
            sender: sender, isFromMe: me, timestamp: timestamp, text: text, participants: participants, subject: subject
        )
    }

    private func scope(_ title: String, _ sources: [String]) -> MemoryEngine.Scope {
        var scope = MemoryEngine.Scope()
        scope.title = title
        scope.sources = sources
        return scope
    }

    // MARK: - Ingest

    func test_ingestDropsSecretsExclusionsAndExpiredMessagesAndStripsMailQuotes() throws {
        let engine = try makeEngine(sources: ["whatsapp", "apple_mail"])
        try engine.updateConfiguration { $0.privacy.excludedParticipants = ["Boss"] }
        let result = try engine.ingest(source: "whatsapp", records: [
            record("c1", "the invoice is paid", participants: ["Ayşe"]),
            record("c1", "Your verification code is 482913"),
            record("c2", "from the boss", sender: "Boss"),
            record("c3", "an old message", at: Date().addingTimeInterval(-400 * 86_400)),
        ], cursor: "4")
        XCTAssertEqual(result, MemoryEngine.IngestResult(stored: 1, dropped: 3))
        XCTAssertEqual(engine.cursor(source: "whatsapp"), "4")

        try engine.ingest(source: "apple_mail", records: [
            record("t1", "Numbers are in.\n\nOn Mon, Ayşe wrote:\n> old quoted text", title: "POC", subject: "POC")
        ], cursor: nil)
        var thread = MemoryEngine.Scope()
        thread.conversation = ("apple_mail", "t1")
        let hits = engine.search(query: "numbers", scope: thread).hits
        XCTAssertEqual(hits.map(\.text), ["Numbers are in."])
    }

    func test_aDisabledSourceStoresNothing() throws {
        let engine = try makeEngine(sources: ["whatsapp"])
        XCTAssertEqual(try engine.ingest(source: "apple_mail", records: [record("t1", "hello")], cursor: nil).stored, 0)
    }

    /// Every removal or settings change moves the data generation the retriever's caches follow.
    func test_deletionsAndSettingChangesMoveTheDataGeneration() throws {
        let engine = try makeEngine(sources: ["whatsapp", "icloud_drive"])
        var seen = engine.dataGeneration
        func moved(_ what: String, file: StaticString = #filePath, line: UInt = #line) {
            XCTAssertNotEqual(engine.dataGeneration, seen, what, file: file, line: line)
            seen = engine.dataGeneration
        }
        try engine.ingest(source: "whatsapp", records: [record("c1", "the invoice is paid")], cursor: nil)
        XCTAssertEqual(engine.dataGeneration, seen, "adding is not a removal")
        try engine.updateConfiguration { $0.privacy.excludedConversations = ["c1"] }
        moved("never remember")
        try engine.forget(source: "whatsapp")
        moved("forget")
        try engine.deleteEverything()
        moved("delete all")
        try engine.ingest(source: "icloud_drive", records: [record("doc", "first section of the document")], cursor: nil)
        seen = engine.dataGeneration
        try engine.forget(source: "icloud_drive", conversationsNotIn: [])
        moved("a deleted document")
        try engine.ingest(source: "icloud_drive", records: [record("doc", "first section of the document")], cursor: nil)
        seen = engine.dataGeneration
        try engine.ingest(source: "icloud_drive", records: [], cursor: nil, completeConversations: ["doc"])
        moved("a shortened document")
    }

    /// The Documents Folder source pointed at another folder starts over: the old folder's records
    /// and cursor go, so the new folder's older files are read and nothing of the old one stays.
    func test_changingTheDocumentsFolderForgetsWhatTheOldOneGave() throws {
        let engine = try makeEngine(sources: [])
        try engine.updateConfiguration { $0.sources["documents"] = MemorySourceSettings(enabled: true, options: ["folder": "/notes/a"]) }
        try engine.ingest(source: "documents", records: [record("plan.md", "the plan for the pilot is ready")], cursor: "1790000000")
        try engine.updateConfiguration { $0.sources["documents"]?.options["note"] = "unrelated" }
        XCTAssertEqual(engine.cursor(source: "documents"), "1790000000", "another option changes nothing")
        try engine.updateConfiguration { $0.sources["documents"]?.options["folder"] = "/notes/b" }
        XCTAssertNil(engine.cursor(source: "documents"))
        XCTAssertEqual(engine.sources().first { $0.id == "documents" }?.stats.messages, 0)
    }

    /// A hand-edited settings file with a whole number beyond Int's range still loads (the value
    /// stays a Double) instead of trapping at launch; ordinary whole numbers read as integers.
    func test_aHugeOptionNumberLoads() throws {
        let paths = MemoryEngine.Paths(dataDirectory: directory)
        try Data(#"{"sources": {"documents": {"enabled": true, "options": {"limit": 1e20, "count": 3, "ratio": 2.5}}}}"#.utf8)
            .write(to: paths.legacyConfiguration)
        let vault = MemoryVault(rootKey: SymmetricKey(data: Data(0..<32)))
        let options = MemoryEngine.loadConfiguration(paths, vault: vault).configuration.sources["documents"]?.options
        XCTAssertEqual(options?["count"], "3")
        XCTAssertEqual(options?["ratio"], "2.5")
        XCTAssertEqual(options?["limit"], String(1e20))
    }

    /// Shrinking the passage size takes the overlap down with it (the pane applies this on every edit).
    func test_indexSettingsClampTheOverlapToHalfAPassage() {
        var settings = MemoryIndexSettings()
        settings.chunkSize = 128
        settings.chunkOverlap = 64
        settings.chunkSize = 64
        XCTAssertEqual(settings.clamped().chunkOverlap, 32)
        settings.topK = 99
        settings.vectorWeight = -1
        XCTAssertEqual(settings.clamped().topK, 20)
        XCTAssertEqual(settings.clamped().vectorWeight, 0)
    }

    /// Removing passages moves the last row into the gap: the moved row keeps its vector exactly
    /// and every remaining passage is still found.
    func test_theVectorIndexRemovesRowsAndKeepsTheOthersIntact() {
        let index = FlatVectorIndex(dimensions: 0)
        func unit(_ axis: Int) -> [UInt16] { HalfPrecision.encode((0..<4).map { $0 == axis ? 1 : 0 }) }
        index.upsert((0..<4).map {
            MemoryStore.StoredVector(passageID: "p\($0)", recordID: "r\($0)", source: "chat", conversationKey: "c",
                                     timestamp: Double($0), vector: unit($0))
        })
        index.remove(recordIDs: ["r1"])
        XCTAssertEqual(index.count, 3)
        for axis in [0, 2, 3] {
            let query: [Float] = (0..<4).map { $0 == axis ? 1 : 0 }
            let best = index.search(query, limit: 1, filter: .sources(["chat"])).first
            XCTAssertEqual(best?.entry.recordID, "r\(axis)")
            XCTAssertEqual(best?.score ?? 0, 1, accuracy: 0.001)
        }
        index.remove(recordIDs: ["r0", "r3"])
        XCTAssertEqual(index.search([0, 0, 1, 0], limit: 5, filter: .sources(["chat"])).map(\.entry.recordID), ["r2"])
    }

    /// An indexing step stopped between native calls saves only the messages embedded whole.
    func test_aStoppedIndexingStepKeepsOnlyWholeMessages() {
        // Passages of messages 0, 0, 1, 2, 2, 2.
        let owners = [0, 0, 1, 2, 2, 2]
        XCTAssertEqual(MemoryEngine.wholeMessages(passageMessages: owners, embedded: 6, messageCount: 3), 3)
        XCTAssertEqual(MemoryEngine.wholeMessages(passageMessages: owners, embedded: 4, messageCount: 3), 2)
        XCTAssertEqual(MemoryEngine.wholeMessages(passageMessages: owners, embedded: 1, messageCount: 3), 0)
        XCTAssertEqual(MemoryEngine.wholeMessages(passageMessages: owners, embedded: 0, messageCount: 3), 0)
        XCTAssertEqual(MemoryEngine.wholeMessages(passageMessages: [], embedded: 0, messageCount: 2), 2)
    }

    // MARK: - Background indexing

    private func waitUntil(_ what: String, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(15)
        while !condition(), Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(condition(), what)
    }

    /// One message the model fails on, newer than a whole step of others: everything else is
    /// indexed, only it is set aside, and the next launch tries it again.
    func test_aMessageTheModelFailsOnIsSetAsideAndTheOthersAreIndexed() async throws {
        let embedder = FakeEmbedder(failingOn: "poison")
        let engine = try makeEngine(sources: ["whatsapp"], embedding: embedder)
        let start = Date()
        try engine.ingest(source: "whatsapp", records: [record("c1", "the poison message", at: start)]
            + (1...40).map { record("c1", "ordinary message \($0)", at: start.addingTimeInterval(-Double($0))) }, cursor: nil)
        try engine.start()
        try await waitUntil("the others are indexed") { engine.status.passages == 40 && engine.status.setAsideMessages == 1 }
        try await waitUntil("nothing is left") { engine.status.pendingMessages == 0 && !engine.status.isIndexing }
        XCTAssertEqual(engine.sources().first { $0.id == "whatsapp" }?.stats.pending, 0)
        XCTAssertEqual(embedder.failures, 2, "once with the others, once alone")
        engine.stop()

        let next = try makeEngine(sources: ["whatsapp"], embedding: FakeEmbedder())
        try next.start()
        defer { next.stop() }
        try await waitUntil("tried again") { next.status.passages == 41 && next.status.setAsideMessages == 0 }
    }

    /// A model that fails whatever the text (a lost GPU) blames no message: all stay pending, and
    /// the loop waits instead of running through the backlog.
    func test_aModelThatFailsForEveryTextSetsNothingAsideAndWaits() async throws {
        let embedder = FakeEmbedder(failingOn: nil, failsAlways: true)
        let engine = try makeEngine(sources: ["whatsapp"], embedding: embedder)
        try engine.ingest(source: "whatsapp", records: (0..<40).map { record("c1", "ordinary message \($0)") }, cursor: nil)
        try engine.start()
        defer { engine.stop() }
        try await waitUntil("tried") { embedder.failures > 0 && engine.status.pendingMessages == 40 }
        try await Task.sleep(nanoseconds: 1_000_000_000)
        XCTAssertEqual(embedder.failures, 3, "the shared call, one message alone, the probe, then the wait")
        XCTAssertEqual(engine.status.setAsideMessages, 0)
        XCTAssertEqual(engine.sources().first { $0.id == "whatsapp" }?.stats.pending, 40)
    }

    /// A whole step of messages that are each really bad is still set aside, and what is older is reached.
    func test_aStepOfOnlyBadMessagesIsSetAside() async throws {
        let engine = try makeEngine(sources: ["whatsapp"], embedding: FakeEmbedder(failingOn: "poison"))
        let bad = MemoryEngine.messagesPerStep
        try engine.ingest(source: "whatsapp", records: [record("c1", "a good message", at: Date().addingTimeInterval(-60))]
            + (0..<bad).map { record("c1", "poison \($0)") }, cursor: nil)
        try engine.start()
        defer { engine.stop() }
        try await waitUntil("set aside") { engine.status.setAsideMessages == bad && engine.status.passages == 1 }
    }

    /// A long message that fails in a later call leaves none of its passages behind, and the
    /// message sharing that call is kept.
    func test_aLongMessageThatFailsPartWayIsSetAsideWhole() async throws {
        let engine = try makeEngine(sources: ["whatsapp"], embedding: FakeEmbedder(failingOn: "poison"))
        try engine.updateConfiguration {
            $0.index.chunkSize = 64
            $0.index.chunkOverlap = 0
        }
        let long = (Array(repeating: "word", count: 64 * 10) + ["poison"]).joined(separator: " ")
        try engine.ingest(source: "whatsapp", records: [
            record("c1", "newest message"), record("c1", long, at: Date().addingTimeInterval(-10)),
            record("c1", "oldest message", at: Date().addingTimeInterval(-20))
        ], cursor: nil)
        try engine.start()
        defer { engine.stop() }
        try await waitUntil("set aside") { engine.status.setAsideMessages == 1 && engine.status.pendingMessages == 0 }
        XCTAssertEqual(engine.status.passages, 2)
    }

    /// A model that is not loaded says nothing about the messages: they stay pending, and the loop
    /// pauses instead of spinning.
    func test_anUnloadedModelSetsNothingAsideAndDoesNotSpin() async throws {
        let embedder = FakeEmbedder(failingOn: "message", error: .notLoaded)
        let engine = try makeEngine(sources: ["whatsapp"], embedding: embedder)
        try engine.ingest(source: "whatsapp", records: [record("c1", "a message")], cursor: nil)
        try engine.start()
        defer { engine.stop() }
        try await waitUntil("tried") { embedder.failures > 0 && engine.status.pendingMessages == 1 }
        try await Task.sleep(nanoseconds: 1_000_000_000)
        XCTAssertEqual(embedder.failures, 1)
        XCTAssertEqual(engine.status.setAsideMessages, 0)
        XCTAssertEqual(engine.status.pendingMessages, 1)
    }

    /// Rows that no longer decrypt, newest first and filling a whole step, do not hide the rest.
    func test_undecryptableMessagesDoNotStallIndexing() async throws {
        let engine = try makeEngine(sources: ["whatsapp"], embedding: FakeEmbedder())
        let cut = Date()
        try engine.ingest(source: "whatsapp", records: [record("c1", "a readable message", at: cut.addingTimeInterval(-60))]
            + (0..<MemoryEngine.messagesPerStep).map { record("c1", "damaged \($0)", at: cut) }, cursor: nil)
        let other = try MemoryDatabase(path: engine.paths.store.path)
        try other.run("UPDATE messages SET text = ? WHERE timestamp > ?",
                      [.blob(Data("garbage".utf8)), .real(cut.timeIntervalSince1970 - 30)])
        try engine.start()
        defer { engine.stop() }
        try await waitUntil("indexed") { engine.status.passages == 1 && engine.status.setAsideMessages == MemoryEngine.messagesPerStep }
    }

    /// Passages cut differently while a step is being embedded: what the step holds is of the old
    /// size, so it is dropped and its message is cut and embedded again.
    func test_aStepCutWithTheOldPassageSizeIsNotSaved() async throws {
        let embedder = HeldEmbedder()
        let engine = try makeEngine(sources: ["whatsapp"], embedding: embedder)
        try engine.updateConfiguration {
            $0.index.chunkSize = 400
            $0.index.chunkOverlap = 0
        }
        let long = Array(repeating: "word", count: 300).joined(separator: " ")
        try engine.ingest(source: "whatsapp", records: [record("c1", long)], cursor: nil)
        try engine.start()
        defer { engine.stop() }
        try await waitUntil("embedding") { embedder.calls == 1 }
        try engine.updateConfiguration { $0.index.chunkSize = 64 }
        embedder.release()
        try await waitUntil("indexed again") { engine.status.passages > 0 && !engine.status.isIndexing }
        XCTAssertEqual(engine.status.passages, 5, "two words of heading and 300 of text, 64 at a time")
        XCTAssertEqual(engine.sources().first { $0.id == "whatsapp" }?.stats.pending, 0)
    }

    // MARK: - Retention

    /// A message that passes the retention limit while the app runs leaves the store and the
    /// index; a document as old stays.
    func test_retentionIsEnforcedWhileRunning() async throws {
        let clock = TestClock()
        let engine = try makeEngine(sources: ["whatsapp", "icloud_drive"], embedding: FakeEmbedder(), now: { clock.now })
        try engine.updateConfiguration { $0.index.vectorWeight = 0.7 }
        let almostExpired = clock.now.addingTimeInterval(-364.9 * 86_400)
        try engine.ingest(source: "whatsapp", records: [
            record("c1", "the old invoice", at: almostExpired), record("c1", "the new invoice", at: clock.now)
        ], cursor: nil)
        try engine.ingest(source: "icloud_drive", records: [record("doc", "the invoice handbook", at: almostExpired)], cursor: nil)
        try engine.start()
        defer { engine.stop() }
        try await waitUntil("indexed") { engine.status.passages == 3 && !engine.status.isIndexing }
        XCTAssertEqual(engine.search(query: "invoice", scope: everything).hits.count, 3)

        let generation = engine.dataGeneration
        clock.advance(MemoryEngine.retentionPurgeInterval)
        engine.wakeIndexing()
        try await waitUntil("purged") { engine.status.passages == 2 }
        XCTAssertEqual(Set(engine.search(query: "invoice", scope: everything).hits.map(\.text)), ["the new invoice", "the invoice handbook"])
        XCTAssertEqual(engine.sources().first { $0.id == "whatsapp" }?.stats.messages, 1)
        XCTAssertGreaterThanOrEqual(engine.dataGeneration, generation + 2, "before the removal and after")
    }

    /// Excluding a conversation takes exactly its passages out of the index, without a reload.
    func test_anExclusionLeavesTheIndexAtOnce() async throws {
        let engine = try makeEngine(sources: ["whatsapp"], embedding: FakeEmbedder())
        try engine.ingest(source: "whatsapp", records: [record("c1", "first chat"), record("c2", "second chat")], cursor: nil)
        try engine.start()
        defer { engine.stop() }
        try await waitUntil("indexed") { engine.status.passages == 2 }
        try engine.updateConfiguration { $0.privacy.excludedConversations = ["c1"] }
        XCTAssertEqual(engine.status.passages, 1)
    }

    // MARK: - The index follows the store

    /// Waits until every message of the engine is in the index and the loop is at rest.
    private func waitUntilIndexed(_ engine: MemoryEngine, passages: Int) async throws {
        try await waitUntil("indexed") { engine.status.passages == passages && !engine.status.isIndexing }
    }

    /// Forgetting one source takes only its passages: another source is still found by meaning,
    /// without a restart.
    func test_forgettingASourceKeepsTheOthersSearchableByVector() async throws {
        let engine = try makeEngine(sources: ["whatsapp", "outlook"], embedding: FakeEmbedder())
        try engine.updateConfiguration { $0.index.vectorWeight = 0.7 }
        try engine.ingest(source: "whatsapp", records: [record("c1", "first chat"), record("c1", "second chat")], cursor: nil)
        try engine.ingest(source: "outlook", records: [record("t1", "the quarterly budget")], cursor: nil)
        try engine.start()
        defer { engine.stop() }
        try await waitUntilIndexed(engine, passages: 3)
        try engine.forget(source: "whatsapp")
        XCTAssertEqual(engine.status.passages, 1)
        XCTAssertEqual(engine.status.vectorBytes, 4 * 2)
        let hits = engine.search(query: "unrelated words", scope: everything).hits
        XCTAssertEqual(hits.map(\.text), ["the quarterly budget"])
        XCTAssertEqual(hits.map(\.via), ["vector"])
    }

    /// The vector side keeps each search's scope: a suggestion's one conversation, an answer's
    /// sources and current conversation without the question.
    func test_vectorHitsStayInScope() async throws {
        let engine = try makeEngine(sources: ["whatsapp", "outlook"], embedding: FakeEmbedder())
        try engine.updateConfiguration { $0.index.vectorWeight = 1 }
        try engine.ingest(source: "whatsapp", records: [
            record("c1", "from the first chat", title: "One"), record("c2", "from the second chat", sender: "Can", title: "Two")
        ], cursor: nil)
        try engine.ingest(source: "outlook", records: [record("t1", "from the mail", sender: "Priya")], cursor: nil)
        try engine.start()
        defer { engine.stop() }
        try await waitUntilIndexed(engine, passages: 3)
        XCTAssertEqual(engine.search(query: "anything", scope: scope("One", ["whatsapp"])).hits.map(\.text), ["from the first chat"])
        let answer = engine.answerSearch(question: "anything", sources: ["outlook"], currentConversation: ("whatsapp", "c2"),
                                         excludingRecordIDs: [])
        XCTAssertEqual(Set(answer.hits.map(\.text)), ["from the mail", "from the second chat"])
        let question = try XCTUnwrap(engine.latestMessages(source: "whatsapp", conversationID: "c2", limit: 1).first?.recordID)
        let withoutQuestion = engine.answerSearch(question: "anything", sources: ["outlook"],
                                                  currentConversation: ("whatsapp", "c2"), excludingRecordIDs: [question])
        XCTAssertEqual(withoutQuestion.hits.map(\.text), ["from the mail"])
    }

    /// Another folder, a rebuild and "Delete All" edit the running index; a rebuild fills it again.
    func test_theIndexIsEditedInPlaceWhenTheStoreIsReset() async throws {
        let engine = try makeEngine(sources: ["whatsapp"], embedding: FakeEmbedder())
        try engine.updateConfiguration { $0.sources["documents"] = MemorySourceSettings(enabled: true, options: ["folder": "/notes/a"]) }
        try engine.ingest(source: "documents", records: [record("plan.md", "the plan for the pilot")], cursor: nil)
        try engine.ingest(source: "whatsapp", records: [record("c1", "a chat message")], cursor: nil)
        try engine.start()
        defer { engine.stop() }
        try await waitUntilIndexed(engine, passages: 2)
        try engine.updateConfiguration { $0.sources["documents"]?.options["folder"] = "/notes/b" }
        XCTAssertEqual(engine.status.passages, 1)
        try await waitUntil("words read") { engine.status.keywordIndexReady }
        XCTAssertEqual(engine.keywords.documentCount, 1, "the old folder's words went with it")
        try engine.rebuildIndex()
        XCTAssertEqual(engine.keywords.documentCount, 1, "words do not depend on the vectors")
        try await waitUntilIndexed(engine, passages: 1)
        try engine.deleteEverything()
        XCTAssertEqual(engine.status.passages, 0)
        XCTAssertEqual(engine.status.vectorBytes, 0)
        XCTAssertEqual(engine.keywords.documentCount, 0)
    }

    /// The next launch loads what the last one indexed, without embedding anything again.
    func test_startLoadsTheStoredVectors() async throws {
        let engine = try makeEngine(sources: ["whatsapp"], embedding: FakeEmbedder())
        try engine.ingest(source: "whatsapp", records: (0..<5).map { record("c1", "message \($0)") }, cursor: nil)
        try engine.start()
        try await waitUntilIndexed(engine, passages: 5)
        engine.stop()
        let next = try makeEngine(sources: ["whatsapp"], embedding: FakeEmbedder(failsAlways: true))
        try next.start()
        defer { next.stop() }
        XCTAssertEqual(next.status.passages, 5, "loaded by the time start returns")
        XCTAssertEqual(next.status.dimensions, 4)
    }

    /// Vectors that cannot be read fail the start, instead of a memory that silently finds nothing.
    func test_startThrowsWhenTheVectorsCannotBeRead() throws {
        let engine = try makeEngine(sources: ["whatsapp"], embedding: FakeEmbedder())
        // A renamed column fails the page read only; the statements before it do not use this one.
        let other = try MemoryDatabase(path: engine.paths.store.path)
        try other.run("ALTER TABLE vectors RENAME COLUMN vector TO broken")
        XCTAssertThrowsError(try engine.start())
        engine.stop()
    }

    // MARK: - The keyword index

    /// A message is found by its words as soon as it is stored (nothing is embedded here), and no
    /// longer once it is forgotten, edited, excluded or gone from its document.
    func test_theKeywordIndexFollowsEveryWrite() throws {
        let engine = try makeEngine(sources: ["whatsapp", "icloud_drive"])
        try buildKeywords(engine)
        func found(_ query: String) -> [String] { engine.search(query: query, scope: everything, topK: 20).hits.map(\.text).sorted() }
        func message(_ text: String, in chat: String = "c1", id: String) -> MemoryIngestRecord {
            MemoryIngestRecord(sourceMessageID: id, conversationID: chat, conversationTitle: chat, sender: "Ayşe", isFromMe: false,
                               timestamp: Date(), text: text, participants: [], subject: nil)
        }
        try engine.ingest(source: "whatsapp", records: [message("the invoice is paid", id: "1"), message("the invoice is late", in: "c2", id: "2")],
                          cursor: nil)
        XCTAssertEqual(found("invoice"), ["the invoice is late", "the invoice is paid"])
        XCTAssertGreaterThan(engine.status.keywordBytes, 0)

        try engine.ingest(source: "whatsapp", records: [message("the parcel is here", id: "1"), message("the parcel is here now", id: "1")], cursor: nil)
        XCTAssertEqual(found("invoice"), ["the invoice is late"])
        XCTAssertEqual(found("now"), ["the parcel is here now"], "the later of two versions in one batch")

        try engine.updateConfiguration { $0.privacy.excludedConversations = ["c2"] }
        XCTAssertEqual(found("invoice"), [])

        try engine.ingest(source: "icloud_drive", records: [message("invoice handbook", in: "doc", id: "d1"), message("invoice appendix", in: "doc", id: "d2")],
                          cursor: nil)
        try engine.ingest(source: "icloud_drive", records: [message("invoice handbook", in: "doc", id: "d1")], cursor: nil, completeConversations: ["doc"])
        XCTAssertEqual(found("invoice"), ["invoice handbook"])
        XCTAssertEqual(engine.keywords.documentCount, 2)
        try engine.forget(source: "icloud_drive", conversationsNotIn: [])
        XCTAssertEqual(engine.keywords.documentCount, 1)
        try engine.forget(source: "whatsapp")
        XCTAssertEqual(found("parcel"), [])
        XCTAssertEqual(engine.keywords.documentCount, 0)
    }

    /// Before the index is built a conversation is still searched by words, whole sources are not;
    /// starting builds it from what is stored.
    func test_searchBeforeTheKeywordIndexIsBuilt() async throws {
        let first = try makeEngine(sources: ["whatsapp"])
        try first.ingest(source: "whatsapp", records: [
            record("c1", "the invoice is paid", title: "Ayşe"), record("c2", "the invoice is late", sender: "Can", title: "Can")
        ], cursor: nil)

        let engine = try makeEngine(sources: ["whatsapp"], embedding: FakeEmbedder())
        XCTAssertFalse(engine.keywords.isReady)
        XCTAssertEqual(engine.search(query: "invoice", scope: scope("Ayşe", ["whatsapp"])).hits.map(\.text), ["the invoice is paid"])
        XCTAssertEqual(engine.search(query: "invoice", scope: everything).hits, [])
        try engine.start()
        defer { engine.stop() }
        try await waitUntil("built") { engine.status.keywordIndexReady && engine.status.activity == "Up to date" }
        XCTAssertEqual(engine.search(query: "invoice", scope: scope("Ayşe", ["whatsapp"])).hits.map(\.text), ["the invoice is paid"])
        XCTAssertEqual(engine.search(query: "invoice", scope: everything).hits.count, 2)
    }

    /// Writes between two pages of the build: what is removed does not come back, what is edited or
    /// added is there once, whether the build has passed its row or not.
    func test_writesBetweenPagesOfTheKeywordBuildAreKept() throws {
        try makeEngine(sources: ["whatsapp", "outlook"]).ingest(
            source: "whatsapp", records: (0..<6).map { record("c\($0)", "message number \($0)") }, cursor: nil)
        let engine = try makeEngine(sources: ["whatsapp", "outlook"])
        try engine.ingest(source: "outlook", records: [record("t", "message by mail")], cursor: nil)
        let next = try XCTUnwrap(try engine.addKeywordPage(after: 0, limit: 3))
        // Rows 0 to 2 are in the index, 3 to 5 are not yet.
        try engine.updateConfiguration { $0.privacy.excludedConversations = ["c1", "c4"] }
        try engine.ingest(source: "whatsapp", records: [0, 5].map {
            MemoryIngestRecord(sourceMessageID: "c\($0):message number \($0)", conversationID: "c\($0)", conversationTitle: "", sender: "Ayşe",
                               isFromMe: false, timestamp: Date(), text: "message edited \($0)", participants: [], subject: nil)
        } + [record("c9", "message added")], cursor: nil)
        try engine.forget(source: "outlook")
        XCTAssertFalse(engine.keywords.isReady)
        var after: Int64? = next
        while let rowID = after { after = try engine.addKeywordPage(after: rowID, limit: 3) }
        XCTAssertTrue(engine.keywords.isReady)
        XCTAssertEqual(engine.search(query: "message", scope: everything, topK: 20).hits.map(\.text).sorted(),
                       ["message added", "message edited 0", "message edited 5", "message number 2", "message number 3"])
        XCTAssertEqual(engine.keywords.documentCount, 5, "no message twice, none left over")
    }

    /// The same with the build running on its own thread: afterwards the index holds exactly what
    /// the store does. This passes even without `writeLock` in `addKeywordPage`, since the short
    /// messages leave almost no time inside a page; the lock is what
    /// `test_aMessageRemovedWhileItsPageIsAddedStaysRemoved` guards.
    func test_writesDuringTheKeywordBuildAreNeitherLostNorResurrected() throws {
        let count = 300
        func message(_ number: Int, _ text: String) -> MemoryIngestRecord {
            MemoryIngestRecord(sourceMessageID: "m\(number)", conversationID: "doc\(number)", conversationTitle: "", sender: "", isFromMe: false,
                               timestamp: Date(), text: "\(text) \(number)", participants: [], subject: nil)
        }
        try makeEngine(sources: ["icloud_drive"]).ingest(source: "icloud_drive", records: (0..<count).map { message($0, "original") }, cursor: nil)
        let engine = try makeEngine(sources: ["icloud_drive"])
        let built = expectation(description: "built")
        DispatchQueue.global().async {
            var next: Int64? = 0
            while let rowID = next { next = (try? engine.addKeywordPage(after: rowID, limit: 20)) ?? nil }
            built.fulfill()
        }
        // From the end, towards the build: every fourth goes, every fourth is edited, some are new.
        for number in stride(from: count - 1, through: 0, by: -1) {
            if number % 4 == 0 {
                try engine.ingest(source: "icloud_drive", records: [], cursor: nil, completeConversations: ["doc\(number)"])
            } else if number % 4 == 1 {
                try engine.ingest(source: "icloud_drive", records: [message(number, "edited")], cursor: nil)
            } else if number % 20 == 2 {
                try engine.ingest(source: "icloud_drive", records: [message(count + number, "added")], cursor: nil)
            }
        }
        wait(for: [built], timeout: 30)
        XCTAssertTrue(engine.keywords.isReady)
        XCTAssertEqual(engine.keywords.documentCount, engine.sources().first { $0.id == "icloud_drive" }?.stats.messages)
        func found(_ word: String) -> Int { engine.keywords.search(query: word, sources: ["icloud_drive"], limit: 1000).count }
        XCTAssertEqual(found("original"), count / 2)
        XCTAssertEqual(found("edited"), count / 4)
        XCTAssertEqual(found("added"), count / 20)
    }

    /// A message removed while the page it is on is going into the index: read before the removal,
    /// it must not be added after it. The messages are long, so the page takes a while, and the
    /// removal starts once the first of them is in.
    func test_aMessageRemovedWhileItsPageIsAddedStaysRemoved() throws {
        let count = 60
        let words = (0..<800).map { "word\($0)" }.joined(separator: " ")
        try makeEngine(sources: ["icloud_drive"]).ingest(
            source: "icloud_drive", records: (0..<count).map { record("doc\($0)", "\(words) \($0)") }, cursor: nil)
        let engine = try makeEngine(sources: ["icloud_drive"])
        let built = expectation(description: "built")
        DispatchQueue.global().async {
            XCTAssertNil(try? engine.addKeywordPage(after: 0))
            built.fulfill()
        }
        let deadline = Date().addingTimeInterval(15)
        while engine.keywords.documentCount == 0, Date() < deadline { usleep(200) }
        try engine.forget(source: "icloud_drive")
        wait(for: [built], timeout: 30)
        XCTAssertTrue(engine.keywords.isReady)
        XCTAssertEqual(engine.keywords.documentCount, 0)
    }

    // MARK: - Scope rule

    func test_searchStaysInTheConversationThenTheSamePeople() throws {
        let engine = try makeEngine(sources: ["whatsapp", "apple_mail"])
        try buildKeywords(engine)
        try engine.ingest(source: "whatsapp", records: [
            record("ayse-dm", "the invoice is paid", sender: "ayse@example.com", title: "Ayşe", participants: ["ayse@example.com"]),
            record("can-dm", "the invoice is late", sender: "Can", title: "Can", participants: ["Can"]),
        ], cursor: nil)
        try engine.ingest(source: "apple_mail", records: [
            mail("7|ayse@example.com", "invoice number 4417", ["ayse@example.com"]),
        ], cursor: nil)

        let own = engine.search(query: "invoice", scope: scope("Ayşe", ["whatsapp"]), topK: 1)
        XCTAssertEqual(own.scope, "conversation")
        XCTAssertEqual(own.hits.map(\.text), ["the invoice is paid"])

        let widened = engine.search(query: "invoice", scope: scope("Ayşe", ["whatsapp"]), topK: 4)
        XCTAssertEqual(widened.scope, "person")
        XCTAssertEqual(Set(widened.hits.map(\.text)), ["the invoice is paid", "invoice number 4417"],
                       "Ayşe's mail thread, never Can's chat")
    }

    /// A chat contact known by a mail address reaches only mail whose own id says it was with exactly
    /// them: a bare id keeps the people of whichever mail had the number first. Refused conversations
    /// take no places, and chats with the same person need no such id.
    func test_aChatWidensOnlyIntoMailWhoseIDNamesThePerson() throws {
        let engine = try makeEngine(sources: ["whatsapp", "teams", "apple_mail", "outlook"])
        let ayse = "ayse@example.com"
        let old = Date().addingTimeInterval(-3600)
        try engine.ingest(source: "whatsapp", records: [record("dm", "the invoice is paid", sender: ayse, title: "Ayşe")], cursor: nil)
        try engine.ingest(source: "teams", records: [record("work", "the invoice from work", sender: ayse, at: old)], cursor: nil)
        try engine.ingest(source: "outlook", records: [mail("message-9", "invoice under a bare id", [ayse])], cursor: nil)
        try engine.ingest(source: "apple_mail", records: (1...MemoryStore.sameAudienceLimit).map {
            mail("\($0)", "invoice \($0) of an earlier build", [ayse])
        } + [
            record("message-10|\(ayse)", "invoice for ayse", participants: [ayse], at: old, subject: "Invoice"),
            mail("11|\(ayse),can@example.com", "invoice for both", [ayse, "can@example.com"])
        ], cursor: nil)
        for built in [false, true] {
            if built { try buildKeywords(engine) }
            let result = engine.search(query: "invoice", scope: scope("Ayşe", ["whatsapp"]), topK: 20)
            XCTAssertEqual(result.scope, "person")
            XCTAssertEqual(Set(result.hits.map(\.text)), ["the invoice is paid", "the invoice from work", "invoice for ayse"])
        }
    }

    func test_unknownAmbiguousOrForeignAppTitlesFindNothing() throws {
        let engine = try makeEngine(sources: ["whatsapp", "apple_mail"])
        try engine.ingest(source: "whatsapp", records: [
            record("avery-1", "the budget is fixed", sender: "Avery", title: "Avery"),
            record("avery-2", "the budget is late", sender: "Avery B", title: "Avery"),
        ], cursor: nil)
        XCTAssertEqual(engine.search(query: "budget", scope: scope("Avery", ["whatsapp"])).scope, "none", "two chats called Avery")
        XCTAssertEqual(engine.search(query: "budget", scope: scope("Nobody", ["whatsapp"])).hits, [])
        XCTAssertEqual(engine.search(query: "budget", scope: scope("Avery", ["apple_mail"])).hits, [], "titles never cross apps")
    }

    /// Titles match whole (after case, space and reply-prefix normalization), never in part.
    func test_aPartialTitleIsNotTheConversation() throws {
        let engine = try makeEngine(sources: ["whatsapp"])
        try engine.ingest(source: "whatsapp", records: [record("c1", "the invoice is paid", title: "Ayşe Yılmaz")], cursor: nil)
        XCTAssertEqual(engine.search(query: "invoice", scope: scope("Ayşe", ["whatsapp"])).scope, "none")
        XCTAssertEqual(engine.search(query: "invoice", scope: scope("Ayşe Yılmaz Office", ["whatsapp"])).scope, "none")
        XCTAssertEqual(engine.search(query: "invoice", scope: scope("  ayşe   yılmaz ", ["whatsapp"])).scope, "conversation")
    }

    /// A WhatsApp group whose only other member is Ayşe still never shares memory with the 1:1 chat
    /// with her (the group marker the reader adds), in either direction.
    func test_aWhatsAppGroupNeverWidensIntoAOneToOneChat() throws {
        let engine = try makeEngine(sources: ["whatsapp"])
        try buildKeywords(engine)
        let ayse = "15550100001@s.whatsapp.net"
        try engine.ingest(source: "whatsapp", records: [
            record(ayse, "my invoice question is private", title: "Ayşe", participants: [ayse]),
            record("12036@g.us", "the trip invoice is shared", title: "Trip",
                   participants: [ayse, "whatsapp-group:12036@g.us"])  // the marker WhatsAppHistoryReader adds
        ], cursor: nil)
        let direct = engine.search(query: "invoice", scope: scope("Ayşe", ["whatsapp"]), topK: 4)
        XCTAssertEqual(direct.hits.map(\.text), ["my invoice question is private"])
        XCTAssertEqual(direct.scope, "conversation")
        let group = engine.search(query: "invoice", scope: scope("Trip", ["whatsapp"]), topK: 4)
        XCTAssertEqual(group.hits.map(\.text), ["the trip invoice is shared"])
    }

    func test_disabledSourcesAreNeverSearched() throws {
        let engine = try makeEngine(sources: ["whatsapp"])
        try engine.ingest(source: "whatsapp", records: [record("c1", "the invoice is paid", title: "Ayşe")], cursor: nil)
        try engine.updateConfiguration { $0.sources["whatsapp"]?.enabled = false }
        XCTAssertEqual(engine.search(query: "invoice", scope: scope("Ayşe", ["whatsapp"])).hits, [])
    }

    func test_teamsGroupsNeverShareMemoryWithOneToOneChats() throws {
        let engine = try makeEngine(sources: ["teams"])
        try buildKeywords(engine)
        try engine.ingest(source: "teams", records: [
            record("dm", "my salary negotiation is private", sender: "Avery Stone", title: "Avery Stone", participants: ["8:orgid:avery"]),
            record("group", "the release is on Friday", sender: "Avery Stone", title: "Ops",
                   participants: ["8:orgid:avery", "teams-group:group"]),
        ], cursor: nil)
        XCTAssertTrue(engine.search(query: "salary", scope: scope("Ops", ["teams"])).hits.isEmpty)
        XCTAssertTrue(engine.search(query: "release", scope: scope("Avery Stone", ["teams"])).hits.isEmpty)
    }

    // MARK: - A mail's audience

    private func mail(_ conversation: String, _ text: String, _ people: [String]) -> MemoryIngestRecord {
        record(conversation, text, title: "Invoice", participants: people, subject: "Invoice")
    }

    private func audience(_ people: [String], _ sources: [String], title: String? = nil) -> MemoryEngine.Scope {
        var scope = MemoryEngine.Scope()
        scope.audience = people
        scope.sources = sources
        scope.title = title
        return scope
    }

    /// Mail to exactly the people being written to is found, whatever its thread; mail with anyone
    /// more or anyone less is not, with the keyword index and with the store's fallback.
    func test_aMailsAudienceFindsOnlyMailWithExactlyThosePeople() throws {
        let engine = try makeEngine(sources: ["apple_mail", "outlook"])
        try engine.ingest(source: "apple_mail", records: [
            mail("7|ayse@example.com", "invoice for ayse", ["ayse@example.com"]),
            mail("7|ayse@example.com,can@example.com", "invoice for both", ["ayse@example.com", "can@example.com"]),
            mail("message-9|ayse@example.com", "invoice without a thread", ["ayse@example.com"]),
            mail("8|can@example.com", "invoice for can", ["can@example.com"])
        ], cursor: nil)
        try engine.ingest(source: "outlook", records: [
            mail("hx-topic:invoice|ayse@example.com", "invoice from ayse", ["ayse@example.com"]),
            mail("hx:own|me@example.com", "invoice of my own", [])
        ], cursor: nil)
        let both = ["apple_mail", "outlook"]
        func found(_ people: [String], _ sources: [String], title: String? = nil) -> Set<String> {
            let result = engine.search(query: "invoice", scope: audience(people, sources, title: title))
            XCTAssertEqual(result.scope, "audience")
            XCTAssertNil(result.conversation)
            return Set(result.hits.map(\.text))
        }
        for built in [false, true] {
            if built { try buildKeywords(engine) }
            let ayse: Set<String> = ["invoice for ayse", "invoice without a thread", "invoice from ayse"]
            XCTAssertEqual(found(["ayse@example.com"], both), ayse)
            XCTAssertEqual(found(["ayse@example.com"], both, title: "Invoice"), ayse, "a title changes nothing")
            XCTAssertEqual(found(["ayse@example.com"], ["outlook"]), ["invoice from ayse"], "only the app's own sources")
            XCTAssertEqual(found(["can@example.com", "ayse@example.com"], both), ["invoice for both"])
            XCTAssertEqual(found(["ayse@example.com", "can@example.com", "deniz@example.com"], both), [])
            XCTAssertEqual(found(["deniz@example.com"], both), [])
        }
        XCTAssertEqual(found([], both), [], "no audience is nobody, not everybody")
        XCTAssertEqual(found(["ayse@example.com", " "], both), [], "a recipient that was not understood")
        var exploring = audience(["can@example.com"], both)
        exploring.global = true
        XCTAssertEqual(engine.search(query: "invoice", scope: exploring).hits.map(\.text), ["invoice for can"], "never widened")
    }

    /// The vector side goes through the same filter as the keyword side.
    func test_aMailsAudienceLimitsTheSearchByMeaningToo() async throws {
        let engine = try makeEngine(sources: ["apple_mail"], embedding: FakeEmbedder())
        try engine.updateConfiguration { $0.index.vectorWeight = 1 }
        try engine.ingest(source: "apple_mail", records: [
            mail("7|ayse@example.com", "invoice for ayse", ["ayse@example.com"]),
            mail("7|can@example.com", "invoice for can", ["can@example.com"])
        ], cursor: nil)
        try engine.start()
        defer { engine.stop() }
        try await waitUntil("indexed") { engine.status.passages == 2 }
        let hits = engine.search(query: "invoice", scope: audience(["ayse@example.com"], ["apple_mail"])).hits
        XCTAssertEqual(hits.map(\.text), ["invoice for ayse"])
        XCTAssertEqual(hits.map(\.via), ["vector"])
    }

    func test_aMailsAudienceNeverSearchesChatsOrSourcesThatAreOff() throws {
        let engine = try makeEngine(sources: ["whatsapp", "apple_mail", "outlook"])
        try engine.ingest(source: "whatsapp", records: [record("c1", "invoice in a chat", sender: "ayse@example.com")], cursor: nil)
        try engine.ingest(source: "outlook", records: [
            mail("thread-1|ayse@example.com", "invoice in outlook", ["ayse@example.com"])
        ], cursor: nil)
        try engine.updateConfiguration { $0.sources["outlook"]?.enabled = false }
        try buildKeywords(engine)
        let everySource = audience(["ayse@example.com"], ["whatsapp", "apple_mail", "outlook"])
        XCTAssertTrue(engine.search(query: "invoice", scope: everySource).hits.isEmpty)
        XCTAssertTrue(engine.search(query: "invoice", scope: audience(["ayse@example.com"], [])).hits.isEmpty)
        try engine.updateConfiguration { $0.sources["outlook"]?.enabled = true }
        XCTAssertEqual(engine.search(query: "invoice", scope: everySource).hits.map(\.text), ["invoice in outlook"])
    }

    /// An earlier build kept a whole thread under its bare id with everyone ever on it: a mail only
    /// Ayşe got must not come up in a mail to Ayşe and Can.
    func test_aThreadAnEarlierBuildMergedIsNotSearchedByAudience() throws {
        let engine = try makeEngine(sources: ["apple_mail", "outlook"])
        try engine.ingest(source: "apple_mail", records: [
            mail("7", "invoice only ayse got", ["ayse@example.com"]),
            mail("7", "invoice both got", ["ayse@example.com", "can@example.com"])
        ], cursor: nil)
        try engine.ingest(source: "outlook", records: [
            mail("thread-7", "classic invoice", ["ayse@example.com", "can@example.com"]),
            mail("hx-topic:invoice", "invoice from ayse", ["ayse@example.com"]),
            mail("hx-topic:invoice", "invoice from can", ["can@example.com"])
        ], cursor: nil)
        try buildKeywords(engine)
        let scope = audience(["ayse@example.com", "can@example.com"], ["apple_mail", "outlook"])
        XCTAssertTrue(engine.search(query: "invoice", scope: scope).hits.isEmpty)
    }

    /// Mail gives a row number to another message when it rebuilds its index: the text under it is
    /// replaced while the people of the first one stay. A note the user then wrote to themselves must
    /// not come up in a mail to whoever got the first.
    func test_aMessageThatTookOverARowNumberIsNotItsFirstReadersMail() throws {
        let engine = try makeEngine(sources: ["apple_mail"])
        try buildKeywords(engine)
        func ingest(_ conversation: String, _ text: String, _ people: [String]) throws {
            try engine.ingest(source: "apple_mail", records: [MemoryIngestRecord(
                sourceMessageID: "9", conversationID: conversation, conversationTitle: "Invoice", sender: "Someone",
                isFromMe: false, timestamp: Date(), text: text, participants: people, subject: "Invoice"
            )], cursor: nil)
        }
        func found() -> [String] {
            engine.search(query: "invoice", scope: audience(["ayse@example.com"], ["apple_mail"])).hits.map(\.text)
        }
        // As an earlier build stored both.
        try ingest("message-9", "invoice for ayse", ["ayse@example.com"])
        try ingest("message-9", "invoice note to myself", [])
        XCTAssertEqual(found(), [])
        // As the readers write them now: another audience is another conversation.
        try ingest(AppleMailHistoryReader.conversationID(thread: nil, rowID: 9, people: ["ayse@example.com"]),
                   "invoice for ayse", ["ayse@example.com"])
        XCTAssertEqual(found(), ["invoice for ayse"])
        try ingest(AppleMailHistoryReader.conversationID(thread: nil, rowID: 9, people: []), "invoice note to myself", [])
        XCTAssertEqual(found(), [])
    }

    /// Newer conversations that are refused do not take the places of older ones that are not.
    func test_refusedConversationsDoNotUseUpTheLimit() throws {
        let engine = try makeEngine(sources: ["apple_mail"])
        let now = Date()
        func dated(_ conversation: String, _ text: String, _ age: Double) -> MemoryIngestRecord {
            record(conversation, text, title: "Invoice", participants: ["ayse@example.com"],
                   at: now.addingTimeInterval(-age), subject: "Invoice")
        }
        try engine.ingest(source: "apple_mail", records: (1...MemoryStore.sameAudienceLimit).map {
            dated("\($0)", "invoice \($0) of an earlier build", Double($0))
        } + [dated("900|ayse@example.com", "invoice for ayse", 3600)], cursor: nil)
        let hits = engine.search(query: "invoice", scope: audience(["ayse@example.com"], ["apple_mail"])).hits
        XCTAssertEqual(hits.map(\.text), ["invoice for ayse"])
    }

    func test_scopesWithDifferentAudiencesAreDifferent() {
        let ayse = audience(["ayse@example.com"], ["apple_mail"])
        XCTAssertEqual(ayse, audience(["ayse@example.com"], ["apple_mail"]))
        XCTAssertNotEqual(ayse, audience(["can@example.com"], ["apple_mail"]))
        var none = ayse
        none.audience = nil
        XCTAssertNotEqual(ayse, none)
        XCTAssertEqual(Set([ayse, audience(["can@example.com"], ["apple_mail"]), none]).count, 3)
        XCTAssertNotEqual(ayse.hashValue, none.hashValue)
    }

    // MARK: - Exploring search (Playground)

    func test_exploringSearchCoversOnlyTheRequestedEnabledSources() throws {
        let engine = try makeEngine(sources: ["outlook", "whatsapp"])
        try buildKeywords(engine)
        try engine.ingest(source: "outlook", records: [
            record("pilot", "The pilot passed all acceptance tests", sender: "Sam", title: "Pilot - Acme"),
        ], cursor: nil)
        try engine.ingest(source: "whatsapp", records: [
            record("family", "The pilot of our flight to Izmir is late", title: "Family"),
        ], cursor: nil)

        var outlookOnly = MemoryEngine.Scope()
        outlookOnly.global = true
        outlookOnly.sources = ["outlook"]
        let result = engine.search(query: "pilot", scope: outlookOnly)
        XCTAssertEqual(result.scope, "global")
        XCTAssertEqual(result.hits.map(\.text), ["The pilot passed all acceptance tests"])

        XCTAssertEqual(engine.search(query: "pilot", scope: everything).hits.count, 2, "no sources means every enabled one")
        var disabled = MemoryEngine.Scope()
        disabled.global = true
        disabled.sources = ["teams"]
        XCTAssertTrue(engine.search(query: "pilot", scope: disabled).hits.isEmpty, "a source that is off is never searched")
    }

    // MARK: - Answers

    func test_answerSearchUsesOnlyAnswerSourcesAndTheCurrentConversationAndNeverTheQuestion() throws {
        let engine = try makeEngine(sources: ["outlook", "whatsapp", "teams"])
        try buildKeywords(engine)
        try engine.ingest(source: "outlook", records: [
            record("pilot", "The Acme pilot passed all acceptance tests", sender: "Sam", title: "Pilot - Acme"),
        ], cursor: nil)
        try engine.ingest(source: "whatsapp", records: [
            record("family", "The Acme pilot of our flight to Izmir is late", title: "Family"),
        ], cursor: nil)
        let question = record("dana", "How did the Acme pilot go?", sender: "Dana Miles", title: "Dana Miles")
        try engine.ingest(source: "teams", records: [question], cursor: nil)
        let questionID = try XCTUnwrap(engine.latestMessages(source: "teams", conversationID: "dana", limit: 1).first?.recordID)

        let result = engine.answerSearch(question: "How did the Acme pilot go?", sources: ["outlook"],
                                         currentConversation: ("teams", "dana"), excludingRecordIDs: [questionID])
        XCTAssertEqual(result.scope, "answer")
        XCTAssertEqual(result.hits.map(\.text), ["The Acme pilot passed all acceptance tests"],
                       "WhatsApp is not an answer source here, and the question is not its own answer")
    }

    /// Other conversations are opt-in: with no answer source turned on, only the conversation being
    /// answered can supply facts, and with none identified, nothing can.
    func test_answerSourcesAreOffByDefaultAndOnlyTheCurrentConversationIsSearched() throws {
        XCTAssertFalse(MemorySourceCatalog.all.contains { MemorySourceCatalog.isAnswerSource($0.id, settings: nil) })
        XCTAssertFalse(MemorySourceCatalog.isAnswerSource("outlook", settings: MemorySourceSettings(enabled: true)))
        XCTAssertTrue(MemorySourceCatalog.isAnswerSource("outlook", settings: MemorySourceSettings(enabled: true, answerSource: true)))

        let engine = try makeEngine(sources: ["outlook"])
        try buildKeywords(engine)
        try engine.ingest(source: "outlook", records: [
            record("pilot", "The Acme pilot passed all acceptance tests", sender: "Sam", title: "Pilot - Acme"),
            record("board", "The Acme pilot budget is confidential", sender: "Priya", title: "Board"),
        ], cursor: nil)
        let current = engine.answerSearch(question: "How did the Acme pilot go?", sources: [],
                                          currentConversation: ("outlook", "pilot"), excludingRecordIDs: [])
        XCTAssertEqual(current.hits.map(\.text), ["The Acme pilot passed all acceptance tests"])
        XCTAssertTrue(engine.answerSearch(question: "How did the Acme pilot go?", sources: [], currentConversation: nil,
                                          excludingRecordIDs: []).hits.isEmpty)
    }

    /// A choice the user made is kept exactly, on or off; one they never made is off, and the
    /// enabled sources left unset are the ones the controller names once in its log.
    func test_anExplicitAnswerChoiceIsKeptAndUnsetSourcesAreListed() throws {
        XCTAssertTrue(MemorySourceCatalog.isAnswerSource("whatsapp", settings: MemorySourceSettings(enabled: true, answerSource: true)))
        XCTAssertFalse(MemorySourceCatalog.isAnswerSource("outlook", settings: MemorySourceSettings(enabled: true, answerSource: false)))

        let json = """
        {"sources": {"outlook": {"enabled": true, "answer_source": true}, "teams": {"enabled": true, "answer_source": false},
                     "documents": {"enabled": true}, "apple_mail": {"enabled": true}, "whatsapp": {"enabled": false},
                     "calendar": {"enabled": true}}}
        """
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let configuration = try decoder.decode(MemoryConfiguration.self, from: Data(json.utf8))
        XCTAssertEqual(configuration.sources["outlook"]?.answerSource, true)
        XCTAssertEqual(configuration.sources["teams"]?.answerSource, false)
        XCTAssertNil(configuration.sources["documents"]?.answerSource)
        // Calendar can never answer, and a source that is off is not memory's at all.
        XCTAssertEqual(MemorySourceCatalog.sourcesWithUnsetAnswerChoice(in: configuration), ["apple_mail", "documents"])
    }

    /// Calendar events hold what a meeting is and who is in it; answers say only busy and free, so
    /// no event ever becomes a fact, even with "Use for answers" switched on for Calendar.
    func test_calendarEventsAreNeverAnswerFacts() throws {
        XCTAssertFalse(MemorySourceCatalog.isAnswerSource("calendar", settings: MemorySourceSettings(enabled: true, answerSource: true)))
        let engine = try makeEngine(sources: ["calendar"])
        try buildKeywords(engine)
        try engine.ingest(source: "calendar", records: [
            record("event:1", "Meeting: Northwind restructuring review\nWhen: Thu 8 Oct 2026, 10:00–11:00", sender: "Priya",
                   title: "Northwind restructuring review"),
        ], cursor: nil)
        XCTAssertTrue(engine.answerSearch(question: "Are you free Thursday for the Northwind review?", sources: ["calendar"],
                                          currentConversation: nil, excludingRecordIDs: []).hits.isEmpty)
    }

    func test_chatsAreFoundByTitleAndReadNewestFirst() throws {
        let engine = try makeEngine(sources: ["teams"])
        let start = Date(timeIntervalSince1970: 1_790_000_000)
        try engine.ingest(source: "teams", records: [
            record("dana", "Hi!", sender: "Dana Miles", title: "Dana Miles", at: start),
            record("dana", "Is the report ready?", sender: "Dana Miles", title: "Dana Miles", at: start.addingTimeInterval(60)),
        ], cursor: nil)
        let found = engine.findConversations(title: "Dana Miles", sources: ["teams"])
        XCTAssertEqual(found.map(\.conversationId), ["dana"])
        XCTAssertTrue(engine.findConversations(title: "Dana Miles", sources: ["outlook"]).isEmpty, "another app's sources")
        XCTAssertEqual(engine.latestMessages(source: "teams", conversationID: "dana", limit: 5).map(\.text),
                       ["Is the report ready?", "Hi!"])
    }

    // MARK: - Schedule policy

    func test_schedulePolicyRunsSmallDeltasAnytimeAndBacklogsOnlyWhenPluggedInIdleAndCool() {
        var conditions = EmbeddingSchedulePolicy.Conditions(
            isOnACPower: false, isLowPowerMode: false, thermalState: .nominal, userIdleSeconds: 0,
            isGenerating: false, pendingPassages: 50
        )
        XCTAssertEqual(EmbeddingSchedulePolicy.decide(conditions), .run)
        conditions.pendingPassages = 5_000
        XCTAssertNotEqual(EmbeddingSchedulePolicy.decide(conditions), .run, "a backlog waits for power")
        conditions.isOnACPower = true
        XCTAssertNotEqual(EmbeddingSchedulePolicy.decide(conditions), .run, "and for the user to pause")
        conditions.userIdleSeconds = 60
        XCTAssertEqual(EmbeddingSchedulePolicy.decide(conditions), .run)
        conditions.thermalState = .serious
        XCTAssertNotEqual(EmbeddingSchedulePolicy.decide(conditions), .run)
        conditions.thermalState = .nominal
        conditions.isLowPowerMode = true
        XCTAssertNotEqual(EmbeddingSchedulePolicy.decide(conditions), .run)
        conditions.isLowPowerMode = false
        conditions.isGenerating = true
        XCTAssertNotEqual(EmbeddingSchedulePolicy.decide(conditions), .run)
        conditions.pendingPassages = 0
        XCTAssertEqual(EmbeddingSchedulePolicy.decide(conditions), .wait("Nothing to index"))
    }

    // MARK: - With the embedding model

    /// Indexing and search by meaning end to end (`COTABBY_TEST_EMBEDDING_MODEL_PATH`).
    func test_indexedMessagesAreFoundByMeaningWithinTheirScope() async throws {
        guard let path = ProcessInfo.processInfo.environment["COTABBY_TEST_EMBEDDING_MODEL_PATH"],
              FileManager.default.fileExists(atPath: path) else {
            throw XCTSkip("Set COTABBY_TEST_EMBEDDING_MODEL_PATH to the embedding .gguf to run this test")
        }
        let engine = try makeEngine(sources: ["whatsapp"], modelURL: URL(fileURLWithPath: path))
        try engine.start()
        defer { engine.stop() }
        try engine.ingest(source: "whatsapp", records: [
            record("ayse", "The September invoice was paid by bank transfer.", title: "Ayşe", participants: ["Ayşe"]),
            record("ayse", "Yarın saat üçte Karaköy'de buluşalım.", title: "Ayşe", participants: ["Ayşe"]),
            record("can", "My invoice for September is still unpaid.", sender: "Can", title: "Can", participants: ["Can"]),
        ], cursor: nil)
        let deadline = Date().addingTimeInterval(30)
        while engine.status.passages < 3, Date() < deadline { try await Task.sleep(nanoseconds: 100_000_000) }
        XCTAssertEqual(engine.status.passages, 3)

        let result = engine.search(query: "was the payment made?", scope: scope("Ayşe", ["whatsapp"]), topK: 1)
        XCTAssertEqual(result.hits.first?.text, "The September invoice was paid by bank transfer.",
                       "found by meaning: 'payment' appears in neither message")
        XCTAssertGreaterThan(result.hits.first?.similarity ?? 0, 0.3)
        let turkish = engine.search(query: "when do we meet tomorrow", scope: scope("Ayşe", ["whatsapp"]), topK: 1)
        XCTAssertEqual(turkish.hits.first?.text, "Yarın saat üçte Karaköy'de buluşalım.", "across languages")
    }
}

/// An embedding model without a model: every text gets the same vector, except that a call
/// containing `failingOn` throws, as llama.cpp does for a batch it cannot decode, or every call
/// does (`failsAlways`), as after a GPU failure.
private final class FakeEmbedder: PassageEmbedding, @unchecked Sendable {
    private let failingOn: String?
    private let failsAlways: Bool
    private let error: EmbeddingCore.EmbeddingError
    private let lock = NSLock()
    private var failureCount = 0

    init(failingOn: String? = nil, error: EmbeddingCore.EmbeddingError = .failed, failsAlways: Bool = false) {
        self.failingOn = failingOn
        self.failsAlways = failsAlways
        self.error = error
    }

    var failures: Int { lock.withLock { failureCount } }

    func load(modelPath: String) throws {}
    func unload() {}

    func embedQuery(_ text: String, task: EmbeddingCore.QueryTask) throws -> [Float] { [1, 0, 0, 0] }

    func embedPassages(_ texts: [String]) throws -> [[Float]] {
        if failsAlways || texts.contains(where: { text in failingOn.map { text.contains($0) } ?? false }) {
            lock.withLock { failureCount += 1 }
            throw error
        }
        return texts.map { _ in [1, 0, 0, 0] }
    }
}

/// A model whose first call waits until the test releases it.
private final class HeldEmbedder: PassageEmbedding, @unchecked Sendable {
    private let gate = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var callCount = 0

    var calls: Int { lock.withLock { callCount } }
    func release() { gate.signal() }

    func load(modelPath: String) throws {}
    func unload() {}
    func embedQuery(_ text: String, task: EmbeddingCore.QueryTask) throws -> [Float] { [1, 0, 0, 0] }

    func embedPassages(_ texts: [String]) throws -> [[Float]] {
        let call = lock.withLock { () -> Int in
            callCount += 1
            return callCount
        }
        if call == 1 { gate.wait() }
        return texts.map { _ in [1, 0, 0, 0] }
    }
}

/// A clock the test moves by hand.
private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value = Date()

    var now: Date { lock.withLock { value } }
    func advance(_ seconds: TimeInterval) { lock.withLock { value += seconds } }
}
