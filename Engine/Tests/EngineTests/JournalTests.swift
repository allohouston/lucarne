import BSON
import MongoClient
import MongoKitten
import NIOCore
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

    // MARK: - Canonical EJSON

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

    func testCanonicalRoundTripKeepsTypesAndOrder() throws {
        let original = everyType()
        let text = try EJSON.canonicalText(from: original)
        let restored = try EJSON.document(fromCanonicalText: text)
        XCTAssertEqual(restored.makeData(), original.makeData())
        XCTAssertEqual(restored.keys, original.keys)
        XCTAssertEqual((restored["nested"] as? Document)?.keys, ["z", "a"])
    }

    func testCanonicalText() throws {
        var document = Document()
        document["b"] = Int32(1)
        document["a"] = Int(2)
        document["d"] = 1.0
        document["t"] = Date(timeIntervalSince1970: 1)
        document["l"] = ["x", Null()] as Document
        XCTAssertEqual(
            try EJSON.canonicalText(from: document),
            #"{"b":{"$numberInt":"1"},"a":{"$numberLong":"2"},"d":{"$numberDouble":"1.0"},"#
                + #""t":{"$date":{"$numberLong":"1000"}},"l":["x",null]}"#
        )
    }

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
        XCTAssertEqual(users[0].filter.makeData(), (["_id": Int32(1)] as Document).makeData())
        XCTAssertLessThan(abs(users[0].date.timeIntervalSinceNow), 60)
        XCTAssertTrue(try journal.operations(connection: "c1", database: "other").isEmpty)

        let reopened = try Journal(url: journalURL)
        let documents = try reopened.documents(operation: first)
        XCTAssertEqual(documents.map { $0.makeData() }, [everyType().makeData(), (["n": Int32(2)] as Document).makeData()])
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

    func testJournalMethodsWithoutJournal() async {
        do {
            _ = try await call(SwiftEngine(), "journal.operations", ["connection": "a"])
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
        let name = "mongoexplorer_test_\(UUID().uuidString.prefix(8))"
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
            try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: journalURL.path)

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

    // MARK: - Helpers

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
