import XCTest
@testable import Cotabby

/// Pins the in-memory keyword index: its ranking is BM25 over the documents of the search's own
/// scope (checked against a plain implementation written here), a search never returns a message
/// from outside its scope, and replacing, removing and compacting leave exactly the right documents.
final class KeywordIndexTests: XCTestCase {
    private struct Document {
        let id: String
        let source: String
        let conversation: String
        let text: String
    }

    private func add(_ documents: [Document], to index: KeywordIndex) {
        for document in documents {
            index.upsert(recordID: document.id, source: document.source, conversationKey: document.conversation, text: document.text)
        }
    }

    private func reference(_ source: String, _ conversation: String) -> MemoryConversationReference {
        MemoryConversationReference(source: source, conversationKey: conversation)
    }

    /// A corpus of 300 messages from a small vocabulary with repeats, so words are common and rare,
    /// lengths differ and equal scores occur. Fixed, so a failure repeats.
    private func corpus() -> [Document] {
        var state: UInt64 = 42
        func next(_ bound: Int) -> Int {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int((state >> 33) % UInt64(bound))
        }
        return (0..<300).map { number in
            let words = (0..<(1 + next(30))).map { _ in "word\(next(1 + next(40)))" }
            // Ids out of insertion order, so the order of ties is not the order of insertion.
            return Document(id: "r\((number * 7919) % 1000)", source: ["chat", "mail", "notes"][next(3)], conversation: "c\(next(6))",
                            text: words.joined(separator: " "))
        }
    }

