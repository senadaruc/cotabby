import CryptoKit
import Foundation
import SQLite3
import XCTest
@testable import Cotabby

/// Pins conversation memory's encrypted store: the on-disk format (fixed known-answer values, so a
/// change that would make existing stores unreadable fails here), the scope keys, idempotent upserts,
/// filter-first keyword search, purging, and that nothing personal is readable on disk.
final class MemoryStoreTests: XCTestCase {
    private var directory: URL!
    private let key = SymmetricKey(data: Data(0..<32))

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("memory-store-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func makeStore(key: SymmetricKey? = nil) throws -> MemoryStore {
        try MemoryStore(path: directory.appendingPathComponent("messages.sqlite"), vault: MemoryVault(rootKey: key ?? self.key))
    }

    private func record(
        _ conversation: String, _ text: String, sender: String = "Ayşe", me: Bool = false, title: String? = nil,
        participants: [String] = [], at timestamp: Date = Date(), id: String? = nil
    ) -> MemoryIngestRecord {
        MemoryIngestRecord(
            sourceMessageID: id ?? "\(conversation):\(text)", conversationID: conversation,
            conversationTitle: title ?? conversation, sender: sender, isFromMe: me, timestamp: timestamp,
            text: text, participants: participants, subject: nil
        )
    }

    /// Every vector of `model`, read page by page as the engine's load does.
    private func allVectors(_ store: MemoryStore, model: String, pageSize: Int = 2) throws -> [MemoryStore.StoredVector] {
        var found: [MemoryStore.StoredVector] = []
        var next: Int64? = 0
        while let rowID = next {
            let page = try store.vectorPage(model: model, after: rowID, limit: pageSize)
            XCTAssertLessThanOrEqual(page.vectors.count, pageSize)
            found += page.vectors
            next = page.nextRowID
        }
        return found
    }

    // MARK: - On-disk format

    /// Known-answer values sealed and tagged with the key bytes 0..<32 (AES-256-GCM and HMAC-SHA256
    /// with the documented subkeys); they must keep opening and matching.
    func test_knownSealedValuesOpenAndTagsMatch() throws {
        let vault = MemoryVault(rootKey: key)
        let sealed = Data(hex: "80dc6f628849e8ace07efe9369c8e34f23f979564036f325faf642dc36bbb6592fe4d24d53979801bab69c57554a160d9b1ab425a2231180a2c83528bd0863")
        XCTAssertEqual(try vault.open(sealed), "Merhaba dünya, the invoice is paid")
        XCTAssertEqual(vault.tag("title\u{1f}poc results"), "195de12496601a745ae14d3ec29655f9")
        XCTAssertNoThrow(try vault.verify(Data(hex: "2c78aafa8701d9ffeda9a7904a36fd8a5b37052a99a8a60919c1e5328d796ffe3087a9a9223a0f8fbb11a80365aa0b78a4257a33f941e1")))
        let store = try makeStore()
        XCTAssertEqual(store.recordID(source: "whatsapp", sourceMessageID: "A1"), "whatsapp:3b81395c7d56517ad8b31f11f3eaf0ae")
        XCTAssertEqual(try vault.open(try vault.seal("round trip")), "round trip")
    }

    func test_aStoreOpenedWithAnotherKeyIsRefused() throws {
        _ = try makeStore()
        XCTAssertThrowsError(try makeStore(key: SymmetricKey(data: Data(repeating: 0, count: 32))))
    }

    // MARK: - Sync checks

