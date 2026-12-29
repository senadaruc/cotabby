import Accelerate
import Foundation

/// File overview:
/// The in-memory vector index conversation memory searches: every passage's embedding, held as
/// half-precision rows (`HalfPrecision`), scored exactly against a query with Accelerate.
///
/// Why an exact scan rather than an approximate graph (HNSW/USearch): memory searches are filtered
/// (one conversation, the same people, the enabled sources, never an excluded chat), and a scan
/// applies the filter first, so it can never come back short the way a post-filtered graph search
/// does. The filter is also what keeps it fast: a suggestion scores only its own conversations'
/// rows, and finding them among all the others is one integer test per row.
/// `VectorSearching` is the seam where an approximate index can come in if the corpus outgrows a
/// scan (around half a million passages).
///
/// Memory: half-precision rows (2 KB per passage for 1024 dimensions), converted to Float32 a block at a
/// time while scoring. Nothing is written to disk here; the sealed vectors live in `MemoryStore`.
///
/// Ownership: one per `MemoryEngine`, for the engine's life. The engine loads it once at start and
/// from then on edits it in place, under its `writeLock`, together with the store. The lock here is
/// a leaf: nothing is called while holding it.
nonisolated protocol VectorSearching: AnyObject, Sendable {
    var count: Int { get }
    func reserveCapacity(_ passages: Int)
    func upsert(_ vectors: [MemoryStore.StoredVector])
    func remove(recordIDs: Set<String>)
    func remove(source: String)
    func removeAll()
    func search(_ query: [Float], limit: Int, filter: MemorySearchFilter) -> [(entry: FlatVectorIndex.Entry, score: Float)]
}

