import BSON
import Foundation
import SQLite3

/// `journal.sqlite`: the documents as they were before each update, replace, or delete,
/// as raw BSON so that a restore gets back every type and the key order.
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
        /// `pending` until the write ends, then `applied` or `failed`; `unknown` before the status existed.
        public let status: String
        /// Who wrote, when it was not the user: an agent's name, e.g. "Claude Code (MCP)".
        public var author: String? = nil
    }

    private struct FileIdentity: Equatable {
        let device: UInt64
        let inode: UInt64
    }

    /// 0: canonical Extended JSON in TEXT columns (commit 203d4b0). 1: raw BSON and a status.
    private static let schemaVersion = 2

    private let lock = NSLock()
    private let path: String
    private let identity: FileIdentity
    private let db: OpaquePointer

    public init(url: URL) throws {
        path = url.path
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Self.protectFile(url)
        identity = try Self.identity(of: url.path)
        var handle: OpaquePointer?
        let status = sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil)
        guard status == SQLITE_OK, let handle else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? String(localized: "code \(status)", bundle: .module)
            sqlite3_close(handle)
            throw Self.failure(message)
        }
        db = handle
        do {
            sqlite3_busy_timeout(db, 5000)
            try run("PRAGMA foreign_keys = ON")
            try run("PRAGMA secure_delete = ON")
            try migrate()
        } catch {
            sqlite3_close(handle)
            throw error
        }
    }

    deinit {
        sqlite3_close(db)
    }

    /// False once the file was renamed, replaced, or deleted: writes would go to an unlinked file.
    public var isCurrent: Bool {
        (try? Self.identity(of: path)) == identity
    }

    /// One operation is a filter and the documents it matched, written in a single transaction.
    /// It starts `pending`: `settle` records how the write ended.
    @discardableResult
    public func record(
        connection: String,
        database: String,
        collection: String,
        kind: String,
        filter: Document,
        documents: [Document],
        author: String? = nil
    ) throws -> Int64 {
        try lock.withLock {
            try run("BEGIN IMMEDIATE")
            do {
                try run(
                    """
                    INSERT INTO operations (connection, database, collection, kind, date, filter, status, author)
                    VALUES (?, ?, ?, ?, ?, ?, 'pending', ?)
                    """,
                    [connection, database, collection, kind, Date().timeIntervalSince1970, filter.makeData(), author]
                )
                let id = sqlite3_last_insert_rowid(db)
                let statement = try prepare("INSERT INTO documents (operation, position, document) VALUES (?, ?, ?)")
                defer { sqlite3_finalize(statement) }
                for (position, document) in documents.enumerated() {
                    try bind(statement, [id, Int64(position), document.makeData()])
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

    /// Adds documents to an operation already recorded: a copy or an import journals all its batches as one
    /// operation, restorable in one go, instead of one per batch.
    public func append(operation: Int64, documents: [Document]) throws {
        guard !documents.isEmpty else { return }
        try lock.withLock {
            try run("BEGIN IMMEDIATE")
            do {
                let start = try integer("SELECT COUNT(*) FROM documents WHERE operation = \(operation)")
                let statement = try prepare("INSERT INTO documents (operation, position, document) VALUES (?, ?, ?)")
                defer { sqlite3_finalize(statement) }
                for (offset, document) in documents.enumerated() {
                    try bind(statement, [operation, Int64(start + offset), document.makeData()])
                    try step(statement)
                    sqlite3_reset(statement)
                }
                try run("UPDATE operations SET status = 'pending' WHERE id = ?", [operation])
                try run("COMMIT")
            } catch {
                try? run("ROLLBACK")
                throw error
            }
        }
    }

    public func settle(operation: Int64, applied: Bool) throws {
        try lock.withLock {
            try run("UPDATE operations SET status = ? WHERE id = ?", [applied ? "applied" : "failed", operation])
        }
    }

    /// Newest first. A nil database, collection, or id matches all of them.
    public func operations(
        connection: String,
        database: String? = nil,
        collection: String? = nil,
        id: Int64? = nil
    ) throws -> [Operation] {
        try lock.withLock {
            let statement = try prepare("""
                SELECT id, connection, database, collection, kind, date, filter,
                    (SELECT COUNT(*) FROM documents WHERE documents.operation = operations.id), status, author
                FROM operations
                WHERE connection = ?1 AND (?2 IS NULL OR database = ?2) AND (?3 IS NULL OR collection = ?3)
                    AND (?4 IS NULL OR id = ?4)
                ORDER BY id DESC
                """)
            defer { sqlite3_finalize(statement) }
            try bind(statement, [connection, database, collection, id])
            var operations: [Operation] = []
            while try step(statement) {
                operations.append(Operation(
                    id: sqlite3_column_int64(statement, 0),
                    connection: text(statement, 1),
                    database: text(statement, 2),
                    collection: text(statement, 3),
                    kind: text(statement, 4),
                    date: Date(timeIntervalSince1970: sqlite3_column_double(statement, 5)),
                    filter: try document(statement, 6),
                    documentCount: Int(sqlite3_column_int64(statement, 7)),
                    status: text(statement, 8),
                    author: sqlite3_column_type(statement, 9) == SQLITE_NULL ? nil : text(statement, 9)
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
                documents.append(try document(statement, 0))
            }
            return documents
        }
    }

    // MARK: - File

    /// Production documents in clear: readable by the user only, and kept out of Time Machine.
    private static func protectFile(_ url: URL) throws {
        let manager = FileManager.default
        if manager.fileExists(atPath: url.path) {
            let mode = (try manager.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue ?? 0o600
            if mode & 0o077 != 0 {
                try manager.setAttributes([.posixPermissions: mode & 0o700], ofItemAtPath: url.path)
            }
        } else if !manager.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]) {
            throw failure(String(localized: "impossible de créer \(url.path)", bundle: .module))
        }
        if try url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup != true {
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            var target = url
            try target.setResourceValues(values)
        }
    }

    private static func identity(of path: String) throws -> FileIdentity {
        var info = stat()
        guard stat(path, &info) == 0 else { throw failure(String(localized: "\(path) introuvable", bundle: .module)) }
        return FileIdentity(device: UInt64(info.st_dev), inode: UInt64(info.st_ino))
    }

    // MARK: - Schema

    private func migrate() throws {
        let version = try integer("PRAGMA user_version")
        if version == Self.schemaVersion { return }
        guard version < Self.schemaVersion else {
            throw Self.failure(String(localized: "schéma \(version) inconnu, créé par une version plus récente de l’app", bundle: .module))
        }
        try run("BEGIN IMMEDIATE")
        do {
            if try integer("SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name = 'operations'") > 0 {
                // TEXT columns also store BLOBs: old rows stay canonical text, new rows are raw BSON.
                if version < 1 { try run("ALTER TABLE operations ADD COLUMN status TEXT NOT NULL DEFAULT 'unknown'") }
                if version < 2 { try run("ALTER TABLE operations ADD COLUMN author TEXT") }
            } else {
                try run("""
                    CREATE TABLE operations (
                        id INTEGER PRIMARY KEY AUTOINCREMENT,
                        connection TEXT NOT NULL,
                        database TEXT NOT NULL,
                        collection TEXT NOT NULL,
                        kind TEXT NOT NULL,
                        date REAL NOT NULL,
                        filter BLOB NOT NULL,
                        status TEXT NOT NULL DEFAULT 'unknown',
                        author TEXT
                    )
                    """)
                try run("""
                    CREATE TABLE documents (
                        operation INTEGER NOT NULL REFERENCES operations(id) ON DELETE CASCADE,
                        position INTEGER NOT NULL,
                        document BLOB NOT NULL,
                        PRIMARY KEY (operation, position)
                    )
                    """)
                try run("CREATE INDEX operations_by_collection ON operations (connection, database, collection)")
            }
            try run("PRAGMA user_version = \(Self.schemaVersion)")
            try run("COMMIT")
        } catch {
            try? run("ROLLBACK")
            throw error
        }
    }

    // MARK: - SQLite

    private static func failure(_ message: String) -> SwiftEngineError {
        .failure(String(localized: "journal indisponible : \(message)", bundle: .module))
    }

    private func lastFailure() -> SwiftEngineError {
        switch sqlite3_errcode(db) & 0xff {
        case SQLITE_CORRUPT, SQLITE_NOTADB:
            return Self.failure(
                String(
                    localized: """
                    fichier corrompu (\(path)). Les écritures restent refusées tant qu’il est là : \
                    renommez-le, avec son fichier -journal s’il existe (par exemple en ajoutant .corrompu), \
                    et un journal vide sera créé à la prochaine écriture
                    """,
                    bundle: .module
                )
            )
        default:
            return Self.failure(String(cString: sqlite3_errmsg(db)))
        }
    }

    private func run(_ sql: String, _ values: [Any?] = []) throws {
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        try bind(statement, values)
        while try step(statement) {}
    }

    private func integer(_ sql: String) throws -> Int {
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        guard try step(statement) else { throw Self.failure(String(localized: "aucun résultat pour \(sql)", bundle: .module)) }
        return Int(sqlite3_column_int64(statement, 0))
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
            case let value as Data:
                status = value.withUnsafeBytes {
                    sqlite3_bind_blob(statement, index, $0.baseAddress, Int32($0.count), Self.transient)
                }
            default: throw Self.failure(String(localized: "valeur non gérée", bundle: .module))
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

    /// Raw BSON, or canonical Extended JSON text for the operations of schema 0.
    private func document(_ statement: OpaquePointer, _ column: Int32) throws -> Document {
        switch sqlite3_column_type(statement, column) {
        case SQLITE_BLOB:
            guard let bytes = sqlite3_column_blob(statement, column) else { throw Self.failure(String(localized: "document vide", bundle: .module)) }
            let document = Document(data: Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, column))))
            guard document.validate().isValid else { throw Self.failure(String(localized: "document BSON illisible", bundle: .module)) }
            return document
        case SQLITE_TEXT:
            return try EJSON.document(fromCanonicalText: text(statement, column))
        default:
            throw Self.failure(String(localized: "document illisible", bundle: .module))
        }
    }
}
