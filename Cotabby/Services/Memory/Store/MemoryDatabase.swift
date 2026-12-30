import Foundation
import SQLite3

/// File overview:
/// A small read-write SQLite connection for conversation memory's own store.
///
/// Why a separate type from `ReadOnlySQLiteDatabase`: that one opens other apps' stores read-only
/// and probes for Full Disk Access; this one owns Cotabby's encrypted store, so it writes, binds
/// blobs (sealed values), runs transactions, and sets the durability and privacy pragmas once:
/// WAL so readers never block on a writer, and `secure_delete` so deleted or overwritten rows are
/// zeroed on disk instead of lingering in free pages (a purge or "Delete All" must remove bytes).
///
/// Not thread-safe by itself: `MemoryStore` serializes every call with its lock.
nonisolated final class MemoryDatabase {
    enum Value: Equatable {
        case integer(Int64)
        case real(Double)
        case text(String)
        case blob(Data)
        case null

        var int: Int64? {
            switch self {
            case .integer(let value): return value
            case .real(let value): return Int64(value)
            default: return nil
            }
        }

        var double: Double? {
            switch self {
            case .integer(let value): return Double(value)
            case .real(let value): return value
            default: return nil
            }
        }

        var string: String? {
            if case .text(let value) = self { return value }
            return nil
        }

        var data: Data? {
            if case .blob(let value) = self { return value }
            return nil
        }
    }

    struct DatabaseError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private var handle: OpaquePointer?
    let path: String

    /// SQLITE_TRANSIENT: SQLite copies bound text and blobs, since Swift's buffers are temporary.
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    init(path: String) throws {
        self.path = path
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOMUTEX
        guard sqlite3_open_v2(path, &handle, flags, nil) == SQLITE_OK else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "open failed"
            sqlite3_close(handle)
            handle = nil
            throw DatabaseError(message: message)
        }
        sqlite3_busy_timeout(handle, 5000)
        chmod(path, 0o600)
        try execute("PRAGMA journal_mode = WAL")
        try execute("PRAGMA secure_delete = ON")
        try execute("PRAGMA foreign_keys = OFF")
    }

    deinit {
        sqlite3_close(handle)
    }

    func execute(_ sql: String) throws {
        var error: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(handle, sql, nil, nil, &error) == SQLITE_OK else {
            let message = error.map { String(cString: $0) } ?? "exec failed"
            sqlite3_free(error)
            throw DatabaseError(message: message)
        }
    }

    /// Runs a statement that returns no rows; returns the number of rows it changed.
    @discardableResult
    func run(_ sql: String, _ parameters: [Value] = []) throws -> Int {
        try withStatement(sql, parameters) { statement in
            let step = sqlite3_step(statement)
            guard step == SQLITE_DONE || step == SQLITE_ROW else { throw lastError() }
        }
        return Int(sqlite3_changes(handle))
    }

    /// Runs `sql` and returns every row as column name -> value.
    func rows(_ sql: String, _ parameters: [Value] = []) throws -> [[String: Value]] {
        try withStatement(sql, parameters) { statement in
            var result: [[String: Value]] = []
            while true {
                let step = sqlite3_step(statement)
                if step == SQLITE_DONE { break }
                guard step == SQLITE_ROW else { throw lastError() }
                var row: [String: Value] = [:]
                for column in 0..<sqlite3_column_count(statement) {
                    row[String(cString: sqlite3_column_name(statement, column))] = value(statement, column)
                }
                result.append(row)
            }
            return result
        }
    }

    /// The row a statement is on, during `forEachRow`: columns are read by position, as asked for.
    /// Good only inside the closure it is handed to, since SQLite reuses it for the next row.
    struct Row {
        fileprivate let database: MemoryDatabase
        fileprivate let statement: OpaquePointer?

        subscript(_ column: Int) -> Value { database.value(statement, Int32(column)) }
    }

    /// Runs `sql` and hands each row to `body` as SQLite reaches it. For results too large to hold
    /// at once: `rows` builds a dictionary per row and keeps them all until the last one is read.
    func forEachRow(_ sql: String, _ parameters: [Value] = [], _ body: (Row) throws -> Void) throws {
        try withStatement(sql, parameters) { statement in
            while true {
                let step = sqlite3_step(statement)
                if step == SQLITE_DONE { return }
                guard step == SQLITE_ROW else { throw lastError() }
                try body(Row(database: self, statement: statement))
            }
        }
    }

    /// Runs `body` in one transaction, rolled back if it throws.
    func transaction<T>(_ body: () throws -> T) throws -> T {
        try execute("BEGIN IMMEDIATE")
        do {
            let result = try body()
            try execute("COMMIT")
            return result
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    /// Runs `body` with secure deletion off: freed pages are only marked free, not overwritten with
    /// zeros (documented for `PRAGMA secure_delete`; without it SQLite does not even write a freed
    /// page back). Only for work whose freed pages a VACUUM then discards or `scrubFreePages` then
    /// overwrites, or that hold zeros already. Secure deletion is on again however `body` ends; if it
    /// cannot be, this throws, because a connection without it would leave the bytes of later
    /// deletions on disk.
    @discardableResult
    func withoutSecureDelete<T>(_ body: () throws -> T) throws -> T {
        try execute("PRAGMA secure_delete = OFF")
        let result = Result { try body() }
        try execute("PRAGMA secure_delete = ON")
        return try result.get()
    }

    /// Folds the write-ahead log into the database file and cuts it to nothing. Throws when another
    /// connection keeps that from finishing: SQLite reports it in the row the pragma returns, not as
    /// an error, and until it is done the file still holds what the log replaces.
    func checkpoint() throws {
        guard try rows("PRAGMA wal_checkpoint(TRUNCATE)").first?["busy"]?.int == 0 else {
            throw DatabaseError(message: "the write-ahead log is in use by another connection")
        }
    }

    /// An integer pragma such as `page_count`.
    func pragma(_ name: String) throws -> Int64 { try rows("PRAGMA \(name)").first?[name]?.int ?? 0 }

    /// How many bytes at the end of every page this file leaves unused. Often 0, but it is a property
    /// of the file, set by the SQLite that created it, and builds shipped with macOS have reserved 12.
    /// No pragma reports it; the file header does (byte 20), and this asks SQLite for what it read
    /// there.
    func reservedBytesPerPage() throws -> Int64 {
        var reserved: Int32 = -1  // Asks; 0 or more would set it.
        guard sqlite3_file_control(handle, "main", SQLITE_FCNTL_RESERVE_BYTES, &reserved) == SQLITE_OK,
              reserved >= 0 else { throw DatabaseError(message: "the page layout is not known") }
        return Int64(reserved)
    }

    /// What one step of `scrubFreePages` overwrites, and so about what the log grows to.
    private static let scrubStepBytes: Int64 = 4_000_000

    /// Overwrites every free page of the file with zeros, for bytes that were freed with secure
    /// deletion off and that no VACUUM has removed. The file keeps its size.
    ///
    /// SQLite has no command for this, so the pages are put to use: a scratch table takes values of
    /// zeros until no page is free, and is dropped. In steps with a checkpoint after each, because
    /// this is for a disk too full for a VACUUM: it needs a few megabytes, where dropping with
    /// secure deletion on would have needed a log as large as all the freed pages together.
    ///
    /// Interrupted or failed, it can simply be run again; a scratch table left behind goes first.
    func scrubFreePages() throws {
        try dropScrubTable()
        // If this fails part of the way, the pages it took go back to being free, for later rows.
        defer { try? dropScrubTable() }
        try execute("CREATE TABLE free_page_scrub (id INTEGER PRIMARY KEY, zeros BLOB NOT NULL)")
        let pageSize = try pragma("page_size")
        // A value's bytes beyond the first few hundred go to pages of their own, each holding a
        // 4-byte link, the data, and at its end the bytes the file reserves. SQLite writes only what
        // the value fills, so the last of them has to be full too, or a page taken over with old
        // content would keep its end. By the file format that is so for a multiple of a page's data
        // plus this minimum kept in the row; both count the page without its reserved bytes.
        let usable = try pageSize - reservedBytesPerPage()
        let dataPerPage = usable - 4
        let keptInRow = (usable - 12) * 32 / 255 - 23
        let pagesPerStep = max(Self.scrubStepBytes / pageSize, 1)
        while case let free = try pragma("freelist_count"), free > 0 {
            // The last step takes every page that is left, and its row may add a page to the file.
            try run("INSERT INTO free_page_scrub(zeros) VALUES (zeroblob(?))",
                    [.integer(min(free, pagesPerStep) * dataPerPage + keptInRow)])
            try checkpoint()
        }
        try dropScrubTable()
        try checkpoint()
    }

    /// Without secure deletion: its pages hold zeros, which that would write all over again.
    func dropScrubTable() throws {
        try withoutSecureDelete { try run("DROP TABLE IF EXISTS free_page_scrub") }
    }

    // MARK: - Statements

    private func withStatement<T>(_ sql: String, _ parameters: [Value], _ body: (OpaquePointer?) throws -> T) throws -> T {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK else { throw lastError() }
        defer { sqlite3_finalize(statement) }
        for (offset, parameter) in parameters.enumerated() {
            let index = Int32(offset + 1)
            switch parameter {
            case .integer(let value): sqlite3_bind_int64(statement, index, value)
            case .real(let value): sqlite3_bind_double(statement, index, value)
            case .text(let value): sqlite3_bind_text(statement, index, value, -1, Self.transient)
            case .blob(let value):
                _ = value.withUnsafeBytes { bytes in
                    sqlite3_bind_blob(statement, index, bytes.baseAddress, Int32(bytes.count), Self.transient)
                }
            case .null: sqlite3_bind_null(statement, index)
            }
        }
        return try body(statement)
    }

    private func value(_ statement: OpaquePointer?, _ column: Int32) -> Value {
        switch sqlite3_column_type(statement, column) {
        case SQLITE_INTEGER: return .integer(sqlite3_column_int64(statement, column))
        case SQLITE_FLOAT: return .real(sqlite3_column_double(statement, column))
        case SQLITE_TEXT: return .text(String(cString: sqlite3_column_text(statement, column)))
        case SQLITE_BLOB:
            let count = Int(sqlite3_column_bytes(statement, column))
            guard count > 0, let bytes = sqlite3_column_blob(statement, column) else { return .blob(Data()) }
            return .blob(Data(bytes: bytes, count: count))
        default: return .null
        }
    }

    private func lastError() -> DatabaseError {
        DatabaseError(message: String(cString: sqlite3_errmsg(handle)))
    }
}