    func test_theLastCheckIsKeptPerSourceAndGoesWithItsSource() throws {
        let store = try makeStore()
        XCTAssertNil(try store.sourceStats("chat").lastChecked)
        try store.setChecked(source: "chat", at: Date(timeIntervalSince1970: 100))
        try store.setChecked(source: "chat", at: Date(timeIntervalSince1970: 200))
        try store.setChecked(source: "mail", at: Date(timeIntervalSince1970: 300))
        let reopened = try makeStore()
        XCTAssertEqual(try reopened.sourceStats("chat").lastChecked, 200)
        XCTAssertNil(try reopened.sourceStats("chat").lastSync, "checking stores no cursor")

        try reopened.deleteSource("chat")
        XCTAssertNil(try reopened.sourceStats("chat").lastChecked)
        XCTAssertEqual(try reopened.sourceStats("mail").lastChecked, 300)
        try reopened.deleteEverything()
        try reopened.reclaimSpace()
        XCTAssertNil(try reopened.sourceStats("mail").lastChecked)
    }

    // MARK: - Writing

    func test_participantsNeverIncludeTheUser() throws {
        let store = try makeStore()
        try store.upsert(source: "chat", records: [
            record("c1", "hello there friend", sender: "Me", me: true, participants: ["Ayşe"]),
            record("c1", "hi back to you", sender: "Ayşe"),
        ])
        XCTAssertEqual(try store.conversation(source: "chat", conversationID: "c1")?.participants, ["ayşe"])
    }

    /// A mail's people are its addresses: a display name is the sender's to choose and never an
    /// identity that could match someone else's conversations.
    func test_aMailSendersDisplayNameIsNeverAParticipant() throws {
        let store = try makeStore()
        try store.upsert(source: "apple_mail", records: [
            MemoryIngestRecord(sourceMessageID: "m1", conversationID: "t1", conversationTitle: "Budget", sender: "Ayşe",
                               isFromMe: false, timestamp: Date(), text: "send the numbers",
                               participants: ["mallory@example.org"], subject: "Budget")
        ])
        XCTAssertEqual(try store.conversation(source: "apple_mail", conversationID: "t1")?.participants, ["mallory@example.org"])
    }

    func test_upsertIsIdempotentAndEditsNeedIndexingAgain() throws {
        let store = try makeStore()
        XCTAssertEqual(try store.upsert(source: "chat", records: [record("c1", "original text here", id: "m1")]).changed, 1)
        let message = try XCTUnwrap(try store.unindexedMessages(sources: ["chat"], limit: 10).first)
        try store.saveIndexEntries([(message, [("p1", HalfPrecision.encode([0.5, 0.5, 0.5, 0.5]))])], model: "m")
        XCTAssertEqual(try store.unindexedCount(sources: ["chat"]), 0)
        XCTAssertEqual(try store.upsert(source: "chat", records: [record("c1", "original text here", id: "m1")]).changed, 0)
        XCTAssertEqual(try store.upsert(source: "chat", records: [record("c1", "edited text here", id: "m1")]).replacedRecordIDs.count, 1)
        XCTAssertEqual(try store.unindexedMessages(sources: ["chat"], limit: 10).map(\.text), ["edited text here"])
        XCTAssertTrue(try allVectors(store, model: "m").isEmpty, "an edited message loses its old vector")
    }

    /// A message edited, moved or deleted while it was being embedded keeps its new state: the old
    /// snapshot's vectors are not saved, and it stays pending.
    func test_indexingNeverSavesAMessageThatChangedWhileItWasEmbedded() throws {
        let store = try makeStore()
        try store.upsert(source: "chat", records: [record("c1", "original text here", id: "m1"), record("c1", "second message", id: "m2")])
        let snapshot = try store.unindexedMessages(sources: ["chat"], limit: 10)
        try store.upsert(source: "chat", records: [record("c1", "edited text here", id: "m1")])
        let vector = HalfPrecision.encode([0.5, 0.5, 0.5, 0.5])
        let saved = try store.saveIndexEntries(snapshot.map { ($0, [("p-" + $0.recordID, vector)]) }, model: "m")
        let edited = store.recordID(source: "chat", sourceMessageID: "m1")
        XCTAssertFalse(saved.contains(edited))
        XCTAssertEqual(saved, [store.recordID(source: "chat", sourceMessageID: "m2")])
        XCTAssertEqual(try store.unindexedMessages(sources: ["chat"], limit: 10).map(\.text), ["edited text here"])
        XCTAssertEqual(try store.keywordSearch(query: "edited", conversations: [
            (source: "chat", conversationKey: store.conversationKey(source: "chat", conversationID: "c1"))
        ], limit: 5).map(\.recordID), [edited], "the edit survives")
        try store.deleteSource("chat")
        XCTAssertTrue(try store.saveIndexEntries(snapshot.map { ($0, [("p-" + $0.recordID, vector)]) }, model: "m").isEmpty,
                      "a deleted message gets no vectors back")
        XCTAssertTrue(try allVectors(store, model: "m").isEmpty)
    }

