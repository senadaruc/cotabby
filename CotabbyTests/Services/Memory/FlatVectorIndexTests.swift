import Foundation
import XCTest
@testable import Cotabby

/// Pins the in-memory vector index on its own: which entries a filter lets through, that the
/// selection equals a full sort, and that every way of changing the contents leaves the remaining
/// passages with their own vectors.
final class FlatVectorIndexTests: XCTestCase {
    private func vector(
        _ passageID: String, record: String? = nil, source: String = "chat", conversation: String = "c1", _ values: [Float]
    ) -> MemoryStore.StoredVector {
        MemoryStore.StoredVector(passageID: passageID, recordID: record ?? passageID, source: source, conversationKey: conversation,
                                 timestamp: 0, vector: HalfPrecision.encode(values))
    }

    private func conversation(_ source: String, _ key: String) -> MemoryConversationReference {
        MemoryConversationReference(source: source, conversationKey: key)
    }

    /// Two chats and a mail thread; "same" is a conversation key both sources have.
    private func makeIndex() -> FlatVectorIndex {
        let index = FlatVectorIndex(dimensions: 0)
        index.upsert([
            vector("a", conversation: "same", [1, 0, 0, 0]), vector("b", conversation: "same", [0, 1, 0, 0]),
            vector("c", conversation: "c2", [0, 0, 1, 0]), vector("c#1", record: "c", conversation: "c2", [0, 0, 0.5, 0]),
            vector("m", source: "mail", conversation: "same", [0, 0, 0, 1]), vector("n", source: "mail", conversation: "t2", [0.5, 0, 0, 0])
        ])
        return index
    }

    private func found(_ index: FlatVectorIndex, _ filter: MemorySearchFilter) -> Set<String> {
        Set(index.search([1, 1, 1, 1], limit: 60, filter: filter).map(\.entry.passageID))
    }

    // MARK: - Filters

    func test_aConversationFilterReturnsOnlyItsConversations() {
        let index = makeIndex()
        XCTAssertEqual(found(index, .conversations([conversation("chat", "same")])), ["a", "b"], "not the mail thread with the same key")
        XCTAssertEqual(found(index, .conversations([conversation("chat", "c2"), conversation("mail", "t2")])), ["c", "c#1", "n"])
    }

    func test_aSourcesFilterTakesAnExtraConversationAndExclusions() {
        let index = makeIndex()
        XCTAssertEqual(found(index, .sources(["mail"])), ["m", "n"])
        XCTAssertEqual(found(index, .sources(["mail"], plus: conversation("chat", "c2"))), ["m", "n", "c", "c#1"])
        XCTAssertEqual(found(index, .sources([], plus: conversation("chat", "same"), excludingRecordIDs: ["a"])), ["b"])
        XCTAssertEqual(found(index, .sources(["chat", "mail"], excludingRecordIDs: ["c", "m", "unknown"])), ["a", "b", "n"],
                       "every passage of an excluded message")
    }

    func test_whatTheIndexHasNeverSeenMatchesNothing() {
        let index = makeIndex()
        XCTAssertTrue(found(index, .conversations([conversation("chat", "t2")])).isEmpty, "a key known only from another source")
        XCTAssertTrue(found(index, .conversations([])).isEmpty)
        XCTAssertTrue(found(index, .sources(["calendar"], plus: conversation("calendar", "same"))).isEmpty)
        XCTAssertTrue(found(index, .sources([])).isEmpty)
    }

    // MARK: - Changes

    func test_upsertReplacesAPassageInPlace() {
        let index = makeIndex()
        index.upsert([vector("b", conversation: "c2", [0, 0.25, 0, 0]), vector("wide", [1, 0, 0, 0, 0])])
        XCTAssertEqual(index.count, 6, "replaced, and a vector of another width ignored")
        XCTAssertEqual(found(index, .conversations([conversation("chat", "same")])), ["a"], "moved to its new conversation")
        let best = index.search([0, 1, 0, 0], limit: 1, filter: .sources(["chat"])).first
        XCTAssertEqual(best?.entry.passageID, "b")
        XCTAssertEqual(best?.score, 0.25)
    }

