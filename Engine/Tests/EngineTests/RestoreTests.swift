import BSON
import MongoClient
import MongoKitten
import XCTest
@testable import Engine

final class RestoreTests: XCTestCase {
    func testHandlesRestore() {
        XCTAssertTrue(SwiftEngine(journalURL: nil).handles("journal.restore"))
    }

    func testRestoreRequestsAreCheckedBeforeAnything() async {
        let engine = SwiftEngine(journalURL: nil)
        await assertFailure(engine, ["operation": 1], "connection manquant")
        await assertFailure(engine, ["connection": "a"], "operation manquant")
        await assertFailure(engine, ["connection": "a", "operation": 1], "journal indisponible")
    }

    // MARK: - Temporary mongod

    func testRestoreOnTemporaryMongod() async throws {
        let mongod = try await TemporaryMongod.start()
        var failure: Error?
        do {
            try await restores(mongod: mongod)
        } catch {
            failure = error
        }
        mongod.stop()
        if let failure { throw failure }
    }

    private func restores(mongod: TemporaryMongod) async throws {
        let uri = "mongodb://127.0.0.1:\(mongod.port)"
        let direct = try await MongoCluster(connectingTo: ConnectionSettings(uri))
        defer { Task { await direct.disconnect() } }
        let journalURL = mongod.directory.appendingPathComponent("journal.sqlite")

        try await deleteManyThenRestore(direct, uri, journalURL)
        try await updateManyThenRestore(direct, uri, journalURL)
        try await singleDocument(direct, uri, journalURL)
        try await readOnlyAndUnknownOperations(direct, uri, journalURL)
    }

    /// 10 documents deleted, then all back: the same bytes, `Int64`, `Decimal128` and `Date` included.
    private func deleteManyThenRestore(_ direct: MongoCluster, _ uri: String, _ journalURL: URL) async throws {
        let collection = direct["restore_delete"]["c"]
        try await seed(collection)
        let before = try await collection.find().sort(["n": 1]).drain()
        XCTAssertEqual(before.count, 10)
        let engine = SwiftEngine(journalURL: journalURL)
        _ = try await call(engine, "connections.connect", ["connection": "d", "uri": uri])
        let target: [String: Any] = ["connection": "d", "database": "restore_delete", "collection": "c"]

        _ = try await call(engine, "documents.deleteMany", target.merging(["filter": [:]]) { $1 })
        try await assertCount(collection, [:], 0)
        let journal = try Journal(url: journalURL)
        let deletion = try XCTUnwrap(journal.operations(connection: "d").first)
        XCTAssertEqual(deletion.kind, "deleteMany")

        let reply = try await call(engine, "journal.restore", ["connection": "d", "operation": Int(deletion.id)]) as? [String: Any]
        XCTAssertEqual(reply?["restored"] as? Int, 10)
        XCTAssertEqual(reply?["upserted"] as? Int, 10)
        let after = try await collection.find().sort(["n": 1]).drain()
        XCTAssertEqual(after.map { $0.makeData() }, before.map { $0.makeData() })
        XCTAssertEqual(after.first?["big"] as? Int, 1 << 40)
        XCTAssertNotNil(after.first?["price"] as? Decimal128)
        XCTAssertNotNil(after.first?["when"] as? Date)

        // Nothing was there to put in the journal, and the restore ran again does not duplicate anything.
        XCTAssertEqual(try journal.operations(connection: "d").count, 1)
        let again = try await call(engine, "journal.restore", ["connection": "d", "operation": Int(deletion.id)]) as? [String: Any]
        XCTAssertEqual(again?["restored"] as? Int, 10)
        XCTAssertEqual(again?["upserted"] as? Int, 0)
        try await assertCount(collection, [:], 10)
        _ = try await call(engine, "connections.disconnect", ["connection": "d"])
    }