    /// A set-aside message is neither pending nor read for indexing, until it is retried, edited,
    /// the index is rebuilt or the embedding model changes.
    func test_setAsideMessagesAreNotPendingUntilSomethingChanges() throws {
        let store = try makeStore()
        try store.upsert(source: "chat", records: [record("c1", "the bad message", id: "bad"), record("c1", "a good message", id: "good")])
        let bad = store.recordID(source: "chat", sourceMessageID: "bad")
        let good = store.recordID(source: "chat", sourceMessageID: "good")
        func pending() throws -> Set<String> { Set(try store.unindexedMessages(sources: ["chat"], limit: 10).map(\.recordID)) }

        XCTAssertEqual(try store.setAside(recordIDs: [bad]), 1)
        XCTAssertEqual(try pending(), [good])
        XCTAssertEqual(try store.unindexedCount(sources: ["chat"]), 1)
        XCTAssertEqual(try store.sourceStats("chat").pending, 1)
        XCTAssertEqual(try store.setAsideCount(sources: ["chat"]), 1)
        XCTAssertEqual(try store.retrySetAside(), 1)
        XCTAssertEqual(try pending(), [bad, good])

        try store.setAside(recordIDs: [bad])
        try store.upsert(source: "chat", records: [record("c1", "the bad message, edited", id: "bad")])
        XCTAssertEqual(try pending(), [bad, good], "an edited message gets a fresh attempt")

        try store.setAside(recordIDs: [bad])
        try store.resetIndex()
        XCTAssertEqual(try pending(), [bad, good], "so does everything when the index is rebuilt")

        let message = try XCTUnwrap(try store.unindexedMessages(sources: ["chat"], limit: 10).first { $0.recordID == good })
        try store.saveIndexEntries([(message, [("p1", HalfPrecision.encode([1, 0]))])], model: "old")
        XCTAssertEqual(try store.setAside(recordIDs: [bad, good]), 1, "an indexed message is never set aside")
        try store.invalidateVectors(notMadeBy: "old")
        XCTAssertEqual(try pending(), [], "the same model changes nothing")
        try store.invalidateVectors(notMadeBy: "new")
        XCTAssertEqual(try pending(), [bad, good])
    }

    /// The failure was the old text's: a message edited while it was being embedded stays pending.
    func test_aMessageEditedSinceItWasReadIsNotSetAside() throws {
        let store = try makeStore()
        try store.upsert(source: "chat", records: [record("c1", "original text here", id: "m1")])
        let read = try XCTUnwrap(try store.unindexedMessages(sources: ["chat"], limit: 1).first)
        try store.upsert(source: "chat", records: [record("c1", "edited text here", id: "m1")])
        XCTAssertEqual(try store.setAside(recordIDs: [read.recordID], textTags: [read.recordID: read.textTag]), 0)
        XCTAssertEqual(try store.unindexedCount(sources: ["chat"]), 1)
    }