    func test_removalsLeaveTheOthersIntact() {
        let index = makeIndex()
        index.reserveCapacity(100)
        let all = MemorySearchFilter.sources(["chat", "mail"])
        index.remove(recordIDs: ["c", "unknown"])
        XCTAssertEqual(found(index, all), ["a", "b", "m", "n"])
        index.remove(source: "chat")
        XCTAssertEqual(found(index, all), ["m", "n"])
        XCTAssertEqual(index.search([0, 0, 0, 1], limit: 1, filter: all).first?.entry.passageID, "m")
        XCTAssertEqual(index.search([0, 0, 0, 1], limit: 1, filter: all).first?.score, 1)
        index.remove(source: "chat")
        XCTAssertEqual(index.count, 2)

        // A removed conversation and message can come back.
        index.upsert([vector("a", conversation: "same", [1, 0, 0, 0])])
        XCTAssertEqual(found(index, .conversations([conversation("chat", "same")])), ["a"])
        XCTAssertEqual(found(index, .sources(["chat"], excludingRecordIDs: ["a"])), [])

        index.removeAll()
        XCTAssertEqual(index.count, 0)
        XCTAssertEqual(index.byteSize, 0)
        XCTAssertTrue(found(index, all).isEmpty)
        index.upsert([vector("z", source: "mail", conversation: "t9", [0, 0, 1, 0])])
        XCTAssertEqual(found(index, .sources(["mail"])), ["z"])
        XCTAssertTrue(found(index, .sources(["chat"])).isEmpty, "numbers from before the reset mean nothing now")
    }

    // MARK: - Selection

    /// More rows than one scoring block, with values so coarse that many scores tie.
    func test_theSelectionEqualsAFullSortIncludingTies() {
        var random = SeededGenerator(state: 42)
        let vectors = (0..<(FlatVectorIndex.blockRows * 2 + 100)).map { number in
            vector("p\(number)", conversation: "c\(number % 3)", (0..<4).map { _ in Float(Int.random(in: -2...2, using: &random)) / 2 })
        }
        let index = FlatVectorIndex(dimensions: 0)
        index.upsert(vectors)
        let query: [Float] = [0.5, -1, 0.25, 1]
        let wanted = vectors.filter { $0.conversationKey != "c1" }
        // Halves and quarters are exact in both precisions, so equal here means equal there.
        let scored: [(id: String, score: Float)] = wanted.map { item in
            var score: Float = 0
            for (value, weight) in zip(HalfPrecision.decode(item.vector), query) { score += value * weight }
            return (id: item.passageID, score: score)
        }
        let sorted = scored.sorted { $0.score != $1.score ? $0.score > $1.score : $0.id < $1.id }
        XCTAssertEqual(sorted[0].score, sorted[1].score, "the data has ties at the top")
        let filter = MemorySearchFilter.conversations([conversation("chat", "c0"), conversation("chat", "c2")])
        for limit in [1, 7, 60, wanted.count + 5] {
            let result = index.search(query, limit: limit, filter: filter)
            XCTAssertEqual(result.map(\.entry.passageID), sorted.prefix(limit).map(\.id), "limit \(limit)")
            XCTAssertEqual(result.map(\.score), sorted.prefix(limit).map(\.score), "limit \(limit)")
        }

        // The same passages in other rows give the same order.
        let reordered = FlatVectorIndex(dimensions: 4)
        reordered.upsert(vectors.reversed())
        XCTAssertEqual(reordered.search(query, limit: 60, filter: filter).map(\.entry.passageID), sorted.prefix(60).map(\.id))
        XCTAssertTrue(index.search(query, limit: 0, filter: filter).isEmpty)
    }
}

/// SplitMix64: the same numbers on every run.
private struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        return value ^ (value >> 31)
    }
}
