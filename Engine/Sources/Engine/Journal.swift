import BSON
import Foundation
import SQLite3

/// `journal.sqlite`: the documents as they were before each update, replace, or delete,
/// in canonical Extended JSON so that a restore gets back every type and the key order.
public final class Journal {
    public struct Operation {
        public let id: Int64
        public let connection: String
        public let database: String
        public let collection: String
        public let kind: String
        public let date: Date
        public let filter: Document
        public let documentCount: Int
    }

    private let lock = NSLock()
    private let db: OpaquePointer

    public init(url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        var handle: OpaquePointer?
        let status = sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil)
        guard status == SQLITE_OK, let handle else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "code \(status)"
            sqlite3_close(handle)
            throw Self.failure(message)
        }
        db = handle
        do {
            try run("PRAGMA foreign_keys = ON")
            try run("""
                CREATE TABLE IF NOT EXISTS operations (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    connection TEXT NOT NULL,
                    database TEXT NOT NULL,
                    collection TEXT NOT NULL,
                    kind TEXT NOT NULL,
                    date REAL NOT NULL,
                    filter TEXT NOT NULL
                )
                """)
            try run("""
                CREATE TABLE IF NOT EXISTS documents (
                    operation INTEGER NOT NULL REFERENCES operations(id) ON DELETE CASCADE,
                    position INTEGER NOT NULL,
                    document TEXT NOT NULL,
                    PRIMARY KEY (operation, position)
                )
                """)
            try run("CREATE INDEX IF NOT EXISTS operations_by_collection ON operations (connection, database, collection)")
        } catch {
            sqlite3_close(handle)
            throw error
        }
    }

    deinit {
        sqlite3_close(db)
    }

    /// One operation is a filter and the documents it matched, written in a single transaction.
    @discardableResult
    public func record(
        connection: String,
        database: String,
        collection: String,
        kind: String,
        filter: Document,
        documents: [Document]
    ) throws -> Int64 {
        let filterText = try EJSON.canonicalText(from: filter)
        let texts = try documents.map(EJSON.canonicalText(from:))
        return try lock.withLock {
            try run("BEGIN IMMEDIATE")
            do {
                try run(
                    "INSERT INTO operations (connection, database, collection, kind, date, filter) VALUES (?, ?, ?, ?, ?, ?)",
                    [connection, database, collection, kind, Date().timeIntervalSince1970, filterText]
                )
                let id = sqlite3_last_insert_rowid(db)
                let statement = try prepare("INSERT INTO documents (operation, position, document) VALUES (?, ?, ?)")
                defer { sqlite3_finalize(statement) }
                for (position, text) in texts.enumerated() {
                    try bind(statement, [id, Int64(position), text])
                    try step(statement)
                    sqlite3_reset(statement)
                }
                try run("COMMIT")
                return id
            } catch {
                try? run("ROLLBACK")
                throw error
            }
        }
    }

    /// Newest first. A nil database or collection matches all of them.
    public func operations(connection: String, database: String? = nil, collection: String? = nil) throws -> [Operation] {
        try lock.withLock {
            let statement = try prepare("""
                SELECT id, connection, database, collection, kind, date, filter,
                    (SELECT COUNT(*) FROM documents WHERE documents.operation = operations.id)
                FROM operations
                WHERE connection = ?1 AND (?2 IS NULL OR database = ?2) AND (?3 IS NULL OR collection = ?3)
                ORDER BY id DESC
                """)
            defer { sqlite3_finalize(statement) }
            try bind(statement, [connection, database, collection])
            var operations: [Operation] = []
            while try step(statement) {
                operations.append(Operation(
                    id: sqlite3_column_int64(statement, 0),
                    connection: text(statement, 1),
                    database: text(statement, 2),
                    collection: text(statement, 3),
                    kind: text(statement, 4),
                    date: Date(timeIntervalSince1970: sqlite3_column_double(statement, 5)),
                    filter: try EJSON.document(fromCanonicalText: text(statement, 6)),
                    documentCount: Int(sqlite3_column_int64(statement, 7))
                ))
            }
            return operations
        }
    }

    /// In the order the write matched them.
    public func documents(operation: Int64) throws -> [Document] {
        try lock.withLock {
            let statement = try prepare("SELECT document FROM documents WHERE operation = ? ORDER BY position")
            defer { sqlite3_finalize(statement) }
            try bind(statement, [operation])
            var documents: [Document] = []
            while try step(statement) {
                documents.append(try EJSON.document(fromCanonicalText: text(statement, 0)))
            }
            return documents
        }
    }

    // MARK: - SQLite

    private static func failure(_ message: String) -> SwiftEngineError {
        .failure("journal indisponible : \(message)")
    }

    private func lastFailure() -> SwiftEngineError {
        Self.failure(String(cString: sqlite3_errmsg(db)))
    }

    private func run(_ sql: String, _ values: [Any?] = []) throws {
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        try bind(statement, values)
        while try step(statement) {}
    }

    private func prepare(_ sql: String) throws -> OpaquePointer {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw lastFailure()
        }
        return statement
    }

    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private func bind(_ statement: OpaquePointer, _ values: [Any?]) throws {
        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1)
            let status: Int32
            switch value {
            case nil: status = sqlite3_bind_null(statement, index)
            case let value as String: status = sqlite3_bind_text(statement, index, value, -1, Self.transient)
            case let value as Int64: status = sqlite3_bind_int64(statement, index, value)
            case let value as Double: status = sqlite3_bind_double(statement, index, value)
            default: throw Self.failure("valeur non gérée")
            }
            guard status == SQLITE_OK else { throw lastFailure() }
        }
    }

    /// True while there is a row to read.
    @discardableResult
    private func step(_ statement: OpaquePointer) throws -> Bool {
        switch sqlite3_step(statement) {
        case SQLITE_ROW: return true
        case SQLITE_DONE: return false
        default: throw lastFailure()
        }
    }

    private func text(_ statement: OpaquePointer, _ column: Int32) -> String {
        guard let pointer = sqlite3_column_text(statement, column) else { return "" }
        return String(cString: pointer)
    }
}