    func test_anUndecryptableMessageIsSetAsideInsteadOfStayingPending() throws {
        let store = try makeStore()
        try store.upsert(source: "chat", records: [record("c1", "damaged on disk", id: "bad"), record("c1", "a good message", id: "good")])
        let other = try MemoryDatabase(path: directory.appendingPathComponent("messages.sqlite").path)
        try other.run("UPDATE messages SET text = ? WHERE record_id = ?",
                      [.blob(Data("garbage".utf8)), .text(store.recordID(source: "chat", sourceMessageID: "bad"))])
        let reported = expectation(description: "reported for the log")
        store.didSetAsideUnreadable = { count in
            XCTAssertEqual(count, 1)
            reported.fulfill()
        }
        XCTAssertEqual(try store.unindexedMessages(sources: ["chat"], limit: 10).map(\.text), ["a good message"])
        wait(for: [reported], timeout: 0)
        XCTAssertEqual(try store.unindexedCount(sources: ["chat"]), 1)
        XCTAssertEqual(try store.setAsideCount(sources: ["chat"]), 1)
    }

    /// Retrying at launch reads the set-aside rows only, not the whole table.
    func test_retryingSetAsideMessagesUsesItsOwnIndex() throws {
        _ = try makeStore()
        let database = try MemoryDatabase(path: directory.appendingPathComponent("messages.sqlite").path)
        for statement in ["UPDATE messages SET indexed = 0 WHERE indexed = 2",
                          "SELECT COUNT(*) FROM messages WHERE indexed = 2 AND source IN ('chat')"] {
            let plan = try database.rows("EXPLAIN QUERY PLAN " + statement).compactMap { $0["detail"]?.string }.joined()
            XCTAssertTrue(plan.contains("INDEX messages_set_aside") || plan.contains("INDEX messages_unindexed (source=? AND indexed=?)"),
                          plan)
            XCTAssertFalse(plan.contains("SCAN"), plan)
        }
    }

    /// A later read can move a message to another conversation (a corrected mail audience) or
    /// correct who wrote it; the stored message follows, and an emptied conversation goes.
    func test_aMessageMovedOrReattributedIsUpdated() throws {
        let store = try makeStore()
        try store.upsert(source: "chat", records: [record("A", "the invoice is paid", title: "Alpha", id: "m1")])
        try store.upsert(source: "chat", records: [record("B", "the invoice is paid", me: true, title: "Beta", id: "m1")])
        XCTAssertTrue(try store.findConversations(title: "Alpha", sources: ["chat"]).isEmpty, "the emptied conversation is gone")
        let beta = try XCTUnwrap(try store.findConversations(title: "Beta", sources: ["chat"]).first)
        XCTAssertEqual(beta.conversationId, "B")
        let message = try XCTUnwrap(try store.unindexedMessages(sources: ["chat"], limit: 5).first)
        XCTAssertEqual(message.conversationKey, store.conversationKey(source: "chat", conversationID: "B"))
        XCTAssertTrue(message.isFromMe)
    }

    /// Purging an excluded person or conversation leaves no conversation row (sealed title, title
    /// tag) or participant row behind, only the conversations that still hold messages.
    func test_purgeRemovesTheConversationsItEmpties() throws {
        let store = try makeStore()
        try store.upsert(source: "chat", records: [
            record("c1", "from the boss", sender: "Boss", title: "Boss", participants: ["Boss"]),
            record("c2", "lunch at noon", sender: "Can", title: "Can", participants: ["Can"])
        ])
        XCTAssertEqual(try store.purge(excludedConversations: [], excludedParticipants: ["Boss"], olderThan: nil).count, 1)
        XCTAssertTrue(try store.findConversations(title: "Boss", sources: ["chat"]).isEmpty)
        XCTAssertNil(try store.conversation(source: "chat", conversationID: "c1"))
        XCTAssertTrue(try store.conversationsSeenBy(audience: ["boss"], excluding: ("chat", "")).isEmpty)
        XCTAssertEqual(try store.findConversations(title: "Can", sources: ["chat"]).count, 1)
        XCTAssertEqual(try store.purge(excludedConversations: ["c2"], excludedParticipants: [], olderThan: nil),
                       [store.recordID(source: "chat", sourceMessageID: "c2:lunch at noon")])
        XCTAssertNil(try store.conversation(source: "chat", conversationID: "c2"))
    }

