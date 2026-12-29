import Foundation

/// File overview:
/// The in-memory keyword index conversation memory searches: which stored messages hold which words,
/// and how often, ranked with BM25.
///
/// Why only in memory: on disk an inverted index gives away what the encrypted messages hide. Even
/// with the words replaced by HMAC tags, anyone with the file could count how often each tag occurs
/// and see which messages share one, and natural language is recognizable from its word frequencies
/// alone. It was also most of the store's size. So the words are read back from the sealed messages
/// once per launch, and nothing about them is ever written.
///
/// Why its own type next to `FlatVectorIndex`: the two rank by different things and have different
/// lives. Vectors depend on the embedding model and on how passages are cut, and are rebuilt when
/// either changes; words depend only on the message. A message is therefore findable here as soon as
/// it is stored, long before its vectors exist.
///
/// Memory: a term is kept as a 64-bit hash, never as text, and its postings as packed bytes (see
/// `Postings`), about 3 bytes each plus what a term costs.
///
/// Ownership: one per `MemoryEngine`, for the engine's life. The engine fills it in the background
/// after start and edits it under its `writeLock` together with the store. The lock here is a leaf:
/// nothing is called while holding it, and text is split into words before taking it.
nonisolated final class KeywordIndex: @unchecked Sendable {
    /// Where one term occurs: for each message the distance to it from the previous one, then the
    /// term's count in it, both as variable-length integers (7 bits per byte, the high bit saying
    /// that more follow). Distances are small and counts are mostly 1, so a posting takes two to
    /// four bytes instead of eight. It works because documents are numbered in the order they are
    /// added and never reuse a number, so a list only ever grows at its end.
    ///
    /// A term in one message only (an id, a number, a typo: most of a large store's distinct terms)
    /// is kept in the struct itself, since a buffer for it would cost 48 bytes.
    private struct Postings {
        private var bytes: [UInt8] = []
        private var lastDocument: UInt32 = 0
        /// The count of the only posting, while there is just one and `bytes` is empty; else 0.
        private var onlyFrequency: UInt32 = 0

        var isEmpty: Bool { bytes.isEmpty && onlyFrequency == 0 }

        mutating func append(document: UInt32, frequency: UInt32) {
            if isEmpty {
                lastDocument = document
                onlyFrequency = frequency
                return
            }
            if onlyFrequency > 0 {
                write(lastDocument)
                write(onlyFrequency)
                onlyFrequency = 0
            }
            write(document - lastDocument)
            write(frequency)
            lastDocument = document
        }

        private mutating func write(_ value: UInt32) {
            var rest = value
            while rest >= 0x80 {
                bytes.append(UInt8(truncatingIfNeeded: rest) | 0x80)
                rest >>= 7
            }
            bytes.append(UInt8(truncatingIfNeeded: rest))
        }

        @inline(__always)
        func forEach(_ body: (_ document: UInt32, _ frequency: UInt32) -> Void) {
            if onlyFrequency > 0 { return body(lastDocument, onlyFrequency) }
            bytes.withUnsafeBufferPointer { buffer in
                var position = 0
                func read() -> UInt32 {
                    var value: UInt32 = 0
                    var shift: UInt32 = 0
                    while true {
                        let byte = buffer[position]
                        position += 1
                        value |= UInt32(byte & 0x7F) << shift
                        if byte < 0x80 { return value }
                        shift += 7
                    }
                }
                var document: UInt32 = 0
                while position < buffer.count {
                    document += read()
                    body(document, read())
                }
            }
        }

        /// The same postings under new document numbers (which keep their order), without the
        /// documents that have none.
        func renumbered(_ numbers: [UInt32]) -> Postings {
            var result = Postings()
            if !bytes.isEmpty { result.bytes.reserveCapacity(bytes.count) }
            forEach { document, frequency in
                let number = numbers[Int(document)]
                if number != KeywordIndex.noDocument { result.append(document: number, frequency: frequency) }
            }
            // What was reserved for postings that are gone (or fit in the struct now) is given back:
            // an array never shrinks by itself. The copy is as large as its contents.
            if result.bytes.capacity - result.bytes.count > 16 {
                result.bytes = result.bytes.withUnsafeBufferPointer { Array($0) }
            }
            return result
        }

        /// What the list costs on the heap: its buffer and that buffer's header.
        var heapBytes: Int { bytes.capacity == 0 ? 0 : bytes.capacity + 32 }
    }

    /// The group of a removed document, whose postings are still in the lists until `compactLocked`.
    private static let removedGroup: Int32 = -1
    private static let noDocument = UInt32.max

    private let lock = NSLock()
    private var ready = false

    /// Postings by term hash. Two different words sharing a hash would be searched as one. With the
    /// million distinct terms of a large store the odds that any two do are about 1 in 40 million
    /// (n² / 2⁶⁵), and that a given query word meets one of them about 1 in 10¹³; the worst outcome
    /// is one irrelevant message, still inside the search's scope.
    private var postings: [UInt64: Postings] = [:]
    private var postingHeapBytes = 0

    // The documents, by document number.
    private var recordIDs: [String] = []
    private var groups: [Int32] = []
    /// Length in terms, repeats included (BM25's document length).
    private var lengths: [Int32] = []
    /// How many postings each document has, to know how much of the lists its removal leaves dead.
    private var distinctTerms: [Int32] = []
    private var documentByRecord: [String: UInt32] = [:]
    private var livePostings = 0
    private var deadPostings = 0

    // Conversations numbered as they are first seen, as in `FlatVectorIndex`, with what BM25 needs
    // to know about a scope: added up per search, so no document is visited for it. A group keeps
    // its number until `removeAll`.
    private var groupNumbers: [MemoryConversationReference: Int32] = [:]
    private var sourceNumbers: [String: Int32] = [:]
    private var sourceOfGroup: [Int32] = []
    private var documentsInGroup: [Int] = []
    private var lengthOfGroup: [Int] = []

    /// Whether every stored message is in the index. False until the engine's first build is
    /// through; from then on the index follows every write, so it never goes back.
    var isReady: Bool { lock.withLock { ready } }

    func markReady() { lock.withLock { ready = true } }

    var documentCount: Int { lock.withLock { documentByRecord.count } }

    /// Approximate resident size, for the pane. From running totals and table capacities, so asking
    /// does not walk a million terms.
    var byteSize: Int {
        lock.lock()
        defer { lock.unlock() }
        // Swift's hash tables keep at least a quarter of their slots free.
        let termTable = postings.capacity * 4 / 3 * (MemoryLayout<UInt64>.stride + MemoryLayout<Postings>.stride)
        let recordTable = documentByRecord.capacity * 4 / 3 * (MemoryLayout<String>.stride + MemoryLayout<UInt32>.stride)
        let perDocument = MemoryLayout<String>.stride + 3 * MemoryLayout<Int32>.stride
        // A record id's and a conversation key's own storage: about 45 characters and a header.
        let strings = (documentByRecord.count + groupNumbers.count) * 80
        return postingHeapBytes + termTable + recordTable + recordIDs.capacity * perDocument + strings
    }

    /// The postings' part of `byteSize`. Internal for the tests of compaction.
    var postingByteSize: Int { lock.withLock { postingHeapBytes } }

    func contains(recordID: String) -> Bool { lock.withLock { documentByRecord[recordID] != nil } }

    // MARK: - Changing the contents

    /// Adds a message, replacing what the index holds for its record id.
    func upsert(recordID: String, source: String, conversationKey: String, text: String) {
        let terms = MemoryTerms.terms(text)
        var frequencies: [UInt64: UInt32] = [:]
        for term in terms { frequencies[Self.hash(term), default: 0] += 1 }

        lock.lock()
        defer { lock.unlock() }
        if let existing = documentByRecord[recordID] { removeLocked(existing) }
        let document = UInt32(groups.count)
        let group = groupNumberLocked(MemoryConversationReference(source: source, conversationKey: conversationKey))
        recordIDs.append(recordID)
        groups.append(group)
        lengths.append(Int32(terms.count))
        distinctTerms.append(Int32(frequencies.count))
        documentByRecord[recordID] = document
        documentsInGroup[Int(group)] += 1
        lengthOfGroup[Int(group)] += terms.count
        livePostings += frequencies.count
        for (term, frequency) in frequencies { appendLocked(term, document: document, frequency: frequency) }
        compactIfNeededLocked()
    }

    /// Removes the given messages; ids the index does not have are ignored.
    func remove(recordIDs: Set<String>) {
        lock.lock()
        defer { lock.unlock() }
        for recordID in recordIDs {
            if let document = documentByRecord[recordID] { removeLocked(document) }
        }
        compactIfNeededLocked()
    }

    /// Removes every message of one source.
    func remove(source: String) {
        lock.lock()
        defer { lock.unlock() }
        guard let number = sourceNumbers[source] else { return }
        for document in groups.indices where groups[document] != Self.removedGroup {
            if sourceOfGroup[Int(groups[document])] == number { removeLocked(UInt32(document)) }
        }
        compactIfNeededLocked()
    }

    /// Empties the index and gives its memory back. Whether it is ready does not change: a store
    /// emptied with it is still fully covered, and a build still running has not finished yet.
    func removeAll() {
        lock.lock()
        defer { lock.unlock() }
        postings = [:]
        postingHeapBytes = 0
        recordIDs = []
        groups = []
        lengths = []
        distinctTerms = []
        documentByRecord = [:]
        livePostings = 0
        deadPostings = 0
        groupNumbers = [:]
        sourceNumbers = [:]
        sourceOfGroup = []
        documentsInGroup = []
        lengthOfGroup = []
    }

    /// Hashed with Swift's `Hasher`, seeded at random per process: good enough because no hash
    /// outlives the index, and nobody can craft two words that collide.
    private static func hash(_ term: String) -> UInt64 {
        var hasher = Hasher()
        hasher.combine(term)
        return UInt64(bitPattern: Int64(hasher.finalize()))
    }

    private func appendLocked(_ term: UInt64, document: UInt32, frequency: UInt32) {
        // Changed inside the table: taking the list out and putting it back would copy it.
        func append(to list: inout Postings) -> Int {
            let before = list.heapBytes
            list.append(document: document, frequency: frequency)
            return list.heapBytes - before
        }
        postingHeapBytes += append(to: &postings[term, default: Postings()])
    }

    private func groupNumberLocked(_ conversation: MemoryConversationReference) -> Int32 {
        if let number = groupNumbers[conversation] { return number }
        let source: Int32
        if let known = sourceNumbers[conversation.source] {
            source = known
        } else {
            source = Int32(sourceNumbers.count)
            sourceNumbers[conversation.source] = source
        }
        let number = Int32(sourceOfGroup.count)
        groupNumbers[conversation] = number
        sourceOfGroup.append(source)
        documentsInGroup.append(0)
        lengthOfGroup.append(0)
        return number
    }

    /// Takes a document out of every search at once, and leaves its postings where they are: finding
    /// them would mean reading every list, for each removed message.
    private func removeLocked(_ document: UInt32) {
        let position = Int(document)
        let group = Int(groups[position])
        documentsInGroup[group] -= 1
        lengthOfGroup[group] -= Int(lengths[position])
        livePostings -= Int(distinctTerms[position])
        deadPostings += Int(distinctTerms[position])
        documentByRecord[recordIDs[position]] = nil
        recordIDs[position] = ""
        groups[position] = Self.removedGroup
    }

    /// Rewrites the lists once more than a quarter of their postings belong to removed documents, so
    /// the cost of reading them all is spread over the many removals that led to it. Or once more
    /// than a quarter of the documents are removed: those without a word leave no postings behind,
    /// only their own entries.
    ///
    /// The lock is held throughout, about 310 ms with 16 million postings, and a search waits for
    /// it. Acceptable because it is rare (at that size, tens of thousands of messages have to go
    /// first: a source forgotten, a long retention cut) and because searches run off the main
    /// thread. Compacting a copy instead would hold the index twice.
    private func compactIfNeededLocked() {
        let removedDocuments = groups.count - documentByRecord.count
        guard deadPostings > (livePostings + deadPostings) / 4 || removedDocuments > groups.count / 4 else { return }
        var numbers = [UInt32](repeating: Self.noDocument, count: groups.count)
        var kept = 0
        for document in groups.indices where groups[document] != Self.removedGroup {
            numbers[document] = UInt32(kept)
            documentByRecord[recordIDs[document]] = UInt32(kept)
            if kept != document {
                recordIDs[kept] = recordIDs[document]
                groups[kept] = groups[document]
                lengths[kept] = lengths[document]
                distinctTerms[kept] = distinctTerms[document]
            }
            kept += 1
        }
        let removed = groups.count - kept
        recordIDs.removeLast(removed)
        groups.removeLast(removed)
        lengths.removeLast(removed)
        distinctTerms.removeLast(removed)

        // List by list and in place, so only one of them is ever held twice.
        postingHeapBytes = 0
        var hasEmptyLists = false
        var position = postings.values.startIndex
        while position != postings.values.endIndex {
            let list = postings.values[position].renumbered(numbers)
            postings.values[position] = list
            postingHeapBytes += list.heapBytes
            if list.isEmpty { hasEmptyLists = true }
            postings.values.formIndex(after: &position)
        }
        if hasEmptyLists { postings = postings.filter { !$0.value.isEmpty } }
        deadPostings = 0
    }

    // MARK: - Searching

    /// The messages of the given conversations that share words with `query`, best first.
    func search(query: String, conversations: [MemoryConversationReference], limit: Int) -> [String] {
        search(query: query, limit: limit) {
            var isAllowed = [Bool](repeating: false, count: sourceOfGroup.count)
            for conversation in conversations {
                if let group = groupNumbers[conversation] { isAllowed[Int(group)] = true }
            }
            return isAllowed
        }
    }

    /// The messages of the given sources that share words with `query`, best first.
    func search(query: String, sources: [String], limit: Int) -> [String] {
        search(query: query, limit: limit) {
            let allowed = Set(sources.compactMap { sourceNumbers[$0] })
            return sourceOfGroup.map(allowed.contains)
        }
    }

    /// BM25 (k1 = 1.2, b = 0.75) over the documents whose group `allowedGroups` (asked with the lock
    /// held) admits. The number of documents, a term's document frequency and the average length are
    /// all the scope's own: a word rare in one chat is telling there however common it is elsewhere,
    /// and nothing about other conversations shows through the ranking. Whole words only. Equal
    /// scores are ordered by record id.
    private func search(query: String, limit: Int, allowedGroups: () -> [Bool]) -> [String] {
        // Sorted, so a score is always added up in the same order and equal matches stay equal.
        let terms = Set(MemoryTerms.terms(query)).sorted().map(Self.hash)
        guard !terms.isEmpty, limit > 0 else { return [] }
        lock.lock()
        defer { lock.unlock() }
        let isAllowed = allowedGroups()
        var documents = 0
        var totalLength = 0
        for group in isAllowed.indices where isAllowed[group] {
            documents += documentsInGroup[group]
            totalLength += lengthOfGroup[group]
        }
        guard documents > 0 else { return [] }
        let averageLength = max(Double(totalLength) / Double(documents), 1)

        let groups = groups
        var scores = [Double](repeating: 0, count: groups.count)
        var scored: [Int] = []
        var matches: [(document: Int, frequency: Double)] = []
        for term in terms {
            guard let list = postings[term] else { continue }
            matches.removeAll(keepingCapacity: true)
            list.forEach { document, frequency in
                let group = groups[Int(document)]
                if group != Self.removedGroup, isAllowed[Int(group)] { matches.append((Int(document), Double(frequency))) }
            }
            let df = Double(matches.count)
            let idf: Double = Foundation.log(1 + (Double(documents) - df + 0.5) / (df + 0.5))
            for (document, tf) in matches {
                if scores[document] == 0 { scored.append(document) }  // A match always scores above zero.
                let length = Double(lengths[document])
                scores[document] += idf * tf * 2.2 / (tf + 1.2 * (0.25 + 0.75 * length / averageLength))
            }
        }
        var best = BestRows<Double>(limit: limit)
        for document in scored {
            best.offer(row: document, score: scores[document]) { recordIDs[$0] < recordIDs[$1] }
        }
        return best.rows.map { recordIDs[$0.row] }
    }
}
