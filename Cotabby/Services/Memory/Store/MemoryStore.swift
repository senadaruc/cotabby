import CryptoKit
import Foundation

/// File overview:
/// Conversation memory's encrypted message store: every remembered message, the conversations and
/// people they belong to, each source's sync cursor, and each passage's embedding vector.
///
/// Why one SQLite file: messages, scope keys and vectors change together (an edited message must
/// lose its old vector, a forgotten source its conversations), and transactions keep them consistent.
/// Tables: `messages`, `conversations` and `participants` (the scope keys), `cursors`, `vectors`
/// (one per passage) and `sync_checks` (when each source was last read through without error, which
/// a cursor cannot say: it only moves when there was something new).
///
/// What is on disk: text, senders, subjects, titles, conversation ids, participants, cursors and
/// vectors are sealed with `MemoryVault` (AES-GCM); lookups use HMAC tags (`conv_key`, `title_tag`,
/// `participant_tag`, record ids). Sources and timestamps stay plain, so ordering and per-source
/// counts need no decryption. Nothing about the words of a message is stored, tagged or not: tags
/// repeat with the words, so they would show word frequencies and which messages share a word.
/// Keyword search runs on `KeywordIndex`, in memory only. The settings file next to the store
/// (`config.sealed`, never-remember lists included) is sealed with the same vault.
///
/// `messages.indexed` is where a message stands with background indexing: 0 pending, 1 indexed,
/// 2 set aside (it could not be indexed: `setAside`). "Pending" always means exactly 0.
///
/// Thread safety: one connection behind one lock. Callers keep work under the lock short; bulk
/// writes arrive in batches, so a search never waits behind a whole sync.
nonisolated final class MemoryStore: @unchecked Sendable {
    struct StoredMessage: Equatable, Sendable {
        let recordID: String
        let source: String
        let conversationID: String
        let conversationKey: String
        let sender: String
        let isFromMe: Bool
        let timestamp: Double
        let subject: String?
        let text: String
        /// The content tag the message had when read: indexing saves its vectors only if the stored
        /// message still has it (`saveIndexEntries`).
        var textTag: String = ""

        var searchableText: String { MemoryStore.searchableText(text, subject: subject) }
    }

    /// One passage's vector as stored: decrypted, with the keys a search filters on.
    struct StoredVector: Sendable {
        let passageID: String
        let recordID: String
        let source: String
        let conversationKey: String
        let timestamp: Double
        let vector: [UInt16]
    }

    /// `keywordSearch` decrypts at most this many of a scope's most recent messages per query.
    static let keywordCandidates = 5000

    let vault: MemoryVault
    private let database: MemoryDatabase
    private let lock = NSRecursiveLock()
    /// Called (under the store's lock) just before rows are removed, replaced or moved, so the
    /// engine can mark earlier search results stale before the change lands. Set once by the
    /// engine before the store is shared.
    var willRemove: (@Sendable () -> Void)?
    /// Called (under the store's lock) with how many rows `unindexedMessages` just set aside because
    /// they do not decrypt, for the engine's log. Set once, like `willRemove`.
    var didSetAsideUnreadable: (@Sendable (Int) -> Void)?
    /// Decrypted (conversation id, title) per (source, conv_key): small, and read on every search.
    private var conversationNames: [String: (id: String, title: String)] = [:]
    /// Whether rows may still carry an unkeyed record id from earlier builds (`legacyRecordID`):
    /// while they may, each upsert looks its record up under that id too and renames it in place.
    private var mayHoldLegacyRecordIDs = false
    /// What opening this store migrated, for the engine's log: the sources whose cursors were reset
    /// for a one-time re-read, and how many rows had legacy record ids then.
    private(set) var openingMigration = LegacyMigration(rereadSources: [], legacyRecords: 0)
    /// What was done about the keyword tables of earlier builds: when opening this store, for the
    /// engine's log, and by a later `reclaimSpace` (`holdsOldWordTags`).
    private(set) var keywordTableRemoval = KeywordTableRemoval.nothingToDo

    /// `availableCapacity` is a parameter so tests can fill the disk.
    init(path: URL, vault: MemoryVault, availableCapacity: (URL) -> Int64? = MemoryStore.availableCapacity) throws {
        self.vault = vault
        try FileManager.default.createDirectory(
            at: path.deletingLastPathComponent(), withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        database = try MemoryDatabase(path: path.path)
        try migratePlaintextSchema()
        try database.execute(Self.schema)
        try checkKey()
        try removeKeywordTablesOnce(availableCapacity: availableCapacity)
        try switchToNativeEngineOnce()
        try migrateLegacyRecordsOnce()
    }

    static let schema = """
    CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value BLOB NOT NULL);
    CREATE TABLE IF NOT EXISTS messages (
        record_id TEXT PRIMARY KEY,
        source TEXT NOT NULL,
        conv_key TEXT NOT NULL,
        sender BLOB NOT NULL,
        is_from_me INTEGER NOT NULL,
        timestamp REAL NOT NULL,
        subject BLOB,
        text BLOB NOT NULL,
        text_tag TEXT NOT NULL,
        indexed INTEGER NOT NULL DEFAULT 0
    );
    CREATE INDEX IF NOT EXISTS messages_conversation ON messages(source, conv_key, timestamp);
    CREATE INDEX IF NOT EXISTS messages_unindexed ON messages(source, indexed);
    -- Holds only the set-aside rows (normally none), so counting and retrying them reads no others.
    CREATE INDEX IF NOT EXISTS messages_set_aside ON messages(indexed) WHERE indexed = 2;
    CREATE TABLE IF NOT EXISTS conversations (
        source TEXT NOT NULL,
        conv_key TEXT NOT NULL,
        conversation_id BLOB NOT NULL,
        title BLOB NOT NULL,
        title_tag TEXT NOT NULL,
        last_timestamp REAL NOT NULL DEFAULT 0,
        PRIMARY KEY (source, conv_key)
    );
    CREATE INDEX IF NOT EXISTS conversations_title ON conversations(title_tag);
    CREATE TABLE IF NOT EXISTS participants (
        source TEXT NOT NULL,
        conv_key TEXT NOT NULL,
        participant_tag TEXT NOT NULL,
        participant BLOB NOT NULL,
        PRIMARY KEY (source, conv_key, participant_tag)
    );
    CREATE INDEX IF NOT EXISTS participants_tag ON participants(participant_tag);
    CREATE TABLE IF NOT EXISTS cursors (
        source TEXT PRIMARY KEY,
        cursor BLOB NOT NULL,
        updated_at REAL NOT NULL
    );
    CREATE TABLE IF NOT EXISTS sync_checks (
        source TEXT PRIMARY KEY,
        checked_at REAL NOT NULL
    );
    CREATE TABLE IF NOT EXISTS vectors (
        passage_id TEXT PRIMARY KEY,
        record_id TEXT NOT NULL,
        source TEXT NOT NULL,
        conv_key TEXT NOT NULL,
        timestamp REAL NOT NULL,
        model TEXT NOT NULL,
        vector BLOB NOT NULL
    );
    CREATE INDEX IF NOT EXISTS vectors_record ON vectors(record_id);
    -- Earlier builds kept own-address tags here for mail scope; nothing uses them now.
    DROP TABLE IF EXISTS own_addresses;
    """

    /// A store written before encryption (plaintext columns, no `conv_key`) cannot be upgraded in
    /// place; it is dropped and the next sync rebuilds it from the sources. VACUUM rewrites the file
    /// so the dropped plaintext pages do not linger. (Stores from the earlier Python service only;
    /// every encrypted store is left as it is.)
    private func migratePlaintextSchema() throws {
        let tables = Set(try database.rows("SELECT name FROM sqlite_master WHERE type = 'table'").compactMap { $0["name"]?.string })
        guard tables.contains("messages") else { return }
        let columns = Set(try database.rows("PRAGMA table_info(messages)").compactMap { $0["name"]?.string })
        guard !columns.contains("conv_key") else { return }
        for table in ["messages_fts", "messages", "conversations", "participants", "cursors"] {
            try database.execute("DROP TABLE IF EXISTS \(table)")
        }
        try database.execute("VACUUM")
        try database.execute("PRAGMA wal_checkpoint(TRUNCATE)")
    }

    /// The Python service marked messages `indexed` when LEANN had them; the native engine indexes
    /// into `vectors`, so the first open by it resets the marks once.
    private func switchToNativeEngineOnce() throws {
        guard try database.rows("SELECT value FROM meta WHERE key = 'engine'").isEmpty else { return }
        try database.transaction {
            try database.run("UPDATE messages SET indexed = 0")
            try database.run("INSERT INTO meta(key, value) VALUES ('engine', ?)", [.blob(Data("native-1".utf8))])
        }
    }

    /// What became of the keyword tables earlier builds kept.
    enum KeywordTableRemoval: Equatable, Sendable {
        case nothingToDo
        /// They are gone and their space was given back to the disk.
        case reclaimedSpace
        /// They are gone and overwritten, but the file is still as large as before; the next open
        /// tries again.
        case spaceNotReclaimed(reason: String)
        /// The tables are gone, but their bytes (a tag per word) are still in the file's free pages:
        /// neither the VACUUM nor overwriting them worked. The next open tries both again.
        case tagsRemain(reason: String, scrubFailure: String)
    }

    /// Whether tags of the messages' words, as earlier builds stored them, can still be read in the
    /// file (`KeywordTableRemoval.tagsRemain`).
    var holdsOldWordTags: Bool {
        lock.lock()
        defer { lock.unlock() }
        if case .tagsRemain = keywordTableRemoval { return true }
        return false
    }

    /// Whether opening the store at `path` starts with the one-time rewrite of its file
    /// (`removeKeywordTablesOnce`), which takes tens of seconds on a large one. Asked before opening,
    /// so the pane can say so; a wrong answer changes nothing but that text. Through a connection of
    /// SQLite's, never by reading the file: closing a file descriptor of ours would drop the locks
    /// another connection in this process holds on it.
    static func needsPreparation(at path: URL) -> Bool {
        guard FileManager.default.fileExists(atPath: path.path), let database = try? MemoryDatabase(path: path.path) else { return false }
        let tables = try? database.rows("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name IN ('terms', 'term_documents')")
        if tables?.isEmpty == false { return true }
        return (try? database.rows("SELECT 1 FROM meta WHERE key = 'vacuum_pending'"))?.isEmpty == false
    }

    /// Drops the keyword tables of earlier builds (`terms`: an HMAC tag per word per message;
    /// `term_documents`) and gives their space back, which was most of the file. Keywords live in
    /// memory now (`KeywordIndex`); nothing else in the store is touched.
    ///
    /// In steps, each safe to be interrupted. The drop, its mark (`keyword_index`) and the note
    /// that space is still to be reclaimed (`vacuum_pending`) are one transaction, so either all of
    /// it happened or none. The VACUUM cannot be part of a transaction and may fail, most likely for
    /// want of free disk; the note stays until one succeeds, and the store works meanwhile. For that
    /// time `finishKeywordTableRemoval` overwrites what the tables left.
    ///
    /// The tables are looked for even when the mark is there: an earlier build that opened this
    /// store since (the user went back to it) has created and filled them again.
    private func removeKeywordTablesOnce(availableCapacity: (URL) -> Int64?) throws {
        let tables = try database.rows("SELECT name FROM sqlite_master WHERE type = 'table' AND name IN ('terms', 'term_documents')")
        if try !tables.isEmpty || !hasMark("keyword_index") {
            // Secure deletion would write zeros over every page the tables leave, gigabytes of
            // them, just before the VACUUM below throws those pages away.
            try database.withoutSecureDelete {
                try database.transaction {
                    try database.run("DROP TABLE IF EXISTS terms")  // Its index goes with it.
                    try database.run("DROP TABLE IF EXISTS term_documents")
                    try setMark("keyword_index", "memory-1")
                    if !tables.isEmpty {
                        try setMark("vacuum_pending", "1")
                        try database.run("DELETE FROM meta WHERE key = 'scrubbed'")  // These pages are not.
                    }
                }
            }
        }
        guard try hasMark("vacuum_pending") else { return }
        // Only the VACUUM's own failure is tolerated; secure deletion not coming back on is not.
        let vacuum = try database.withoutSecureDelete {
            Result {
                try database.run("DROP TABLE IF EXISTS free_page_scrub")  // Or its zeros would be kept.
                try requireSpaceForVacuum(availableCapacity)
                try database.execute("VACUUM")
            }
        }
        try finishKeywordTableRemoval(after: vacuum)
    }

    /// Records how a VACUUM of a store with `vacuum_pending` went. When it was skipped or failed,
    /// overwrites the free pages, once (`scrubbed`): until then they still hold the old tags, which
    /// no later deletion would reach.
    private func finishKeywordTableRemoval(after vacuum: Result<Void, Error>) throws {
        // The rewritten pages are in the write-ahead log until this folds them into the database
        // file and cuts both to size; before that the old pages are still in the file. After a
        // failure too: a VACUUM that ran out of disk may have left a large log.
        let checkpoint = Result { try database.checkpoint() }
        do {
            try vacuum.get()
            try checkpoint.get()
            // If the marks stay, the next open does one VACUUM too many; no reason to fail this one.
            try? database.run("DELETE FROM meta WHERE key IN ('vacuum_pending', 'scrubbed')")
            keywordTableRemoval = .reclaimedSpace
        } catch {
            let reason = error.localizedDescription
            do {
                if try !hasMark("scrubbed") {
                    try database.scrubFreePages()
                    try setMark("scrubbed", "1")
                }
                keywordTableRemoval = .spaceNotReclaimed(reason: reason)
            } catch {
                keywordTableRemoval = .tagsRemain(reason: reason, scrubFailure: error.localizedDescription)
            }
            // The scrub turns secure deletion off for its drops, and its failures are tolerated
            // here. This one is not: throws if it cannot be turned on.
            try database.execute("PRAGMA secure_delete = ON")
        }
    }

    private func hasMark(_ key: String) throws -> Bool {
        !(try database.rows("SELECT 1 FROM meta WHERE key = ?", [.text(key)])).isEmpty
    }

    private func setMark(_ key: String, _ value: String) throws {
        try database.run("INSERT OR REPLACE INTO meta(key, value) VALUES (?, ?)", [.text(key), .blob(Data(value.utf8))])
    }

    /// Throws when the disk lacks room for a VACUUM, rather than let it fill the disk to find out,
    /// at every launch. It writes the kept pages twice before the file shrinks: to a temporary
    /// database, then to the write-ahead log. When the room is not known, the VACUUM is tried.
    private func requireSpaceForVacuum(_ availableCapacity: (URL) -> Int64?) throws {
        let needed = try (database.pragma("page_count") - database.pragma("freelist_count")) * database.pragma("page_size") * 2
        guard let available = availableCapacity(URL(fileURLWithPath: database.path).deletingLastPathComponent()),
              available < needed else { return }
        throw MemoryDatabase.DatabaseError(message: "it needs \(needed / 1_000_000) MB of free disk space and "
            + "\(available / 1_000_000) MB are available")
    }

    /// The bytes free for the user's files on a folder's volume, nil when it cannot say (some
    /// volumes answer 0).
    static func availableCapacity(at folder: URL) -> Int64? {
        let values = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        guard let available = values?.volumeAvailableCapacityForImportantUsage, available > 0 else { return nil }
        return available
    }

    private func checkKey() throws {
        if let row = try database.rows("SELECT value FROM meta WHERE key = 'key_check'").first, let value = row["value"]?.data {
            try vault.verify(value)
            return
        }
        try database.run("INSERT INTO meta(key, value) VALUES ('key_check', ?)", [.blob(try vault.checkValue())])
        try database.run("INSERT OR REPLACE INTO meta(key, value) VALUES ('schema', ?)", [.blob(Data("2".utf8))])
    }

    // MARK: - Keys

    func conversationKey(source: String, conversationID: String) -> String {
        vault.tag("conv\u{1f}\(source)\u{1f}\(conversationID)")
    }

    func titleTag(_ title: String) -> String {
        vault.tag("title\u{1f}\(ConversationTitleKey.key(title))")
    }

    func participantTag(_ participant: String) -> String {
        vault.tag("person\u{1f}\(ParticipantNormalizer.normalize(participant))")
    }

    /// A record's stable id across syncs, derived from the source's own message id, so re-reading a
    /// source replaces rows instead of duplicating them. Keyed (an HMAC tag, not a plain hash), so
    /// someone holding the file cannot test whether a known Message-ID or file path is remembered.
    func recordID(source: String, sourceMessageID: String) -> String {
        "\(source):" + vault.tag("record\u{1f}\(source)\u{1f}\(sourceMessageID)")
    }

    // MARK: - Legacy record ids

    /// What `init` migrated (see `migrateLegacyRecordsOnce`).
    struct LegacyMigration: Equatable, Sendable {
        let rereadSources: [String]
        let legacyRecords: Int
    }

    /// The sources read again once after the record ids became keyed. Their conversations changed
    /// too: mail threads split by audience (`MailAudience`), New Outlook's by topic and sender,
    /// WhatsApp groups gained their marker, Teams finds each profile's own user. A re-read moves
    /// every message to where it now belongs. The cloud drives are left out: reading them again
    /// downloads every online-only file, and their conversations (the files) did not change; their
    /// rows are renamed whenever a file is read again.
    static let legacyRereadSources = ["apple_mail", "outlook", "whatsapp", "teams", "calendar", "documents"]

    /// A record id as earlier builds derived it: the first 20 hex digits of an unkeyed SHA-1 of the
    /// source and its message id (`source:` + 20 digits; keyed ids have 32).
    static func legacyRecordID(source: String, sourceMessageID: String) -> String {
        let digest = Insecure.SHA1.hash(data: Data("\(source)\u{1f}\(sourceMessageID)".utf8))
        return "\(source):" + digest.map { String(format: "%02x", $0) }.joined().prefix(20)
    }

    /// Once per store: when rows still carry legacy record ids, resets the cursors of
    /// `legacyRereadSources` that have any, so their next sync reads them from the start. Nothing is
    /// deleted: each re-read message is matched to its old row by `legacyRecordID` and renamed in
    /// place (its vectors kept unless the message moved or changed), so no duplicate is made
    /// and what a source no longer has (Teams' older months) stays.
    private func migrateLegacyRecordsOnce() throws {
        let legacy = try legacyRecordCounts()
        mayHoldLegacyRecordIDs = !legacy.isEmpty
        guard try database.rows("SELECT value FROM meta WHERE key = 'record_ids'").isEmpty else {
            openingMigration = LegacyMigration(rereadSources: [], legacyRecords: legacy.values.reduce(0, +))
            return
        }
        let reread = Self.legacyRereadSources.filter { legacy[$0] != nil }
        try database.transaction {
            for source in reread {
                try database.run("DELETE FROM cursors WHERE source = ?", [.text(source)])
            }
            try database.run("INSERT INTO meta(key, value) VALUES ('record_ids', ?)", [.blob(Data("keyed-1".utf8))])
        }
        openingMigration = LegacyMigration(rereadSources: reread, legacyRecords: legacy.values.reduce(0, +))
    }

    /// Rows per source whose record id has the legacy shape.
    private func legacyRecordCounts() throws -> [String: Int] {
        var counts: [String: Int] = [:]
        for row in try database.rows(
            "SELECT source, COUNT(*) AS n FROM messages WHERE length(record_id) = length(source) + 21 GROUP BY source"
        ) {
            if let source = row["source"]?.string, let count = row["n"]?.int, count > 0 { counts[source] = Int(count) }
        }
        return counts
    }

    /// Before `recordID` is looked up: when the message is stored under its legacy id, renames that
    /// row (and its vectors) to `recordID`. When both exist, the legacy row is a duplicate and
    /// goes. Returns what changed, for the in-memory indexes.
    private func adoptLegacyRow(
        source: String, sourceMessageID: String, as recordID: String
    ) throws -> (adopted: Bool, legacyID: String?) {
        let legacyID = Self.legacyRecordID(source: source, sourceMessageID: sourceMessageID)
        guard legacyID != recordID,
              !(try database.rows("SELECT 1 FROM messages WHERE record_id = ?", [.text(legacyID)])).isEmpty else {
            return (false, nil)
        }
        willRemove?()
        if !(try database.rows("SELECT 1 FROM messages WHERE record_id = ?", [.text(recordID)])).isEmpty {
            try database.run("DELETE FROM messages WHERE record_id = ?", [.text(legacyID)])
            try removeVectors(recordIDs: [legacyID])
            return (false, legacyID)
        }
        try database.run("UPDATE messages SET record_id = ? WHERE record_id = ?", [.text(recordID), .text(legacyID)])
        // A passage id is the record id, then "#n" for every passage after the first.
        try database.run(
            "UPDATE vectors SET record_id = ?1, passage_id = ?1 || substr(passage_id, length(?2) + 1) WHERE record_id = ?2",
            [.text(recordID), .text(legacyID)]
        )
        return (true, legacyID)
    }

    // MARK: - Writing

    struct UpsertResult: Equatable, Sendable {
        /// Messages inserted or changed: their words go into the keyword index.
        let changedRecordIDs: [String]
        /// Those of them that existed before: their vectors are gone and must leave the index too.
        let replacedRecordIDs: [String]
        /// Legacy record ids renamed or dropped in this upsert: they leave both indexes.
        var legacyRecordIDs: [String] = []
        /// The ids those rows now have, whose stored vectors (if still current) join the index.
        var adoptedRecordIDs: [String] = []

        /// How many messages were inserted or changed.
        var changed: Int { changedRecordIDs.count }
    }

    /// Inserts or replaces records (already scrubbed) and their conversations. A changed message
    /// loses its vectors until it is indexed again.
    @discardableResult
    func upsert(source: String, records: [MemoryIngestRecord]) throws -> UpsertResult {
        lock.lock()
        defer { lock.unlock() }
        return try database.transaction {
            var changed: [String] = []
            var replaced: [String] = []
            var legacyIDs: [String] = []
            var adopted: [String] = []
            var leftConversations = Set<String>()
            for record in records {
                let recordID = self.recordID(source: source, sourceMessageID: record.sourceMessageID)
                if mayHoldLegacyRecordIDs {
                    let legacy = try adoptLegacyRow(source: source, sourceMessageID: record.sourceMessageID, as: recordID)
                    if let legacyID = legacy.legacyID { legacyIDs.append(legacyID) }
                    if legacy.adopted { adopted.append(recordID) }
                }
                let convKey = conversationKey(source: source, conversationID: record.conversationID)
                // Unchanged messages are recognized by a tag of their content, since sealed bytes
                // differ on every write (random nonce).
                let textTag = vault.tag("msg\u{1f}\(record.sender)\u{1f}\(record.subject ?? "")\u{1f}\(record.text)")
                let existing = try database.rows(
                    "SELECT text_tag, conv_key, is_from_me FROM messages WHERE record_id = ?", [.text(recordID)]
                ).first
                // A later read can also correct where a message belongs (its mail audience) or who
                // wrote it; either is a change, and the message moves with its vectors redone.
                let moved = existing.map { $0["conv_key"]?.string != convKey } ?? false
                let owner = existing.map { ($0["is_from_me"]?.int ?? 0) != (record.isFromMe ? 1 : 0) } ?? false
                if existing?["text_tag"]?.string != textTag || moved || owner {
                    if existing != nil { willRemove?() }
                    if moved, let old = existing?["conv_key"]?.string { leftConversations.insert(old) }
                    try database.run(
                        """
                        INSERT INTO messages(record_id, source, conv_key, sender, is_from_me, timestamp, subject, text, text_tag, indexed)
                        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, 0)
                        ON CONFLICT(record_id) DO UPDATE SET
                          conv_key = excluded.conv_key, is_from_me = excluded.is_from_me,
                          sender = excluded.sender, subject = excluded.subject, text = excluded.text,
                          text_tag = excluded.text_tag, timestamp = excluded.timestamp, indexed = 0
                        """,
                        [
                            .text(recordID), .text(source), .text(convKey), .blob(try vault.seal(record.sender)),
                            .integer(record.isFromMe ? 1 : 0), .real(record.timestamp.timeIntervalSince1970),
                            try record.subject.map { .blob(try vault.seal($0)) } ?? .null,
                            .blob(try vault.seal(record.text)), .text(textTag)
                        ]
                    )
                    if existing != nil {
                        try removeVectors(recordIDs: [recordID])
                        replaced.append(recordID)
                    }
                    changed.append(recordID)
                }
                try upsertConversation(source: source, record: record, conversationKey: convKey)
            }
            // A legacy duplicate dropped above may have been its conversation's last message.
            if adopted.count < legacyIDs.count { try deleteEmptyConversations() }
            // A conversation every message moved out of is gone: left behind it would still match
            // its title (making the title ambiguous) and its people.
            for key in leftConversations {
                let remaining = try database.rows(
                    "SELECT 1 FROM messages WHERE source = ? AND conv_key = ? LIMIT 1", [.text(source), .text(key)]
                )
                guard remaining.isEmpty else { continue }
                for table in ["conversations", "participants"] {
                    try database.run("DELETE FROM \(table) WHERE source = ? AND conv_key = ?", [.text(source), .text(key)])
                }
                conversationNames[source + "\u{1f}" + key] = nil
            }
            return UpsertResult(changedRecordIDs: changed, replacedRecordIDs: replaced, legacyRecordIDs: legacyIDs,
                                adoptedRecordIDs: adopted)
        }
    }

    /// Every message must be indexed again (the passage settings changed): drops all vectors.
    func resetIndex() throws {
        lock.lock()
        defer { lock.unlock() }
        try database.transaction {
            try database.run("DELETE FROM vectors")
            try database.run("UPDATE messages SET indexed = 0")
        }
    }

    private func upsertConversation(source: String, record: MemoryIngestRecord, conversationKey convKey: String) throws {
        let timestamp = record.timestamp.timeIntervalSince1970
        let title = record.conversationTitle
        if let current = try database.rows(
            "SELECT title, last_timestamp FROM conversations WHERE source = ? AND conv_key = ?", [.text(source), .text(convKey)]
        ).first {
            if !title.isEmpty, let sealed = current["title"]?.data, (try? vault.open(sealed)) != title {
                try database.run(
                    "UPDATE conversations SET title = ?, title_tag = ? WHERE source = ? AND conv_key = ?",
                    [.blob(try vault.seal(title)), .text(titleTag(title)), .text(source), .text(convKey)]
                )
                conversationNames[source + "\u{1f}" + convKey] = nil
            }
            if timestamp > (current["last_timestamp"]?.double ?? 0) {
                try database.run(
                    "UPDATE conversations SET last_timestamp = ? WHERE source = ? AND conv_key = ?",
                    [.real(timestamp), .text(source), .text(convKey)]
                )
            }
        } else {
            try database.run(
                "INSERT INTO conversations(source, conv_key, conversation_id, title, title_tag, last_timestamp) VALUES (?, ?, ?, ?, ?, ?)",
                [.text(source), .text(convKey), .blob(try vault.seal(record.conversationID)), .blob(try vault.seal(title)),
                 .text(titleTag(title)), .real(timestamp)]
            )
        }
        // The other people in the conversation: its listed participants plus whoever sent a message
        // that is not the user's own. The user is never a participant of their own conversations,
        // or the audience rule would match every chat.
        // Mail (a record with a subject) lists its people by address; its sender's display name is
        // the sender's to choose and never becomes an identity.
        var people = Set(record.participants)
        if !record.isFromMe, !record.sender.isEmpty, record.subject == nil { people.insert(record.sender) }
        for person in people {
            let normalized = ParticipantNormalizer.normalize(person)
            guard !normalized.isEmpty else { continue }
            try database.run(
                "INSERT OR IGNORE INTO participants(source, conv_key, participant_tag, participant) VALUES (?, ?, ?, ?)",
                [.text(source), .text(convKey), .text(participantTag(normalized)), .blob(try vault.seal(normalized))]
            )
        }
    }

    private func removeVectors(recordIDs: [String]) throws {
        for recordID in recordIDs {
            try database.run("DELETE FROM vectors WHERE record_id = ?", [.text(recordID)])
        }
    }

    /// Stores each message's passage vectors and marks it indexed, in one transaction: a message is
    /// searchable by meaning with all its passages or not at all. A message deleted, edited or moved
    /// since it was read for embedding is skipped (its vectors would describe the old text, and it
    /// stays pending). Returns the record ids saved.
    @discardableResult
    func saveIndexEntries(
        _ entries: [(message: StoredMessage, passages: [(passageID: String, vector: [UInt16])])], model: String
    ) throws -> Set<String> {
        lock.lock()
        defer { lock.unlock() }
        return try database.transaction {
            var saved = Set<String>()
            for entry in entries {
                let message = entry.message
                guard let current = try database.rows(
                    "SELECT text_tag, conv_key FROM messages WHERE record_id = ?", [.text(message.recordID)]
                ).first, current["text_tag"]?.string == message.textTag,
                    current["conv_key"]?.string == message.conversationKey else { continue }
                try removeVectors(recordIDs: [message.recordID])
                for passage in entry.passages {
                    let bytes = passage.vector.withUnsafeBufferPointer { Data(buffer: $0) }
                    try database.run(
                        "INSERT OR REPLACE INTO vectors(passage_id, record_id, source, conv_key, timestamp, model, vector) "
                            + "VALUES (?, ?, ?, ?, ?, ?, ?)",
                        [.text(passage.passageID), .text(message.recordID), .text(message.source), .text(message.conversationKey),
                         .real(message.timestamp), .text(model), .blob(try vault.sealData(bytes))]
                    )
                }
                try database.run("UPDATE messages SET indexed = 1 WHERE record_id = ?", [.text(message.recordID)])
                saved.insert(message.recordID)
            }
            return saved
        }
    }

    /// Drops every vector not made by `model` (the embedding model changed) and marks their
    /// messages for indexing again. Returns how many vectors were dropped. When any were, messages
    /// the old model could not index are pending again too: the new one may manage them.
    @discardableResult
    func invalidateVectors(notMadeBy model: String) throws -> Int {
        lock.lock()
        defer { lock.unlock() }
        return try database.transaction {
            try database.run(
                "UPDATE messages SET indexed = 0 WHERE record_id IN (SELECT DISTINCT record_id FROM vectors WHERE model != ?)",
                [.text(model)]
            )
            let dropped = try database.run("DELETE FROM vectors WHERE model != ?", [.text(model)])
            if dropped > 0 { try database.run("UPDATE messages SET indexed = 0 WHERE indexed = 2") }
            return dropped
        }
    }

    /// Marks pending messages as impossible to index, so the indexing loop stops reading them and
    /// reaches the older ones behind them. They stay stored and findable by their words. A changed
    /// message, a new model, a rebuilt index or `retrySetAside` makes them pending again.
    ///
    /// `textTags` (record id to the content tag the message had when it was read) leaves out a
    /// message edited since: what failed was its old text. Returns how many were marked.
    @discardableResult
    func setAside(recordIDs: [String], textTags: [String: String] = [:]) throws -> Int {
        guard !recordIDs.isEmpty else { return 0 }
        lock.lock()
        defer { lock.unlock() }
        return try database.transaction {
            var marked = 0
            for recordID in recordIDs {
                if let tag = textTags[recordID] {
                    marked += try database.run("UPDATE messages SET indexed = 2 WHERE record_id = ? AND indexed = 0 AND text_tag = ?",
                                               [.text(recordID), .text(tag)])
                } else {
                    marked += try database.run("UPDATE messages SET indexed = 2 WHERE record_id = ? AND indexed = 0", [.text(recordID)])
                }
            }
            return marked
        }
    }

    /// Makes every set-aside message pending again. Returns how many there were.
    @discardableResult
    func retrySetAside() throws -> Int {
        lock.lock()
        defer { lock.unlock() }
        return try database.run("UPDATE messages SET indexed = 0 WHERE indexed = 2")
    }

    func deleteSource(_ source: String) throws {
        lock.lock()
        defer { lock.unlock() }
        willRemove?()
        try database.transaction {
            for table in ["messages", "conversations", "participants", "cursors", "sync_checks", "vectors"] {
                try database.run("DELETE FROM \(table) WHERE source = ?", [.text(source)])
            }
        }
        conversationNames.removeAll()
    }

    /// Deletes excluded and expired messages with their vectors. Returns the deleted record ids, for
    /// the in-memory indexes.
    @discardableResult
    func purge(
        excludedConversations: [String], excludedParticipants: [String], olderThan: Double?, keepingAllOf retained: Set<String> = []
    ) throws -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return try database.transaction {
            var doomed: [[String: MemoryDatabase.Value]] = []
            let wanted = Set(excludedConversations)
            if !wanted.isEmpty {
                for row in try database.rows("SELECT source, conv_key, conversation_id FROM conversations") {
                    if let sealed = row["conversation_id"]?.data, let id = try? vault.open(sealed), wanted.contains(id) {
                        doomed += try database.rows("SELECT record_id FROM messages WHERE source = ? AND conv_key = ?",
                                                    [row["source"] ?? .null, row["conv_key"] ?? .null])
                    }
                }
            }
            for person in excludedParticipants {
                let conversations = try database.rows(
                    "SELECT source, conv_key FROM participants WHERE participant_tag = ?", [.text(participantTag(person))]
                )
                for row in conversations {
                    doomed += try database.rows("SELECT record_id FROM messages WHERE source = ? AND conv_key = ?",
                                                [row["source"] ?? .null, row["conv_key"] ?? .null])
                }
            }
            if let olderThan {
                // Retention is about messages; `retained` sources (documents) are kept whatever their age.
                let exempt = retained.sorted().map { "'" + $0.replacingOccurrences(of: "'", with: "''") + "'" }.joined(separator: ",")
                doomed += try database.rows(
                    "SELECT record_id FROM messages WHERE timestamp < ? AND source NOT IN (\(exempt))", [.real(olderThan)]
                )
            }
            let ids = Set(doomed.compactMap { $0["record_id"]?.string })
            if !ids.isEmpty { willRemove?() }
            for id in ids {
                try database.run("DELETE FROM messages WHERE record_id = ?", [.text(id)])
            }
            try removeVectors(recordIDs: Array(ids))
            // An excluded conversation or person leaves nothing behind: no sealed title or name,
            // no title or participant tag that would still match.
            if !ids.isEmpty { try deleteEmptyConversations() }
            return Array(ids)
        }
    }

    /// Deletes the conversations (and their people) that no message is left in.
    private func deleteEmptyConversations() throws {
        for table in ["conversations", "participants"] {
            try database.run(
                "DELETE FROM \(table) WHERE NOT EXISTS "
                    + "(SELECT 1 FROM messages m WHERE m.source = \(table).source AND m.conv_key = \(table).conv_key)"
            )
        }
        conversationNames.removeAll()
    }

    /// For conversations read whole again (`MemoryReadPage.completeConversations`), deletes the
    /// records they no longer have: the sections past the end of a shortened document. Returns the
    /// deleted record ids, for the in-memory indexes.
    func removeRecords(source: String, inConversations conversationIDs: Set<String>, notIn kept: Set<String>) throws -> [String] {
        guard !conversationIDs.isEmpty else { return [] }
        lock.lock()
        defer { lock.unlock() }
        return try database.transaction {
            var doomed: [String] = []
            for conversationID in conversationIDs {
                let rows = try database.rows("SELECT record_id FROM messages WHERE source = ? AND conv_key = ?",
                                             [.text(source), .text(conversationKey(source: source, conversationID: conversationID))])
                doomed += rows.compactMap { $0["record_id"]?.string }.filter { !kept.contains($0) }
            }
            if !doomed.isEmpty { willRemove?() }
            for id in doomed { try database.run("DELETE FROM messages WHERE record_id = ?", [.text(id)]) }
            try removeVectors(recordIDs: doomed)
            if !doomed.isEmpty { try deleteEmptyConversations() }
            return doomed
        }
    }

    /// Deletes every conversation of `source` that is not in `live` (documents deleted from their
    /// drive), with its messages, people and vectors. Returns the deleted record ids.
    func removeConversations(source: String, notIn live: Set<String>) throws -> [String] {
        lock.lock()
        defer { lock.unlock() }
        let liveKeys = Set(live.map { conversationKey(source: source, conversationID: $0) })
        let removed: [String] = try database.transaction {
            let gone = try database.rows("SELECT conv_key FROM conversations WHERE source = ?", [.text(source)])
                .compactMap { $0["conv_key"]?.string }.filter { !liveKeys.contains($0) }
            var doomed: [String] = []
            if !gone.isEmpty { willRemove?() }
            for key in gone {
                doomed += try database.rows("SELECT record_id FROM messages WHERE source = ? AND conv_key = ?", [.text(source), .text(key)])
                    .compactMap { $0["record_id"]?.string }
                for table in ["messages", "conversations", "participants"] {
                    try database.run("DELETE FROM \(table) WHERE source = ? AND conv_key = ?", [.text(source), .text(key)])
                }
            }
            try removeVectors(recordIDs: doomed)
            return doomed
        }
        if !removed.isEmpty { conversationNames.removeAll() }
        return removed
    }

    /// Deletes every message, vector, cursor and conversation. Their bytes are zeroed as they go
    /// (`secure_delete`); the file keeps its size until `reclaimSpace`. What is not zeroed here is
    /// what earlier builds' keyword tables left in free pages: opening the store removed or
    /// overwrote that, or `holdsOldWordTags` says it could not and `reclaimSpace` tries again. Two
    /// calls, because the second can fail after the first has already taken effect, and what is in
    /// memory must follow the first.
    func deleteEverything() throws {
        lock.lock()
        defer { lock.unlock() }
        willRemove?()
        try database.transaction {
            for table in ["messages", "conversations", "participants", "cursors", "sync_checks", "vectors"] {
                try database.run("DELETE FROM \(table)")
            }
        }
        conversationNames.removeAll()
    }

    /// Rewrites the file without its free pages. That also finishes a keyword table removal that
    /// opening could not, or at least tries its scrub again.
    func reclaimSpace() throws {
        lock.lock()
        defer { lock.unlock() }
        let vacuum = Result { try database.execute("VACUUM") }
        if (try? hasMark("vacuum_pending")) == true { try finishKeywordTableRemoval(after: vacuum) }
        try vacuum.get()
    }

    func setCursor(_ cursor: String, source: String) throws {
        lock.lock()
        defer { lock.unlock() }
        try database.run(
            "INSERT INTO cursors(source, cursor, updated_at) VALUES (?, ?, ?) "
                + "ON CONFLICT(source) DO UPDATE SET cursor = excluded.cursor, updated_at = excluded.updated_at",
            [.text(source), .blob(try vault.seal(cursor)), .real(Date().timeIntervalSince1970)]
        )
    }

    /// Records that a sync of `source` completed without error at `date`, new messages or not.
    func setChecked(source: String, at date: Date) throws {
        lock.lock()
        defer { lock.unlock() }
        try database.run(
            "INSERT INTO sync_checks(source, checked_at) VALUES (?, ?) "
                + "ON CONFLICT(source) DO UPDATE SET checked_at = excluded.checked_at",
            [.text(source), .real(date.timeIntervalSince1970)]
        )
    }

    // MARK: - Reading

    func cursor(source: String) throws -> String? {
        lock.lock()
        defer { lock.unlock() }
        guard let sealed = try database.rows("SELECT cursor FROM cursors WHERE source = ?", [.text(source)]).first?["cursor"]?.data else {
            return nil
        }
        return try vault.open(sealed)
    }

    struct SourceStats: Equatable, Sendable {
        let messages: Int
        let pending: Int
        let conversations: Int
        let newestTimestamp: Double?
        /// When a sync last stored something new (its cursor moved).
        let lastSync: Double?
        /// When a sync last completed without error; nil for a store not checked since it was recorded.
        let lastChecked: Double?
    }

    func sourceStats(_ source: String) throws -> SourceStats {
        lock.lock()
        defer { lock.unlock() }
        let row = try database.rows(
            "SELECT COUNT(*) AS n, SUM(indexed = 0) AS pending, COUNT(DISTINCT conv_key) AS conversations, "
                + "MAX(timestamp) AS newest FROM messages WHERE source = ?",
            [.text(source)]
        ).first ?? [:]
        let lastSync = try database.rows("SELECT updated_at FROM cursors WHERE source = ?", [.text(source)]).first?["updated_at"]?.double
        let lastChecked = try database.rows(
            "SELECT checked_at FROM sync_checks WHERE source = ?", [.text(source)]
        ).first?["checked_at"]?.double
        return SourceStats(
            messages: Int(row["n"]?.int ?? 0), pending: Int(row["pending"]?.int ?? 0),
            conversations: Int(row["conversations"]?.int ?? 0), newestTimestamp: row["newest"]?.double, lastSync: lastSync,
            lastChecked: lastChecked
        )
    }

    /// Messages not yet indexed, newest first (recent history matters most, so it becomes
    /// searchable first), from `sources`. A row whose text does not decrypt can never be indexed,
    /// so it is set aside here, under the same lock: left pending it would be read again forever.
    /// The result may therefore be shorter than `limit`, even empty, while more are pending.
    func unindexedMessages(sources: [String], limit: Int) throws -> [StoredMessage] {
        guard !sources.isEmpty else { return [] }
        lock.lock()
        defer { lock.unlock() }
        let placeholders = sources.map { _ in "?" }.joined(separator: ",")
        let rows = try database.rows(
            "SELECT * FROM messages WHERE indexed = 0 AND source IN (\(placeholders)) ORDER BY timestamp DESC LIMIT ?",
            sources.map { .text($0) } + [.integer(Int64(limit))]
        )
        var messages: [StoredMessage] = []
        var unreadable: [String] = []
        for row in rows {
            if let message = stored(row) {
                messages.append(message)
            } else if let recordID = row["record_id"]?.string {
                unreadable.append(recordID)
            }
        }
        let marked = try setAside(recordIDs: unreadable)  // The lock is recursive.
        if marked > 0 { didSetAsideUnreadable?(marked) }
        return messages
    }

    func unindexedCount(sources: [String]) throws -> Int {
        try count(sources: sources, indexed: 0)
    }

    /// How many messages of `sources` are set aside.
    func setAsideCount(sources: [String]) throws -> Int {
        try count(sources: sources, indexed: 2)
    }

    /// `indexed` goes into the SQL as a literal: SQLite uses the partial index `messages_set_aside`
    /// only when it can see the value.
    private func count(sources: [String], indexed: Int) throws -> Int {
        guard !sources.isEmpty else { return 0 }
        lock.lock()
        defer { lock.unlock() }
        let placeholders = sources.map { _ in "?" }.joined(separator: ",")
        return Int(try database.rows(
            "SELECT COUNT(*) AS n FROM messages WHERE indexed = \(indexed) AND source IN (\(placeholders))",
            sources.map { .text($0) }
        ).first?["n"]?.int ?? 0)
    }

    /// How many vectors are stored, whatever their model. Without a condition SQLite counts an index;
    /// asking for one model would read the whole table, a gigabyte on a large store.
    func vectorCount() throws -> Int {
        lock.lock()
        defer { lock.unlock() }
        return Int(try database.rows("SELECT COUNT(*) AS n FROM vectors").first?["n"]?.int ?? 0)
    }

    /// Some of a model's vectors, in the order they were stored.
    struct VectorPage: Sendable {
        let vectors: [StoredVector]
        /// Rows of this page that do not decrypt, and so are missing from `vectors`.
        let unreadable: Int
        /// Where the next page starts; nil when this one reached the end.
        let nextRowID: Int64?
    }

    /// Vectors read per page: about 4 MB of them at 1024 dimensions.
    static let vectorsPerPage = 2000

    /// The vectors made by `model` stored after `rowID` (0 for the first page), decrypted, for
    /// loading the in-memory index. By page so a load holds one page, not the whole table, and so
    /// the lock is free between pages for whatever else needs the store. Keyed by row id rather than
    /// an offset: each page starts where the last ended without reading what came before.
    func vectorPage(model: String, after rowID: Int64, limit: Int = vectorsPerPage) throws -> VectorPage {
        lock.lock()
        defer { lock.unlock() }
        var vectors: [StoredVector] = []
        var read = 0
        var lastRowID = rowID
        try database.forEachRow(
            "SELECT \(Self.vectorColumns), rowid FROM vectors WHERE model = ? AND rowid > ? ORDER BY rowid LIMIT ?",
            [.text(model), .integer(rowID), .integer(Int64(limit))]
        ) { row in
            read += 1
            lastRowID = row[6].int ?? lastRowID
            if let vector = storedVector(row) { vectors.append(vector) }
        }
        return VectorPage(vectors: vectors, unreadable: read - vectors.count, nextRowID: read < limit ? nil : lastRowID)
    }

    /// The columns `storedVector` reads, in its order.
    private static let vectorColumns = "passage_id, record_id, source, conv_key, timestamp, vector"

    private func storedVector(_ row: MemoryDatabase.Row) -> StoredVector? {
        guard let passageID = row[0].string, let recordID = row[1].string, let source = row[2].string,
              let convKey = row[3].string, let sealed = row[5].data, let bytes = try? vault.openData(sealed) else { return nil }
        let vector = bytes.withUnsafeBytes { Array($0.bindMemory(to: UInt16.self)) }
        return StoredVector(passageID: passageID, recordID: recordID, source: source, conversationKey: convKey,
                            timestamp: row[4].double ?? 0, vector: vector)
    }

    /// The vectors of the given messages made by `model`, for adding renamed rows to the index.
    func vectors(model: String, recordIDs: [String]) throws -> [StoredVector] {
        guard !recordIDs.isEmpty else { return [] }
        lock.lock()
        defer { lock.unlock() }
        var found: [StoredVector] = []
        for start in stride(from: 0, to: recordIDs.count, by: 500) {
            let batch = Array(recordIDs[start..<min(start + 500, recordIDs.count)])
            let placeholders = batch.map { _ in "?" }.joined(separator: ",")
            try database.forEachRow(
                "SELECT \(Self.vectorColumns) FROM vectors WHERE model = ? AND record_id IN (\(placeholders))",
                [.text(model)] + batch.map { .text($0) }
            ) { row in
                if let vector = storedVector(row) { found.append(vector) }
            }
        }
        return found
    }

    func conversationName(source: String, conversationKey convKey: String) -> (id: String, title: String) {
        lock.lock()
        defer { lock.unlock() }
        let cacheKey = source + "\u{1f}" + convKey
        if let cached = conversationNames[cacheKey] { return cached }
        let row = (try? database.rows(
            "SELECT conversation_id, title FROM conversations WHERE source = ? AND conv_key = ?", [.text(source), .text(convKey)]
        ))?.first
        let names = (
            id: row?["conversation_id"]?.data.flatMap { try? vault.open($0) } ?? "",
            title: row?["title"]?.data.flatMap { try? vault.open($0) } ?? ""
        )
        conversationNames[cacheKey] = names
        return names
    }

    private func conversation(source: String, conversationKey convKey: String) throws -> MemoryConversation? {
        lock.lock()
        defer { lock.unlock() }
        guard let row = try database.rows(
            "SELECT last_timestamp FROM conversations WHERE source = ? AND conv_key = ?", [.text(source), .text(convKey)]
        ).first else { return nil }
        let people = try database.rows(
            "SELECT participant FROM participants WHERE source = ? AND conv_key = ?", [.text(source), .text(convKey)]
        ).compactMap { $0["participant"]?.data.flatMap { try? vault.open($0) } }
        let names = conversationName(source: source, conversationKey: convKey)
        return MemoryConversation(source: source, conversationId: names.id, title: names.title,
                                  participants: people.sorted(), lastTimestamp: row["last_timestamp"]?.double ?? 0)
    }

    func conversation(source: String, conversationID: String) throws -> MemoryConversation? {
        try conversation(source: source, conversationKey: conversationKey(source: source, conversationID: conversationID))
    }

    /// Conversations whose title matches `title` (normalized), most recent first.
    func findConversations(title: String, sources: [String]) throws -> [MemoryConversation] {
        guard !ConversationTitleKey.key(title).isEmpty else { return [] }
        lock.lock()
        defer { lock.unlock() }
        let rows = try database.rows(
            "SELECT source, conv_key FROM conversations WHERE title_tag = ? ORDER BY last_timestamp DESC", [.text(titleTag(title))]
        )
        return try rows.compactMap { row -> MemoryConversation? in
            guard let source = row["source"]?.string, sources.isEmpty || sources.contains(source),
                  let convKey = row["conv_key"]?.string else { return nil }
            return try conversation(source: source, conversationKey: convKey)
        }
    }

    /// The most recently active conversations of `sources`.
    func recentConversations(sources: [String], limit: Int) throws -> [MemoryConversation] {
        guard !sources.isEmpty else { return [] }
        lock.lock()
        defer { lock.unlock() }
        let placeholders = sources.map { _ in "?" }.joined(separator: ",")
        let rows = try database.rows(
            "SELECT source, conv_key FROM conversations WHERE source IN (\(placeholders)) ORDER BY last_timestamp DESC LIMIT ?",
            sources.map { .text($0) } + [.integer(Int64(limit))]
        )
        return try rows.compactMap { row in
            guard let source = row["source"]?.string, let convKey = row["conv_key"]?.string else { return nil }
            return try conversation(source: source, conversationKey: convKey)
        }
    }

    /// Conversations with the same people that one search looks at, the most recent ones.
    static let sameAudienceLimit = 50

    /// (source, conversation key) pairs with EXACTLY the same people as `audience`, most recent
    /// first: the "same person" scope.
    ///
    /// The rule is about who will read the suggestion: text from another conversation may only
    /// surface if the people being written to now are exactly the people who were in that one. A
    /// superset rule is not safe, because member lists do not say when someone joined or left, so a
    /// group cannot vouch for what any one member saw. A 1:1 with Ayşe can draw on another 1:1 with
    /// Ayşe (her mail thread); a mail thread with several people only on threads with exactly them.
    /// Chat groups (Teams, WhatsApp) carry a marker of their own among their participants, so a
    /// group never matches a 1:1 chat or another group.
    ///
    /// `sources` keeps other sources out (nil: any source; empty: none). It matters when `audience`
    /// is mail addresses: a chat contact's display name is a participant too, and a contact can call
    /// themselves by someone else's address. Filtered in the query, so conversations of other sources
    /// never use up `limit`; a caller that refuses some of the results itself passes nil and limits
    /// what is left.
    func conversationsSeenBy(
        audience: [String], excluding: (source: String, conversationKey: String)?, sources: Set<String>? = nil,
        limit: Int? = sameAudienceLimit
    ) throws -> [(source: String, conversationKey: String)] {
        let tags = Array(Set(audience.filter { !ParticipantNormalizer.normalize($0).isEmpty }.map(participantTag))).sorted()
        guard !tags.isEmpty, sources?.isEmpty != true else { return [] }
        lock.lock()
        defer { lock.unlock() }
        let placeholders = tags.map { _ in "?" }.joined(separator: ",")
        let wanted = (sources ?? []).sorted()
        let sourceFilter = wanted.isEmpty ? "" : "WHERE p.source IN (\(wanted.map { _ in "?" }.joined(separator: ",")))"
        let rows = try database.rows(
            """
            SELECT p.source, p.conv_key FROM participants p
            JOIN conversations c ON c.source = p.source AND c.conv_key = p.conv_key
            \(sourceFilter)
            GROUP BY p.source, p.conv_key
            HAVING COUNT(DISTINCT p.participant_tag) = ? AND SUM(p.participant_tag IN (\(placeholders))) = ?
            ORDER BY MAX(c.last_timestamp) DESC LIMIT ?
            """,
            wanted.map { .text($0) } + [.integer(Int64(tags.count))] + tags.map { .text($0) }
                + [.integer(Int64(tags.count)), .integer(limit.map(Int64.init) ?? -1)]  // SQLite: no limit.
        )
        return rows.compactMap { row in
            guard let source = row["source"]?.string, let convKey = row["conv_key"]?.string else { return nil }
            if let excluding, excluding.source == source, excluding.conversationKey == convKey { return nil }
            return (source, convKey)
        }
    }

    /// The latest messages of the given conversations, newest first.
    func recentMessages(conversations: [(source: String, conversationKey: String)], limit: Int) throws -> [StoredMessage] {
        guard !conversations.isEmpty else { return [] }
        lock.lock()
        defer { lock.unlock() }
        let clauses = conversations.map { _ in "(source = ? AND conv_key = ?)" }.joined(separator: " OR ")
        let parameters = conversations.flatMap { [MemoryDatabase.Value.text($0.source), .text($0.conversationKey)] }
        return try database.rows(
            "SELECT * FROM messages WHERE \(clauses) ORDER BY timestamp DESC LIMIT ?", parameters + [.integer(Int64(limit))]
        ).compactMap(stored)
    }

    /// The messages of the given conversations that share words with `query`, best first: what
    /// keyword search uses until `KeywordIndex` has been built. Decrypts the conversations' recent
    /// messages (`keywordCandidates`) and ranks them, also by word prefix. Filter-first, so it
    /// never returns a message from outside the scope however relevant.
    func keywordSearch(query: String, conversations: [(source: String, conversationKey: String)], limit: Int) throws -> [StoredMessage] {
        let candidates = try recentMessages(conversations: conversations, limit: Self.keywordCandidates)
        let ranked = KeywordScorer.rank(query: query, documents: candidates.map(\.searchableText), limit: limit)
        return ranked.map { candidates[$0] }
    }

    /// What the keyword index needs of one stored message.
    struct KeywordMessage: Sendable {
        let recordID: String
        let source: String
        let conversationKey: String
        /// The message's text and subject, decrypted.
        let text: String
    }

    /// Some of the stored messages, in the order they were stored.
    struct KeywordPage: Sendable {
        /// Without the rows that do not decrypt.
        let messages: [KeywordMessage]
        /// Where the next page starts; nil when this one reached the end.
        let nextRowID: Int64?
    }

    /// Messages of every source stored after `rowID` (0 for the first page), for filling the
    /// keyword index. By page and row id for the same reasons as `vectorPage`.
    func keywordPage(after rowID: Int64, limit: Int) throws -> KeywordPage {
        lock.lock()
        defer { lock.unlock() }
        var messages: [KeywordMessage] = []
        var read = 0
        var lastRowID = rowID
        try database.forEachRow(
            "SELECT rowid, record_id, source, conv_key, text, subject FROM messages WHERE rowid > ? ORDER BY rowid LIMIT ?",
            [.integer(rowID), .integer(Int64(limit))]
        ) { row in
            read += 1
            lastRowID = row[0].int ?? lastRowID
            guard let recordID = row[1].string, let source = row[2].string, let convKey = row[3].string,
                  let text = row[4].data.flatMap({ try? vault.open($0) }) else { return }
            let subject = row[5].data.flatMap { try? vault.open($0) }
            messages.append(KeywordMessage(recordID: recordID, source: source, conversationKey: convKey,
                                           text: Self.searchableText(text, subject: subject)))
        }
        return KeywordPage(messages: messages, nextRowID: read < limit ? nil : lastRowID)
    }

    /// The words keyword search goes by: a message's text, and a mail's subject with it. In one place
    /// so a message ranks the same whichever way it reached the index.
    static func searchableText(_ text: String, subject: String?) -> String {
        text + " " + (subject ?? "")
    }

    func message(recordID: String) throws -> StoredMessage? {
        lock.lock()
        defer { lock.unlock() }
        return try database.rows("SELECT * FROM messages WHERE record_id = ?", [.text(recordID)]).first.flatMap(stored)
    }

    private func stored(_ row: [String: MemoryDatabase.Value]) -> StoredMessage? {
        guard let recordID = row["record_id"]?.string, let source = row["source"]?.string,
              let convKey = row["conv_key"]?.string, let text = row["text"]?.data.flatMap({ try? vault.open($0) }) else { return nil }
        return StoredMessage(
            recordID: recordID, source: source,
            conversationID: conversationName(source: source, conversationKey: convKey).id, conversationKey: convKey,
            sender: row["sender"]?.data.flatMap { try? vault.open($0) } ?? "",
            isFromMe: (row["is_from_me"]?.int ?? 0) != 0, timestamp: row["timestamp"]?.double ?? 0,
            subject: row["subject"]?.data.flatMap { try? vault.open($0) }, text: text,
            textTag: row["text_tag"]?.string ?? ""
        )
    }
}