    func test_vectorsRoundTripAndAnotherModelsVectorsAreDropped() throws {
        let store = try makeStore()
        try store.upsert(source: "chat", records: [record("c1", "the invoice is paid")])
        let message = try XCTUnwrap(try store.unindexedMessages(sources: ["chat"], limit: 1).first)
        let vector = HalfPrecision.encode([0.25, -0.5, 1, 0])
        try store.saveIndexEntries([(message, [("p1", vector)])], model: "old-model")
        XCTAssertEqual(try allVectors(store, model: "old-model").first?.vector, vector)
        XCTAssertEqual(try store.invalidateVectors(notMadeBy: "new-model"), 1)
        XCTAssertTrue(try allVectors(store, model: "old-model").isEmpty)
    }

    /// Pages cover every vector exactly once, whether or not the last one is full, past gaps in the
    /// row ids and past a row that does not decrypt; another model's vectors are left out.
    func test_vectorPagesReturnEveryVectorOnce() throws {
        let store = try makeStore()
        try store.upsert(source: "chat", records: (0..<12).map { record("c1", "message number \($0)", id: "m\($0)") })
        let messages = try store.unindexedMessages(sources: ["chat"], limit: 20).sorted { $0.text < $1.text }
        func vector(_ number: Int) -> [UInt16] { HalfPrecision.encode([Float(number), 1, 0, 0]) }
        for (number, message) in messages.enumerated() {
            try store.saveIndexEntries([(message, [(message.recordID, vector(number))])], model: number == 8 ? "other" : "m")
        }
        try store.upsert(source: "chat", records: [record("c1", "edited", id: "m3")])
        XCTAssertEqual(try store.vectorCount(), 11)
        let edited = store.recordID(source: "chat", sourceMessageID: "m3")
        let expected = Dictionary(uniqueKeysWithValues: messages.enumerated().filter { $0.offset != 8 && $0.element.recordID != edited }
            .map { ($0.element.recordID, vector($0.offset)) })
        for pageSize in [1, 3, 5, 10, 100] {
            let found = try allVectors(store, model: "m", pageSize: pageSize)
            XCTAssertEqual(found.count, 10, "page size \(pageSize)")
            XCTAssertEqual(Dictionary(uniqueKeysWithValues: found.map { ($0.passageID, $0.vector) }), expected, "page size \(pageSize)")
        }

        let other = try MemoryDatabase(path: directory.appendingPathComponent("messages.sqlite").path)
        try other.run("UPDATE vectors SET vector = ? WHERE record_id = ?", [.blob(Data("garbage".utf8)), .text(messages[0].recordID)])
        XCTAssertEqual(try allVectors(store, model: "m", pageSize: 1).count, 9, "a page with nothing readable is not the end")
        XCTAssertEqual(try store.vectorPage(model: "m", after: 0, limit: 100).unreadable, 1)
    }

    func test_purgeRemovesExcludedPeopleAndExpiredMessages() throws {
        let store = try makeStore()
        let old = Date().addingTimeInterval(-400 * 86_400)
        try store.upsert(source: "chat", records: [
            record("c1", "from the boss today", sender: "Boss"),
            record("c2", "an old message here", at: old),
            record("c3", "a fresh message here"),
        ])
        let removed = try store.purge(excludedConversations: [], excludedParticipants: ["boss"],
                                      olderThan: Date().addingTimeInterval(-365 * 86_400).timeIntervalSince1970)
        XCTAssertEqual(Set(removed), [
            store.recordID(source: "chat", sourceMessageID: "c1:from the boss today"),
            store.recordID(source: "chat", sourceMessageID: "c2:an old message here")
        ])
        XCTAssertEqual(try store.unindexedMessages(sources: ["chat"], limit: 10).map(\.conversationID), ["c3"])
    }

    // MARK: - Reading