    /// BM25 straight from its definition, over `documents` (the scope).
    private func reference(_ query: String, _ documents: [Document], limit: Int) -> [String] {
        let tokens = documents.map { MemoryTerms.terms($0.text) }
        let count = Double(documents.count)
        let average = max(Double(tokens.reduce(0) { $0 + $1.count }) / max(count, 1), 1)
        var scores: [String: Double] = [:]
        for term in Set(MemoryTerms.terms(query)).sorted() {
            let df = Double(tokens.filter { $0.contains(term) }.count)
            let idf = Foundation.log(1 + (count - df + 0.5) / (df + 0.5))
            for (document, words) in zip(documents, tokens) {
                let tf = Double(words.filter { $0 == term }.count)
                guard tf > 0 else { continue }
                scores[document.id, default: 0] += idf * tf * 2.2 / (tf + 1.2 * (0.25 + 0.75 * Double(words.count) / average))
            }
        }
        return scores.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }.prefix(limit).map(\.key)
    }

    private let queries = ["word0", "word1 word2", "word3 WORD7 word7 nothing", "word12 word30 word5 word0", "nothing", "", "a"]

    private func assertRanksLikeTheReference(_ index: KeywordIndex, _ documents: [Document], file: StaticString = #filePath, line: UInt = #line) {
        for query in queries {
            for limit in [1, 5, 1000] {
                for sources in [["chat"], ["mail", "notes"], ["chat", "mail", "notes"]] {
                    XCTAssertEqual(index.search(query: query, sources: sources, limit: limit),
                                   reference(query, documents.filter { sources.contains($0.source) }, limit: limit),
                                   "\(query) in \(sources)", file: file, line: line)
                }
                let scope = [reference("chat", "c1"), reference("mail", "c1"), reference("notes", "c4"), reference("notes", "unknown")]
                XCTAssertEqual(index.search(query: query, conversations: scope, limit: limit),
                               reference(query, documents.filter { scope.contains(reference($0.source, $0.conversation)) }, limit: limit),
                               "\(query) in conversations", file: file, line: line)
            }
        }
    }

    func test_rankingIsBM25OverTheScope() {
        let index = KeywordIndex()
        let documents = corpus()
        add(documents, to: index)
        XCTAssertEqual(index.documentCount, 300)
        assertRanksLikeTheReference(index, documents)
    }

    func test_aSearchNeverLeavesItsScope() {
        let index = KeywordIndex()
        add([
            Document(id: "a", source: "chat", conversation: "c1", text: "the invoice is paid"),
            Document(id: "b", source: "chat", conversation: "c2", text: "invoice invoice invoice"),
            Document(id: "c", source: "mail", conversation: "c1", text: "invoice for the same key in another source")
        ], to: index)
        XCTAssertEqual(index.search(query: "invoice", conversations: [reference("chat", "c1")], limit: 10), ["a"])
        XCTAssertEqual(index.search(query: "another", conversations: [reference("chat", "c1")], limit: 10), [])
        XCTAssertEqual(index.search(query: "invoice", sources: ["mail"], limit: 10), ["c"])
        XCTAssertEqual(index.search(query: "paid", sources: ["mail"], limit: 10), [])
        XCTAssertEqual(index.search(query: "invoice", sources: ["unknown"], limit: 10), [])
        XCTAssertEqual(index.search(query: "invoice", sources: [], limit: 10), [])
        XCTAssertEqual(index.search(query: "invoice", conversations: [], limit: 10), [])
        XCTAssertEqual(index.search(query: "invo", sources: ["mail"], limit: 10), [], "whole words only")
    }

    func test_equalScoresAreOrderedByRecordID() {
        let index = KeywordIndex()
        add(["d", "b", "e", "a", "c"].map { Document(id: $0, source: "chat", conversation: "c", text: "same words here") }, to: index)
        XCTAssertEqual(index.search(query: "words", sources: ["chat"], limit: 5), ["a", "b", "c", "d", "e"])
        XCTAssertEqual(index.search(query: "words", sources: ["chat"], limit: 2), ["a", "b"])
        XCTAssertEqual(index.search(query: "words", conversations: [reference("chat", "c")], limit: 2), ["a", "b"])
    }

    func test_upsertReplacesTheMessageEvenInAnotherConversation() {
        let index = KeywordIndex()
        add([Document(id: "a", source: "chat", conversation: "c1", text: "first version")], to: index)
        add([Document(id: "a", source: "chat", conversation: "c2", text: "second version")], to: index)
        XCTAssertEqual(index.documentCount, 1)
        XCTAssertEqual(index.search(query: "first", sources: ["chat"], limit: 5), [])
        XCTAssertEqual(index.search(query: "version", sources: ["chat"], limit: 5), ["a"])
        XCTAssertEqual(index.search(query: "version", conversations: [reference("chat", "c1")], limit: 5), [])
        XCTAssertEqual(index.search(query: "version", conversations: [reference("chat", "c2")], limit: 5), ["a"])
    }

    func test_removals() {
        let index = KeywordIndex()
        add([
            Document(id: "a", source: "chat", conversation: "c1", text: "shared word"),
            Document(id: "b", source: "chat", conversation: "c1", text: "shared word"),
            Document(id: "c", source: "mail", conversation: "c1", text: "shared word")
        ], to: index)
        index.remove(recordIDs: ["a", "never seen"])
        XCTAssertFalse(index.contains(recordID: "a"))
        XCTAssertEqual(index.search(query: "shared", sources: ["chat", "mail"], limit: 5), ["b", "c"])
        index.remove(source: "chat")
        index.remove(source: "unknown")
        XCTAssertEqual(index.search(query: "shared", sources: ["chat", "mail"], limit: 5), ["c"])
        index.markReady()
        index.removeAll()
        XCTAssertEqual(index.documentCount, 0)
        XCTAssertEqual(index.byteSize, 0)
        XCTAssertTrue(index.isReady, "an emptied store is still covered")
        add([Document(id: "a", source: "chat", conversation: "c1", text: "shared word")], to: index)
        XCTAssertEqual(index.search(query: "shared", sources: ["chat"], limit: 5), ["a"])
    }

    /// Removing and editing through several compactions leaves the ranking of an index that never
    /// held the removed messages, and gives memory back.
    func test_compactionKeepsResultsIdentical() {
        let index = KeywordIndex()
        var documents = corpus()
        add(documents, to: index)
        let full = index.byteSize
        for step in 0..<8 {
            let removed = documents.enumerated().filter { $0.offset % 5 == step % 5 }.map(\.element.id)
            index.remove(recordIDs: Set(removed))
            documents.removeAll { removed.contains($0.id) }
            let edited = documents.prefix(10).map {
                Document(id: $0.id, source: $0.source, conversation: $0.conversation, text: $0.text + " word\(step) edited")
            }
            add(edited, to: index)
            documents.replaceSubrange(0..<edited.count, with: edited)
            XCTAssertEqual(index.documentCount, documents.count)
            assertRanksLikeTheReference(index, documents)
        }
        index.remove(recordIDs: Set(documents.map(\.id)))
        XCTAssertEqual(index.documentCount, 0)
        XCTAssertLessThan(index.byteSize, full)
    }

    /// After a compaction the lists cost what they would had the removed messages never been there.
    func test_compactionGivesTheMemoryOfRemovedPostingsBack() {
        let words = (0..<50).map { "word\($0)" }.joined(separator: " ")
        let documents = (0..<2000).map { Document(id: "r\($0)", source: "chat", conversation: "c", text: words) }
        let index = KeywordIndex()
        add(documents, to: index)
        index.remove(recordIDs: Set(documents.dropFirst(500).map(\.id)))
        let fresh = KeywordIndex()
        add(Array(documents.prefix(500)), to: fresh)
        XCTAssertGreaterThan(index.postingByteSize, 0)
        XCTAssertLessThanOrEqual(index.postingByteSize, fresh.postingByteSize)
        index.remove(recordIDs: Set(documents.map(\.id)))
        XCTAssertEqual(index.postingByteSize, 0, "lists left empty cost nothing")
    }

    /// A message without a searchable word has no postings, but its removal must count all the same.
    func test_removedMessagesWithoutWordsAreCompactedToo() {
        let index = KeywordIndex()
        for _ in 0..<100_000 { index.upsert(recordID: "same", source: "chat", conversationKey: "c", text: "") }
        XCTAssertEqual(index.documentCount, 1)
        XCTAssertLessThan(index.byteSize, 10_000)
    }

    /// Counts and document distances past one packed byte (127) and two (16,383) are kept exactly.
    func test_largeCountsAndDistancesAreExact() {
        let index = KeywordIndex()
        let long = Document(id: "long", source: "chat", conversation: "c1", text: Array(repeating: "rare", count: 20_000).joined(separator: " "))
        let short = Document(id: "short", source: "chat", conversation: "c1", text: "rare " + Array(repeating: "other", count: 300).joined(separator: " "))
        add([short], to: index)
        for number in 0..<17_000 { index.upsert(recordID: "f\(number)", source: "mail", conversationKey: "m", text: "filler") }
        add([long], to: index)
        XCTAssertEqual(index.search(query: "rare", sources: ["chat"], limit: 5), reference("rare", [short, long], limit: 5))
        XCTAssertEqual(index.search(query: "other rare", sources: ["chat"], limit: 5), reference("other rare", [short, long], limit: 5))
        XCTAssertEqual(index.search(query: "filler", sources: ["mail"], limit: 20_000).count, 17_000)
    }
}