    /// Updated documents get their old values back, and the restore is journaled with the state it replaced.
    private func updateManyThenRestore(_ direct: MongoCluster, _ uri: String, _ journalURL: URL) async throws {
        let collection = direct["restore_update"]["c"]
        try await seed(collection)
        let before = try await collection.find().sort(["n": 1]).drain()
        let engine = SwiftEngine(journalURL: journalURL)
        _ = try await call(engine, "connections.connect", ["connection": "u", "uri": uri])
        let target: [String: Any] = ["connection": "u", "database": "restore_update", "collection": "c"]

        _ = try await call(engine, "documents.updateMany", target.merging([
            "filter": [:], "update": ["$set": ["big": 0, "extra": true], "$unset": ["price": ""]],
        ]) { $1 })
        let updated = try await collection.find().sort(["n": 1]).drain()
        XCTAssertNotEqual(updated.map { $0.makeData() }, before.map { $0.makeData() })
        let journal = try Journal(url: journalURL)
        let update = try XCTUnwrap(journal.operations(connection: "u").first)

        let reply = try await call(engine, "journal.restore", ["connection": "u", "operation": Int(update.id)]) as? [String: Any]
        XCTAssertEqual(reply?["restored"] as? Int, 10)
        XCTAssertEqual(reply?["upserted"] as? Int, 0)
        let after = try await collection.find().sort(["n": 1]).drain()
        XCTAssertEqual(after.map { $0.makeData() }, before.map { $0.makeData() })

        let restore = try XCTUnwrap(journal.operations(connection: "u").first)
        XCTAssertNotEqual(restore.id, update.id)
        XCTAssertEqual(restore.kind, "restore")
        XCTAssertEqual(restore.status, "applied")
        XCTAssertEqual(restore.documentCount, 10)
        XCTAssertEqual(restore.database, "restore_update")
        XCTAssertEqual(restore.collection, "c")
        let images = try journal.documents(operation: restore.id).sorted { ($0["n"] as? Int ?? 0) < ($1["n"] as? Int ?? 0) }
        XCTAssertEqual(images.map { $0.makeData() }, updated.map { $0.makeData() })

        // Restoring the restore goes back to the updated state.
        _ = try await call(engine, "journal.restore", ["connection": "u", "operation": Int(restore.id)])
        let undone = try await collection.find().sort(["n": 1]).drain()
        XCTAssertEqual(undone.map { $0.makeData() }, updated.map { $0.makeData() })
        _ = try await call(engine, "connections.disconnect", ["connection": "u"])
    }

    /// Only the document asked for, named by the `_id` that `journal.documents` shows.
    private func singleDocument(_ direct: MongoCluster, _ uri: String, _ journalURL: URL) async throws {
        let collection = direct["restore_single"]["c"]
        try await seed(collection)
        let before = try await collection.find().sort(["n": 1]).drain()
        let engine = SwiftEngine(journalURL: journalURL)
        _ = try await call(engine, "connections.connect", ["connection": "s", "uri": uri])
        let target: [String: Any] = ["connection": "s", "database": "restore_single", "collection": "c"]
        _ = try await call(engine, "documents.deleteMany", target.merging(["filter": [:]]) { $1 })
        let operation = try XCTUnwrap(Journal(url: journalURL).operations(connection: "s").first)

        let shown = try await call(engine, "journal.documents", ["operation": Int(operation.id)]) as? [String: Any]
        let documents = try XCTUnwrap(shown?["documents"] as? [[String: Any]])
        let third = try XCTUnwrap(documents.first { $0["n"] as? Int == 3 })
        let reply = try await call(engine, "journal.restore", [
            "connection": "s", "operation": Int(operation.id), "ids": [third["_id"] as Any],
        ]) as? [String: Any]
        XCTAssertEqual(reply?["restored"] as? Int, 1)
        XCTAssertEqual(reply?["upserted"] as? Int, 1)
        let after = try await collection.find().drain()
        XCTAssertEqual(after.map { $0.makeData() }, before.filter { $0["n"] as? Int == 3 }.map { $0.makeData() })

        await assertFailure(
            engine,
            ["connection": "s", "operation": Int(operation.id), "ids": [["$oid": "507f1f77bcf86cd799439011"]]],
            "document absent de l’opération"
        )
        await assertFailure(engine, ["connection": "s", "operation": Int(operation.id), "ids": []], "aucun document à restaurer")
        try await assertCount(collection, [:], 1)

        // An `Int64` `_id` is shown as a plain number: that is enough to name it, and it comes back as an `Int64`.
        let numbers = direct["restore_single"]["numbers"]
        try await numbers.insertMany([["_id": 1, "n": 1], ["_id": 2, "n": 2]] as [Document])
        let expected = try await numbers.find(["_id": 2]).drain().map { $0.makeData() }
        let numbersTarget = target.merging(["collection": "numbers"]) { $1 }
        _ = try await call(engine, "documents.deleteMany", numbersTarget.merging(["filter": [:]]) { $1 })
        let deletion = try XCTUnwrap(Journal(url: journalURL).operations(connection: "s", collection: "numbers").first)
        _ = try await call(engine, "journal.restore", ["connection": "s", "operation": Int(deletion.id), "ids": [2]])
        let restored = try await numbers.find().drain()
        XCTAssertEqual(restored.map { $0.makeData() }, expected)
        XCTAssertTrue(restored.first?["_id"] is Int)
        _ = try await call(engine, "connections.disconnect", ["connection": "s"])
    }