    func test_keywordSearchNeverLeavesTheGivenConversationsAndMatchesPrefixes() throws {
        let store = try makeStore()
        try store.upsert(source: "chat", records: [
            record("c1", "the invoice is paid"), record("c1", "lunch tomorrow"), record("c2", "the invoice is late", sender: "Can"),
        ])
        let scope = [(source: "chat", conversationKey: store.conversationKey(source: "chat", conversationID: "c1"))]
        XCTAssertEqual(try store.keywordSearch(query: "invo", conversations: scope, limit: 5).map(\.text), ["the invoice is paid"])
        XCTAssertEqual(try store.keywordSearch(query: "late", conversations: scope, limit: 5).map(\.text), [])
        XCTAssertEqual(try store.keywordSearch(query: "invoice", conversations: [], limit: 5).map(\.text), [])
    }

    /// Pages give every message's words once, subjects included, whatever the page size and past a
    /// row that does not decrypt.
    func test_keywordPagesReturnEveryMessageOnce() throws {
        let store = try makeStore()
        try store.upsert(source: "chat", records: (0..<6).map { record("c\($0 % 2)", "message \($0)", id: "m\($0)") })
        try store.upsert(source: "apple_mail", records: [
            MemoryIngestRecord(sourceMessageID: "a", conversationID: "t", conversationTitle: "Budget", sender: "Ayşe", isFromMe: false,
                               timestamp: Date(), text: "numbers", participants: [], subject: "Budget")
        ])
        let other = try MemoryDatabase(path: directory.appendingPathComponent("messages.sqlite").path)
        try other.run("UPDATE messages SET text = ? WHERE record_id = ?",
                      [.blob(Data("garbage".utf8)), .text(store.recordID(source: "chat", sourceMessageID: "m3"))])
        for pageSize in [1, 3, 7, 100] {
            var found: [MemoryStore.KeywordMessage] = []
            var next: Int64? = 0
            while let rowID = next {
                let page = try store.keywordPage(after: rowID, limit: pageSize)
                found += page.messages
                next = page.nextRowID
            }
            XCTAssertEqual(found.map { $0.text.trimmingCharacters(in: .whitespaces) },
                           ["message 0", "message 1", "message 2", "message 4", "message 5", "numbers Budget"], "page size \(pageSize)")
            XCTAssertEqual(found.first?.recordID, store.recordID(source: "chat", sourceMessageID: "m0"))
            XCTAssertEqual(found.last?.source, "apple_mail")
            XCTAssertEqual(found.last?.conversationKey, store.conversationKey(source: "apple_mail", conversationID: "t"))
        }
    }

    /// What an upsert says changed is what the keyword index is fed: new and edited, not unchanged.
    func test_upsertReportsInsertedAndChangedMessages() throws {
        let store = try makeStore()
        func id(_ message: String) -> String { store.recordID(source: "chat", sourceMessageID: message) }
        let first = try store.upsert(source: "chat", records: [record("c1", "one", id: "m1"), record("c1", "two", id: "m2")])
        XCTAssertEqual(first.changedRecordIDs, [id("m1"), id("m2")])
        let second = try store.upsert(source: "chat", records: [
            record("c1", "one", id: "m1"), record("c1", "two, edited", id: "m2"), record("c1", "three", id: "m3")
        ])
        XCTAssertEqual(second.changedRecordIDs, [id("m2"), id("m3")])
        XCTAssertEqual(second.replacedRecordIDs, [id("m2")])
    }

    /// Secure deletion comes back on whether the work in between succeeds or throws.
    func test_secureDeletionIsOnlyOffForTheWorkGiven() throws {
        let database = try MemoryDatabase(path: directory.appendingPathComponent("other.sqlite").path)
        func isOn() throws -> Bool { try database.rows("PRAGMA secure_delete").first?["secure_delete"]?.int == 1 }
        XCTAssertTrue(try isOn())
        XCTAssertFalse(try database.withoutSecureDelete(isOn))
        XCTAssertTrue(try isOn())
        XCTAssertThrowsError(try database.withoutSecureDelete { try database.execute("not SQL") })
        XCTAssertTrue(try isOn())
    }