nonisolated final class FlatVectorIndex: VectorSearching, @unchecked Sendable {
    /// One passage. Its source and conversation are only a group number: spelled out they would be
    /// two more strings per entry, and comparing them is what made filtering slow.
    struct Entry: Equatable, Sendable {
        let passageID: String
        let recordID: String
        let timestamp: Double
        /// The index's own number for `recordID`, so exclusions compare integers too.
        fileprivate let record: Int32
        /// The index's own number for the passage's (source, conversation).
        fileprivate let group: Int32
    }

    private let lock = NSLock()
    private var entries: [Entry] = []
    private var rows: [UInt16] = []
    private var rowByPassage: [String: Int] = [:]
    private var width: Int

    // Numbers handed out as strings are first seen. They mean nothing outside this object and are
    // never stored. A group keeps its number until `removeAll`, even when its last passage goes
    // (the conversation usually comes back); a record's goes with the record.
    private var groupNumbers: [MemoryConversationReference: Int32] = [:]
    private var sourceNumbers: [String: Int32] = [:]
    /// The source number of each group, by group number.
    private var sourceOfGroup: [Int32] = []
    private var recordNumbers: [String: Int32] = [:]
    private var nextRecordNumber: Int32 = 0

    /// Passages to make room for once the first vector says how wide a row is.
    private var pendingReservation = 0

    /// Rows converted and scored per step: bounds the Float32 scratch buffer to ~4 MB.
    static let blockRows = 1024

    init(dimensions: Int) {
        width = dimensions
    }

    /// The vectors' width; 0 until the first vector when created without one.
    var dimensions: Int {
        lock.lock()
        defer { lock.unlock() }
        return width
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return entries.count
    }

    var isEmpty: Bool {
        lock.lock()
        defer { lock.unlock() }
        return entries.isEmpty
    }

    /// Approximate resident size of the vectors, for the pane.
    var byteSize: Int {
        lock.lock()
        defer { lock.unlock() }
        return rows.count * MemoryLayout<UInt16>.size
    }

    // MARK: - Changing the contents

    /// Makes room for `passages` in all, so loading them allocates the row buffer once. Growing step
    /// by step would copy it at every doubling and briefly hold two of them.
    func reserveCapacity(_ passages: Int) {
        lock.lock()
        defer { lock.unlock() }
        pendingReservation = passages
        reserveLocked()
    }

    private func reserveLocked() {
        guard width > 0, pendingReservation > 0 else { return }
        // Room to spare for what is indexed after the load: an exactly full buffer would be copied
        // by the very next message. Memory never written to costs address space only.
        let passages = pendingReservation + max(pendingReservation / 8, Self.blockRows)
        pendingReservation = 0
        entries.reserveCapacity(passages)
        rowByPassage.reserveCapacity(passages)
        rows.reserveCapacity(passages * width)
    }

    /// Adds passages, replacing in place those it already has. A vector of another width is ignored.
    func upsert(_ vectors: [MemoryStore.StoredVector]) {
        lock.lock()
        defer { lock.unlock() }
        // An index created without a width takes it from the first vector it is given.
        if width == 0, let first = vectors.first {
            width = first.vector.count
            reserveLocked()
        }
        for vector in vectors where vector.vector.count == width && width > 0 {
            let entry = entryLocked(vector)
            if let row = rowByPassage[vector.passageID] {
                entries[row] = entry
                rows.replaceSubrange((row * width)..<((row + 1) * width), with: vector.vector)
            } else {
                rowByPassage[entry.passageID] = entries.count
                entries.append(entry)
                rows.append(contentsOf: vector.vector)
            }
        }
    }

    private func entryLocked(_ vector: MemoryStore.StoredVector) -> Entry {
        // A message's first passage has the message's id. Read from the store they are two equal
        // strings with their own storage; keeping one of them saves an allocation per message.
        let passageID = vector.passageID == vector.recordID ? vector.recordID : vector.passageID
        return Entry(
            passageID: passageID, recordID: vector.recordID, timestamp: vector.timestamp,
            record: recordNumberLocked(vector.recordID),
            group: groupNumberLocked(MemoryConversationReference(source: vector.source, conversationKey: vector.conversationKey))
        )
    }

    private func recordNumberLocked(_ recordID: String) -> Int32 {
        if let number = recordNumbers[recordID] { return number }
        let number = nextRecordNumber
        nextRecordNumber += 1
        recordNumbers[recordID] = number
        return number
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
        sourceOfGroup.append(source)
        groupNumbers[conversation] = number
        return number
    }

    /// Removes every passage of the given messages.
    func remove(recordIDs: Set<String>) {
        guard !recordIDs.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        // Many calls name messages that were never indexed (an edit before indexing got to it);
        // those cost no scan.
        let doomed = Set(recordIDs.compactMap { recordNumbers[$0] })
        guard !doomed.isEmpty else { return }
        removeLocked { doomed.contains($0.record) }
    }

    /// Removes every passage of one source.
    func remove(source: String) {
        lock.lock()
        defer { lock.unlock() }
        guard let number = sourceNumbers[source] else { return }
        removeLocked { sourceOfGroup[Int($0.group)] == number }
    }

    /// Empties the index and gives its memory back. The width stays: the model has not changed.
    func removeAll() {
        lock.lock()
        defer { lock.unlock() }
        entries = []
        rows = []
        rowByPassage = [:]
        groupNumbers = [:]
        sourceNumbers = [:]
        sourceOfGroup = []
        recordNumbers = [:]
        nextRecordNumber = 0
        pendingReservation = 0
    }

    /// Fills each removed row with the last one, so removal is O(1) per row and needs no second buffer.
    private func removeLocked(where isDoomed: (Entry) -> Bool) {
        let width = width
        var row = 0
        while row < entries.count {
            let entry = entries[row]
            guard isDoomed(entry) else {
                row += 1
                continue
            }
            let last = entries.count - 1
            rowByPassage[entry.passageID] = nil
            recordNumbers[entry.recordID] = nil
            if row != last {
                entries[row] = entries[last]
                rowByPassage[entries[row].passageID] = row
                // Copied in place through one buffer: passing a slice of `rows` to its own
                // `replaceSubrange` would copy the whole index on every removal.
                rows.withUnsafeMutableBufferPointer { buffer in
                    guard let base = buffer.baseAddress else { return }
                    (base + row * width).update(from: base + last * width, count: width)
                }
            }
            entries.removeLast()
            rows.removeLast(width)
        }
    }

    // MARK: - Searching

    /// The `limit` most similar passages among those `filter` allows, best first, equal scores by
    /// passage id (so the order does not depend on which rows a removal moved). Vectors are
    /// L2-normalized, so the dot product is the cosine similarity.
    func search(_ query: [Float], limit: Int, filter: MemorySearchFilter) -> [(entry: Entry, score: Float)] {
        lock.lock()
        defer { lock.unlock() }
        let dimensions = width
        guard limit > 0, query.count == dimensions, dimensions > 0, !entries.isEmpty else { return [] }

        let candidates = candidateRowsLocked(filter)
        guard !candidates.isEmpty else { return [] }
        let blockRows = min(Self.blockRows, candidates.count)
        var scores = [Float](repeating: 0, count: blockRows)
        var block = [Float](repeating: 0, count: blockRows * dimensions)
        var best = BestRows<Float>(limit: limit)

        rows.withUnsafeBufferPointer { rowBuffer in
            block.withUnsafeMutableBufferPointer { blockBuffer in
                query.withUnsafeBufferPointer { queryBuffer in
                    var start = 0
                    while start < candidates.count {
                        let end = min(start + blockRows, candidates.count)
                        // Gather and widen this block's rows to Float32.
                        for (offset, row) in candidates[start..<end].enumerated() {
                            var source = vImage_Buffer(
                                data: UnsafeMutableRawPointer(mutating: rowBuffer.baseAddress! + row * dimensions),
                                height: 1, width: vImagePixelCount(dimensions), rowBytes: dimensions * 2
                            )
                            var target = vImage_Buffer(
                                data: blockBuffer.baseAddress! + offset * dimensions,
                                height: 1, width: vImagePixelCount(dimensions), rowBytes: dimensions * 4
                            )
                            vImageConvert_Planar16FtoPlanarF(&source, &target, 0)
                        }
                        // scores[0..<(end - start)] = block · query
                        // (rows × dimensions) · (dimensions × 1) = (rows × 1)
                        scores.withUnsafeMutableBufferPointer { scoreBuffer in
                            vDSP_mmul(
                                blockBuffer.baseAddress!, 1, queryBuffer.baseAddress!, 1,
                                scoreBuffer.baseAddress!, 1,
                                vDSP_Length(end - start), 1, vDSP_Length(dimensions)
                            )
                        }
                        for offset in 0..<(end - start) {
                            best.offer(row: candidates[start + offset], score: scores[offset]) {
                                entries[$0].passageID < entries[$1].passageID
                            }
                        }
                        start = end
                    }
                }
            }
        }
        return best.rows.map { (entry: entries[$0.row], score: $0.score) }
    }

    /// The rows `filter` allows. Its strings are looked up once, here; every entry is then tested
    /// by its group number (and record number, when messages are excluded).
    private func candidateRowsLocked(_ filter: MemorySearchFilter) -> [Int] {
        var isAllowed = [Bool](repeating: false, count: sourceOfGroup.count)
        var excluded: Set<Int32> = []
        switch filter {
        case .conversations(let conversations):
            for conversation in conversations {
                if let group = groupNumbers[conversation] { isAllowed[Int(group)] = true }
            }
        case .sources(let sources, let conversation, let excludedRecordIDs):
            let allowedSources = Set(sources.compactMap { sourceNumbers[$0] })
            for (group, source) in sourceOfGroup.enumerated() where allowedSources.contains(source) { isAllowed[group] = true }
            if let conversation, let group = groupNumbers[conversation] { isAllowed[Int(group)] = true }
            excluded = Set(excludedRecordIDs.compactMap { recordNumbers[$0] })
        }
        guard isAllowed.contains(true) else { return [] }
        var candidates: [Int] = []
        // Through a buffer: only the two numbers are read, so no string of an entry is retained.
        entries.withUnsafeBufferPointer { buffer in
            for row in buffer.indices where isAllowed[Int(buffer[row].group)] {
                if excluded.isEmpty || !excluded.contains(buffer[row].record) { candidates.append(row) }
            }
        }
        return candidates
    }
}

/// The best `limit` rows offered so far, best first: what a search keeps instead of sorting every
/// score. A sorted array, because `limit` is small (at most 60) and nearly every row is turned away
/// by one comparison with the last place. Shared with `KeywordIndex`, whose scores are `Double`.
nonisolated struct BestRows<Score: BinaryFloatingPoint> {
    let limit: Int
    private(set) var rows: [(row: Int, score: Score)] = []

    init(limit: Int) {
        self.limit = limit
    }

    /// `precedes` orders two rows whose scores are equal.
    mutating func offer(row: Int, score: Score, precedes: (Int, Int) -> Bool) {
        // Not a number compares false with everything and would break the order.
        guard !score.isNaN else { return }
        func isBetter(than other: (row: Int, score: Score)) -> Bool {
            score != other.score ? score > other.score : precedes(row, other.row)
        }
        if rows.count >= limit {
            guard let last = rows.last, isBetter(than: last) else { return }
            rows.removeLast()
        }
        var position = rows.count
        while position > 0, isBetter(than: rows[position - 1]) { position -= 1 }
        rows.insert((row: row, score: score), at: position)
    }
}