    private func readOnlyAndUnknownOperations(_ direct: MongoCluster, _ uri: String, _ journalURL: URL) async throws {
        let collection = direct["restore_readonly"]["c"]
        try await seed(collection)
        let writer = SwiftEngine(journalURL: journalURL)
        _ = try await call(writer, "connections.connect", ["connection": "r", "uri": uri])
        _ = try await call(writer, "documents.deleteMany", [
            "connection": "r", "database": "restore_readonly", "collection": "c", "filter": [:],
        ])
        let journal = try Journal(url: journalURL)
        let operation = try XCTUnwrap(journal.operations(connection: "r").first)
        let operations = try journal.operations(connection: "r").count

        let engine = SwiftEngine(journalURL: journalURL)
        _ = try await call(engine, "connections.connect", ["connection": "r", "uri": uri, "readOnly": true])
        await assertFailure(engine, ["connection": "r", "operation": Int(operation.id)], "lecture seule")
        try await assertCount(collection, [:], 0)
        XCTAssertEqual(try journal.operations(connection: "r").count, operations)

        // An operation of another connection is not found, nor is one that does not exist.
        _ = try await call(engine, "connections.connect", ["connection": "other", "uri": uri])
        await assertFailure(engine, ["connection": "other", "operation": Int(operation.id)], "opération introuvable")
        await assertFailure(engine, ["connection": "r", "operation": 9999], "opération introuvable")
        try await assertCount(collection, [:], 0)
        _ = try await call(engine, "connections.disconnect", ["connection": "r"])
        _ = try await call(engine, "connections.disconnect", ["connection": "other"])
        _ = try await call(writer, "connections.disconnect", ["connection": "r"])
    }

    // MARK: - Helpers

    /// Ten documents with an `ObjectId` as `_id`, an `Int64`, a `Decimal128` and a `Date`.
    private func seed(_ collection: MongoCollection) async throws {
        var documents: [Document] = []
        for index in 1 ... 10 {
            var document = Document()
            document["_id"] = ObjectId()
            document["n"] = index
            document["big"] = (1 << 40) * index
            document["small"] = Int32(index)
            document["price"] = try EJSON.document(from: ["d": ["$numberDecimal": "\(index).10"]])["d"]
            document["when"] = Date(timeIntervalSince1970: 1_700_000_000.123 + Double(index))
            document["tags"] = ["x", Int32(index)] as Document
            documents.append(document)
        }
        try await collection.insertMany(documents)
    }

    private func assertCount(
        _ collection: MongoCollection,
        _ filter: Document,
        _ expected: Int,
        line: UInt = #line
    ) async throws {
        let count = try await collection.count(filter)
        XCTAssertEqual(count, expected, line: line)
    }

    private func call(_ engine: SwiftEngine, _ method: String, _ params: [String: Any]) async throws -> Any {
        try await withCheckedThrowingContinuation { continuation in
            engine.request(method: method, params: params) { continuation.resume(with: $0) }
        }
    }

    private func assertFailure(
        _ engine: SwiftEngine,
        _ params: [String: Any],
        _ message: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        do {
            _ = try await call(engine, "journal.restore", params)
            XCTFail("journal.restore should fail", file: file, line: line)
        } catch {
            XCTAssertEqual(error.localizedDescription, message, file: file, line: line)
        }
    }
}