    func test_titlesFindConversationsOnlyInTheGivenSources() throws {
        let store = try makeStore()
        try store.upsert(source: "apple_mail", records: [record("t1", "numbers are in", title: "POC results")])
        try store.upsert(source: "whatsapp", records: [record("w1", "hi", title: "POC results")])
        XCTAssertEqual(try store.findConversations(title: "Re: poc results", sources: ["apple_mail"]).map(\.source), ["apple_mail"])
    }

    func test_sameAudienceNeedsExactlyTheSamePeople() throws {
        let store = try makeStore()
        try store.upsert(source: "chat", records: [record("dm", "private note", me: true, participants: ["Avery"])])
        try store.upsert(source: "chat", records: [record("group", "group note", me: true, participants: ["Avery", "Vic"])])
        try store.upsert(source: "mail", records: [record("thread", "mail to avery", me: true, participants: ["avery"])])
        let seen = try store.conversationsSeenBy(audience: ["Avery"], excluding: nil)
        XCTAssertEqual(Set(seen.map(\.source)), ["chat", "mail"])
        XCTAssertFalse(seen.contains { $0.conversationKey == store.conversationKey(source: "chat", conversationID: "group") })
    }

    /// A mail's audience is addresses, and a chat contact can call themselves by one: only the given
    /// sources count, and the others do not use up the limit.
    func test_sameAudienceCanBeLimitedToSources() throws {
        let store = try makeStore()
        let start = Date()
        try store.upsert(source: "outlook", records: [
            record("mail", "to the boss", me: true, participants: ["boss@example.com"], at: start.addingTimeInterval(-60))
        ])
        try store.upsert(source: "whatsapp", records: [record("chat", "hi", sender: "boss@example.com", at: start)])
        func sources(_ wanted: Set<String>?, limit: Int = 50) throws -> [String] {
            try store.conversationsSeenBy(audience: ["boss@example.com"], excluding: nil, sources: wanted, limit: limit).map(\.source)
        }
        XCTAssertEqual(try sources(nil), ["whatsapp", "outlook"], "no restriction, as before")
        XCTAssertEqual(try sources(["outlook", "apple_mail"], limit: 1), ["outlook"])
        XCTAssertEqual(try sources(["apple_mail"]), [])
        XCTAssertEqual(try sources([]), [], "no source is not every source")
    }

    /// Whole words across the conversations of a source, over what the store hands the index
    /// (before the index was in memory, this was a query over tagged terms).
    func test_keywordIndexOverTheStoreFindsWholeWordsAcrossConversations() throws {
        let store = try makeStore()
        try store.upsert(source: "outlook", records: [
            record("t1", "Acme POC passed all acceptance tests"), record("t2", "lunch on friday"),
        ])
        let index = KeywordIndex()
        for message in try store.keywordPage(after: 0, limit: 10).messages {
            index.upsert(recordID: message.recordID, source: message.source, conversationKey: message.conversationKey, text: message.text)
        }
        let hits = index.search(query: "how did the Acme POC go?", sources: ["outlook"], limit: 5)
        XCTAssertEqual(try hits.compactMap { try store.message(recordID: $0)?.text }, ["Acme POC passed all acceptance tests"])
        XCTAssertTrue(index.search(query: "Acm", sources: ["outlook"], limit: 5).isEmpty)
        XCTAssertTrue(index.search(query: "Acme", sources: ["whatsapp"], limit: 5).isEmpty)
    }

    /// Overwriting the free pages counts a page as SQLite does, without the bytes the file reserves
    /// at its end: counted too large, a step spills over into more pages than are free and grows the
    /// file. With none reserved, and with the 12 that files made by some macOS versions have.
    func test_scrubbingUsesExactlyTheFreePages() throws {
        try assertScrubbingUsesExactlyTheFreePages(reserved: 0)
        try assertScrubbingUsesExactlyTheFreePages(reserved: 12)
    }

