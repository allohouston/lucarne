import BSON
import MongoClient
import MongoKitten
import NIOCore
import SQLite3
import XCTest
@testable import Engine

final class JournalTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("journal-tests-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: journalURL.path)
        try? FileManager.default.removeItem(at: directory)
    }

    private var journalURL: URL { directory.appendingPathComponent("journal.sqlite") }

    private func everyType() -> Document {
        var nested = Document()
        nested["z"] = Int32(1)
        nested["a"] = [Int32(1), "two", 3.5] as Document
        var document = Document()
        document["_id"] = ObjectId("507f1f77bcf86cd799439011")!
        document["zeta"] = "é \"quoted\" \\ \n\t\u{1} 🚀"
        document["int32"] = Int32(-7)
        document["int64"] = Int(1) << 40
        document["smallInt64"] = Int(5)
        document["double"] = 2.0
        document["negativeZero"] = -0.0
        document["infinity"] = -Double.infinity
        document["decimal"] = try! EJSON.document(from: ["d": ["$numberDecimal": "1.10"]])["d"]
        document["date"] = Date(timeIntervalSince1970: 1_700_000_000.123)
        document["oldDate"] = Date(timeIntervalSince1970: -86_400_000)
        document["binary"] = Binary(subType: .uuid, buffer: ByteBuffer(bytes: [UInt8](repeating: 7, count: 16)))
        document["regex"] = RegularExpression(pattern: "^a.*", options: "im")
        document["timestamp"] = Timestamp(increment: 3, timestamp: 1_700_000_000)
        document["null"] = Null()
        document["bool"] = true
        document["min"] = MinKey()
        document["max"] = MaxKey()
        document["code"] = JavaScriptCode("return 1")
        document["codeWithScope"] = JavaScriptCodeWithScope("return x", scope: ["x": Int32(1), "b": Int32(2)])
        document["nested"] = nested
        document["empty"] = Document()
        document["emptyArray"] = Document(isArray: true)
        return document
    }

    // MARK: - Canonical EJSON (schema 0)

    func testCanonicalParserReadsEscapesAndSpaces() throws {
        let document = try EJSON.document(fromCanonicalText: #" { "s" : "a\u00e9\ud83d\ude80\/\"" , "n" : [ ] } "#)
        XCTAssertEqual(document["s"] as? String, "aé🚀/\"")
        XCTAssertEqual((document["n"] as? Document)?.isArray, true)
        XCTAssertThrowsError(try EJSON.document(fromCanonicalText: #"{"a":1"#))
        XCTAssertThrowsError(try EJSON.document(fromCanonicalText: "[1]"))
    }

    // MARK: - Journal on a temporary file

    func testRecordAndRead() throws {
        let journal = try Journal(url: journalURL)
        let first = try journal.record(
            connection: "c1", database: "db", collection: "users", kind: "delete",
            filter: ["_id": Int32(1)], documents: [everyType(), ["n": Int32(2)]]
        )
        try journal.record(
            connection: "c1", database: "db", collection: "orders", kind: "update",
            filter: ["status": "x"], documents: []
        )
        try journal.record(
            connection: "c2", database: "db", collection: "users", kind: "replace",
            filter: [:], documents: [["n": Int32(3)]]
        )

        let all = try journal.operations(connection: "c1")
        XCTAssertEqual(all.map(\.collection), ["orders", "users"])
        let users = try journal.operations(connection: "c1", database: "db", collection: "users")
        XCTAssertEqual(users.count, 1)
        XCTAssertEqual(users[0].id, first)
        XCTAssertEqual(users[0].kind, "delete")
        XCTAssertEqual(users[0].documentCount, 2)
        XCTAssertEqual(users[0].status, "pending")
        XCTAssertEqual(users[0].filter.makeData(), (["_id": Int32(1)] as Document).makeData())
        XCTAssertLessThan(abs(users[0].date.timeIntervalSinceNow), 60)
        XCTAssertTrue(try journal.operations(connection: "c1", database: "other").isEmpty)

        try journal.settle(operation: first, applied: true)
        try journal.settle(operation: all[0].id, applied: false)
        XCTAssertEqual(try journal.operations(connection: "c1").map(\.status), ["failed", "applied"])

        let reopened = try Journal(url: journalURL)
        let documents = try reopened.documents(operation: first)
        XCTAssertEqual(documents.map { $0.makeData() }, [everyType().makeData(), (["n": Int32(2)] as Document).makeData()])
        XCTAssertEqual(documents[0].keys, everyType().keys)
    }

    func testSubdocumentsThatLookLikeWrappersComeBackUnchanged() throws {
        var document = Document()
        document["_id"] = Int32(1)
        document["regex"] = ["$regex": "abc", "$options": "i"] as Document
        document["oid"] = ["$oid": "507f1f77bcf86cd799439011", "extra": Int32(1)] as Document
        document["long"] = ["$numberLong": "12", "z": Int32(1), "a": Int32(2)] as Document
        document["date"] = ["$date": "not a date"] as Document
        let filter: Document = ["regex": document["regex"]!]

        let id = try Journal(url: journalURL).record(
            connection: "c", database: "db", collection: "c", kind: "delete", filter: filter, documents: [document]
        )
        let reopened = try Journal(url: journalURL)
        XCTAssertEqual(try reopened.documents(operation: id).map { $0.makeData() }, [document.makeData()])
        XCTAssertEqual(try reopened.operations(connection: "c").first?.filter.makeData(), filter.makeData())
    }

    func testSchema0TextJournalStaysReadable() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try sqlite(journalURL, [
            """
            CREATE TABLE operations (
                id INTEGER PRIMARY KEY AUTOINCREMENT, connection TEXT NOT NULL, database TEXT NOT NULL,
                collection TEXT NOT NULL, kind TEXT NOT NULL, date REAL NOT NULL, filter TEXT NOT NULL
            )
            """,
            """
            CREATE TABLE documents (
                operation INTEGER NOT NULL REFERENCES operations(id) ON DELETE CASCADE,
                position INTEGER NOT NULL, document TEXT NOT NULL, PRIMARY KEY (operation, position)
            )
            """,
            "CREATE INDEX operations_by_collection ON operations (connection, database, collection)",
            #"INSERT INTO operations VALUES (1, 'c', 'db', 'users', 'delete', 1700000000, '{"_id":{"$numberInt":"1"}}')"#,
            #"INSERT INTO documents VALUES (1, 0, '{"_id":{"$numberInt":"1"},"n":{"$numberLong":"5"},"t":{"$date":{"$numberLong":"-1500"}}}')"#,
        ])

        let journal = try Journal(url: journalURL)
        XCTAssertEqual(try sqliteValue(journalURL, "PRAGMA user_version"), "2")
        let old = try XCTUnwrap(journal.operations(connection: "c").first)
        XCTAssertEqual(old.status, "unknown")
        XCTAssertNil(old.author, "written by the user before authors existed")
        XCTAssertEqual(old.filter.makeData(), (["_id": Int32(1)] as Document).makeData())
        var expected = Document()
        expected["_id"] = Int32(1)
        expected["n"] = Int(5)
        expected["t"] = Date(timeIntervalSince1970: -1.5)
        XCTAssertEqual(try journal.documents(operation: 1).map { $0.makeData() }, [expected.makeData()])

        let new = try journal.record(
            connection: "c", database: "db", collection: "users", kind: "update",
            filter: ["_id": Int32(2)], documents: [everyType()]
        )
        XCTAssertEqual(try journal.documents(operation: new).map { $0.makeData() }, [everyType().makeData()])
        XCTAssertEqual(try journal.operations(connection: "c").map(\.status), ["pending", "unknown"])
    }

    func testJournalDocumentsReturnsRawBSON() async throws {
        var document = Document()
        document["z"] = Int(5)
        document["a"] = 2.0
        let id = try Journal(url: journalURL).record(
            connection: "c", database: "db", collection: "c", kind: "replace", filter: [:], documents: [document]
        )
        let engine = SwiftEngine(journalURL: journalURL)
        let read = try await call(engine, "journal.documents", ["operation": Int(id)]) as? [String: Any]
        let bson = try XCTUnwrap(read?["bson"] as? [String])
        let restored = Document(data: try XCTUnwrap(Data(base64Encoded: bson[0])))
        XCTAssertEqual(restored.makeData(), document.makeData())
        XCTAssertEqual(restored.keys, ["z", "a"])
        XCTAssertTrue(restored["z"] is Int)
        XCTAssertEqual((read?["documents"] as? [[String: Any]])?.count, 1)

        await assertFailure(engine, "journal.documents", ["operation": Double.nan], "operation manquant")
        await assertFailure(engine, "journal.documents", ["operation": 1.5], "operation manquant")
    }

    func testFileIsPrivateAndOutOfBackups() throws {
        _ = try Journal(url: journalURL)
        XCTAssertEqual(try mode(journalURL.path), 0o600)
        XCTAssertEqual(try journalURL.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)

        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: journalURL.path)
        let journal = try Journal(url: journalURL)
        try journal.record(connection: "c", database: "d", collection: "c", kind: "delete", filter: [:], documents: [])
        XCTAssertEqual(try mode(journalURL.path), 0o600)
    }

    func testReadOnlyFileRefusesRecord() throws {
        _ = try Journal(url: journalURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: journalURL.path)
        let journal = try Journal(url: journalURL)
        XCTAssertThrowsError(
            try journal.record(connection: "c", database: "d", collection: "c", kind: "delete", filter: [:], documents: [])
        ) { error in
            XCTAssertTrue(error.localizedDescription.hasPrefix("journal indisponible"), error.localizedDescription)
        }
        XCTAssertTrue(try journal.operations(connection: "c").isEmpty)
    }

    func testLockedFileIsWaitedFor() throws {
        let journal = try Journal(url: journalURL)
        let other = Connection()
        XCTAssertEqual(sqlite3_open(journalURL.path, &other.handle), SQLITE_OK)
        defer { sqlite3_close(other.handle) }
        XCTAssertEqual(sqlite3_exec(other.handle, "BEGIN IMMEDIATE", nil, nil, nil), SQLITE_OK)
        let released = expectation(description: "released")
        // A thread of its own: on a busy CI runner, the global queue's threads were all taken by other tests and
        // the release never came within the journal's 5 s wait.
        let releaser = Thread {
            Thread.sleep(forTimeInterval: 0.3)
            sqlite3_exec(other.handle, "COMMIT", nil, nil, nil)
            released.fulfill()
        }
        releaser.start()

        let started = Date()
        try journal.record(connection: "c", database: "d", collection: "c", kind: "delete", filter: [:], documents: [])
        XCTAssertGreaterThan(Date().timeIntervalSince(started), 0.2)
        wait(for: [released], timeout: 5)
        XCTAssertEqual(try journal.operations(connection: "c").count, 1)
    }

    func testCorruptFileGivesItsPathAndTheWayOut() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data(repeating: 0x41, count: 4096).write(to: journalURL)
        XCTAssertThrowsError(try Journal(url: journalURL)) { error in
            let message = error.localizedDescription
            XCTAssertTrue(message.hasPrefix("journal indisponible : fichier corrompu"), message)
            XCTAssertTrue(message.contains(journalURL.path), message)
            XCTAssertTrue(message.contains("renommez-le"), message)
        }
    }

    func testJournalMovedAsideIsReplacedWithoutLosingIt() async throws {
        let engine = SwiftEngine(journalURL: journalURL)
        _ = try await call(engine, "journal.operations", ["connection": "c"])
        try Journal(url: journalURL).record(
            connection: "c", database: "d", collection: "c", kind: "delete", filter: [:], documents: [["n": Int32(1)]]
        )
        let aside = directory.appendingPathComponent("aside.sqlite")
        try FileManager.default.moveItem(at: journalURL, to: aside)

        let listed = try await call(engine, "journal.operations", ["connection": "c"]) as? [String: Any]
        XCTAssertEqual((listed?["operations"] as? [Any])?.count, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: journalURL.path))
        XCTAssertEqual(try Journal(url: aside).operations(connection: "c").count, 1)
    }

    func testIdWithOperatorIsRefusedBeforeAnything() async {
        let engine = SwiftEngine(journalURL: journalURL)
        let base: [String: Any] = ["connection": "a", "database": "d", "collection": "c"]
        let writes: [(String, [String: Any])] = [
            ("documents.update", ["set": ["x": 1]]),
            ("documents.replace", ["document": ["x": 1]]),
            ("documents.delete", [:]),
        ]
        for (method, extra) in writes {
            for id: Any in [["$gt": 1], ["a": ["$ne": 1]], [["b": ["$in": [1]]]]] as [Any] {
                let params = base.merging(extra) { $1 }.merging(["id": id]) { $1 }
                await assertFailure(engine, method, params, "id invalide : opérateur $ refusé")
            }
            let wrapped = base.merging(extra) { $1 }.merging(["id": ["$oid": "507f1f77bcf86cd799439011"]]) { $1 }
            await assertFailure(engine, method, wrapped, "aucune connexion")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: journalURL.path))
    }

    func testJournalMethodsWithoutJournal() async {
        do {
            _ = try await call(SwiftEngine(journalURL: nil), "journal.operations", ["connection": "a"])
            XCTFail("should fail")
        } catch {
            XCTAssertEqual(error.localizedDescription, "journal indisponible")
        }
    }

    // MARK: - Live Mongo (MONGO_TEST_URI)

    func testDeleteLeavesExactImageAndFailedJournalBlocksWrite() async throws {
        guard let uri = ProcessInfo.processInfo.environment["MONGO_TEST_URI"] else {
            throw XCTSkip("MONGO_TEST_URI not set")
        }
        let name = "lucarne_test_\(UUID().uuidString.prefix(8))"
        let cluster = try await MongoCluster(connectingTo: ConnectionSettings(uri))
        let collection = cluster[name]["c"]
        do {
            try await collection.insert(everyType())
            let stored = try await collection.find(["_id": everyType()["_id"]!]).drain()
            XCTAssertEqual(stored.count, 1)
            let id: [String: Any] = ["$oid": "507f1f77bcf86cd799439011"]
            let target: [String: Any] = ["connection": "fav", "database": name, "collection": "c", "id": id]

            // Above the cap, nothing is journaled nor deleted.
            let capped = SwiftEngine(journalURL: journalURL, journalLimit: 0)
            _ = try await call(capped, "connections.connect", ["connection": "fav", "uri": uri])
            await assertFailure(capped, "documents.delete", target, "1 documents concernés, au-delà du plafond du journal (0) : écriture refusée")
            _ = try await call(capped, "connections.disconnect", ["connection": "fav"])
            let journalAfterCap = try Journal(url: journalURL)
            XCTAssertTrue(try journalAfterCap.operations(connection: "fav").isEmpty)

            // A read-only journal blocks the delete.
            try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: journalURL.path)
            let blocked = SwiftEngine(journalURL: journalURL)
            _ = try await call(blocked, "connections.connect", ["connection": "fav", "uri": uri])
            do {
                _ = try await call(blocked, "documents.delete", target)
                XCTFail("delete should fail")
            } catch {
                XCTAssertTrue(error.localizedDescription.hasPrefix("journal indisponible"), error.localizedDescription)
            }
            _ = try await call(blocked, "connections.disconnect", ["connection": "fav"])
            let stillThere = try await collection.count()
            XCTAssertEqual(stillThere, 1)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: journalURL.path)

            // A writable journal keeps the exact image of the deleted document.
            let engine = SwiftEngine(journalURL: journalURL)
            _ = try await call(engine, "connections.connect", ["connection": "fav", "uri": uri])
            let deleted = try await call(engine, "documents.delete", target) as? [String: Any]
            XCTAssertEqual(deleted?["deletedCount"] as? Int, 1)
            let remaining = try await collection.count()
            XCTAssertEqual(remaining, 0)

            let listed = try await call(engine, "journal.operations", ["connection": "fav", "database": name]) as? [String: Any]
            let operations = listed?["operations"] as? [[String: Any]]
            XCTAssertEqual(operations?.count, 1)
            XCTAssertEqual(operations?.first?["kind"] as? String, "delete")
            XCTAssertEqual(operations?.first?["documentCount"] as? Int, 1)
            XCTAssertEqual(operations?.first?["status"] as? String, "applied")
            let read = try await call(engine, "journal.documents", ["operation": operations?.first?["id"] as Any]) as? [String: Any]
            XCTAssertEqual((read?["documents"] as? [[String: Any]])?.first?["zeta"] as? String, everyType()["zeta"] as? String)

            let journaled = try Journal(url: journalURL)
            let operation = try XCTUnwrap(journaled.operations(connection: "fav").first)
            XCTAssertEqual(try journaled.documents(operation: operation.id).map { $0.makeData() }, [stored[0].makeData()])
            _ = try await call(engine, "connections.disconnect", ["connection": "fav"])

            try await cluster[name].drop()
        } catch {
            try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: journalURL.path)
            try? await cluster[name].drop()
            await cluster.disconnect()
            throw error
        }
        await cluster.disconnect()
    }

    func testRefusedWriteIsSettledFailed() async throws {
        guard let uri = ProcessInfo.processInfo.environment["MONGO_TEST_URI"] else {
            throw XCTSkip("MONGO_TEST_URI not set")
        }
        let name = "lucarne_test_\(UUID().uuidString.prefix(8))"
        let cluster = try await MongoCluster(connectingTo: ConnectionSettings(uri))
        let engine = SwiftEngine(journalURL: journalURL)
        do {
            try await cluster[name]["c"].insert(["_id": Int32(1), "n": Int32(1)])
            _ = try await call(engine, "connections.connect", ["connection": "fav", "uri": uri])
            let target: [String: Any] = ["connection": "fav", "database": name, "collection": "c", "id": 1]
            // An empty field name is a write error on the server.
            _ = try? await call(engine, "documents.update", target.merging(["set": ["": 2]]) { $1 })
            _ = try await call(engine, "documents.update", target.merging(["set": ["n": 3]]) { $1 })

            let journal = try Journal(url: journalURL)
            XCTAssertEqual(try journal.operations(connection: "fav").map(\.status), ["applied", "failed"])
            _ = try await call(engine, "connections.disconnect", ["connection": "fav"])
            try await cluster[name].drop()
        } catch {
            try? await cluster[name].drop()
            await cluster.disconnect()
            throw error
        }
        await cluster.disconnect()
    }

    // MARK: - Helpers

    private final class Connection {
        var handle: OpaquePointer?
    }

    private func sqlite(_ url: URL, _ statements: [String]) throws {
        var db: OpaquePointer?
        guard sqlite3_open(url.path, &db) == SQLITE_OK else { throw XCTSkip("sqlite3_open") }
        defer { sqlite3_close(db) }
        for statement in statements {
            let status = sqlite3_exec(db, statement, nil, nil, nil)
            XCTAssertEqual(status, SQLITE_OK, String(cString: sqlite3_errmsg(db)))
        }
    }

    private func sqliteValue(_ url: URL, _ sql: String) throws -> String? {
        var db: OpaquePointer?
        guard sqlite3_open(url.path, &db) == SQLITE_OK else { return nil }
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW, let text = sqlite3_column_text(statement, 0) else { return nil }
        return String(cString: text)
    }

    private func mode(_ path: String) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: path)
        return (attributes[.posixPermissions] as? NSNumber)?.intValue ?? -1
    }

    private func call(_ engine: SwiftEngine, _ method: String, _ params: [String: Any]) async throws -> Any {
        try await withCheckedThrowingContinuation { continuation in
            engine.request(method: method, params: params) { continuation.resume(with: $0) }
        }
    }

    private func assertFailure(
        _ engine: SwiftEngine,
        _ method: String,
        _ params: [String: Any],
        _ message: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        do {
            _ = try await call(engine, method, params)
            XCTFail("\(method) should fail", file: file, line: line)
        } catch {
            XCTAssertEqual(error.localizedDescription, message, file: file, line: line)
        }
    }
}
