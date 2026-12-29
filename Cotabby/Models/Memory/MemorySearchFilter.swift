import Foundation

/// File overview:
/// What a memory search may look at, said as data instead of as a closure over each entry.
///
/// Why its own type: `MemoryEngine` decides the scope (one conversation, the same people, the
/// answer sources) and an index applies it. With a closure the index had to ask about every entry
/// and each answer compared or built strings, a quarter of a million times per search. A declared
/// scope is resolved once per search to the index's own numbers, and an entry is then tested by
/// comparing integers. It is a value with no lifetime of its own, made for one search.

/// One conversation as the store and the indexes key it: its source and its HMAC conversation key
/// (`MemoryStore.conversationKey`), never the readable conversation id.
nonisolated struct MemoryConversationReference: Hashable, Sendable {
    let source: String
    let conversationKey: String
}

/// The only entries a search may return. A source or conversation an index has never seen matches
/// nothing, so a filter can never widen a search.
nonisolated enum MemorySearchFilter: Equatable, Sendable {
    /// Exactly these conversations (a suggestion's scope).
    case conversations([MemoryConversationReference])
    /// Every conversation of `sources`, plus `conversation` whatever its source, never the messages
    /// in `excludingRecordIDs` (an answer's scope: the question is not its own answer).
    case sources(Set<String>, plus: MemoryConversationReference? = nil, excludingRecordIDs: Set<String> = [])
}