    private func assertScrubbingUsesExactlyTheFreePages(reserved: Int32) throws {
        let path = directory.appendingPathComponent("scrub-\(reserved).sqlite").path
        let marker = Data("old-word-tag".utf8)
        // The layout is fixed when the first page is written.
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &handle), SQLITE_OK)
        var bytes = reserved
        XCTAssertEqual(sqlite3_file_control(handle, "main", SQLITE_FCNTL_RESERVE_BYTES, &bytes), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(handle, "PRAGMA page_size = 4096; VACUUM; CREATE TABLE first(x)", nil, nil, nil), SQLITE_OK)
        sqlite3_close(handle)
        do {
            let database = try MemoryDatabase(path: path)
            try database.execute("CREATE TABLE old (tag TEXT NOT NULL)")
            try database.run("""
                WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 200000)
                INSERT INTO old SELECT 'old-word-tag' || i FROM n
                """)
            try database.withoutSecureDelete { try database.run("DROP TABLE old") }
            try database.checkpoint()
            XCTAssertNotNil(try Data(contentsOf: URL(fileURLWithPath: path)).range(of: marker))
        }
        let header = try Data(contentsOf: URL(fileURLWithPath: path)).prefix(21)
        let database = try MemoryDatabase(path: path)
        XCTAssertEqual(Int32(header[20]), reserved, "the fixture has the layout it is meant to")
        XCTAssertEqual(try database.reservedBytesPerPage(), Int64(reserved))
        let pages = try database.pragma("page_count")
        XCTAssertGreaterThan(try database.pragma("freelist_count"), 1000, "more than one step of them")
        try database.scrubFreePages()
        XCTAssertLessThanOrEqual(try database.pragma("page_count"), pages + 1, "\(reserved) reserved")
        XCTAssertEqual(try database.rows("PRAGMA integrity_check"), [["integrity_check": .text("ok")]])
        // The log is there while the connection is open, and must not have kept a copy either.
        for suffix in ["", "-wal"] {
            XCTAssertNil(try Data(contentsOf: URL(fileURLWithPath: path + suffix)).range(of: marker), "\(reserved) reserved, \(suffix)")
        }
    }

    func test_nothingPersonalIsReadableOnDisk() throws {
        let store = try makeStore()
        let marker = "Zyxwvut-secret-plan"
        try store.upsert(source: "whatsapp", records: [
            record("whatsapp-ayse", "the \(marker) is ready", sender: "Ayşe Yılmaz", title: "Ayşe Yılmaz", participants: ["ayse@example.com"]),
        ])
        let message = try XCTUnwrap(try store.unindexedMessages(sources: ["whatsapp"], limit: 1).first)
        try store.saveIndexEntries([(message, [("p1", HalfPrecision.encode([1, 2, 3]))])], model: "m")
        try store.setCursor("cursor-\(marker)", source: "whatsapp")
        for file in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
            let data = try Data(contentsOf: file)
            for secret in [marker, "Ayşe", "ayse@example.com", "whatsapp-ayse", "secret", "ready"] {
                XCTAssertNil(data.range(of: Data(secret.utf8)), "\(secret) readable in \(file.lastPathComponent)")
            }
        }
        // Not even tagged words: tags repeat with the words, so they show how often each occurs.
        let database = try MemoryDatabase(path: directory.appendingPathComponent("messages.sqlite").path)
        let names = try database.rows("SELECT name FROM sqlite_master").compactMap { $0["name"]?.string }
        XCTAssertTrue(names.contains("messages"))
        XCTAssertEqual(names.filter { $0.contains("term") || $0.contains("fts") }, [])
    }
}

private extension Data {
    init(hex: String) {
        var bytes: [UInt8] = []
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            bytes.append(UInt8(hex[index..<next], radix: 16) ?? 0)
            index = next
        }
        self.init(bytes)
    }
}
