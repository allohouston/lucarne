import BSON
import MongoClient
import MongoKitten
import SQLite3
import XCTest
@testable import Engine

final class BulkWriteTests: XCTestCase {
    func testHandlesBulkMethods() {
        let engine = SwiftEngine(journalURL: nil)
        XCTAssertTrue(engine.handles("documents.updateMany"))
        XCTAssertTrue(engine.handles("documents.deleteMany"))
    }

    func testBulkRequestsAreCheckedBeforeAnything() async {
        let engine = SwiftEngine(journalURL: nil)
        let base: [String: Any] = ["connection": "a", "database": "d", "collection": "c"]
        func update(_ extra: [String: Any]) -> [String: Any] { base.merging(extra) { $1 } }
        let operators = "update sans opérateur : un document de remplacement est refusé ($set, $unset, $inc…)"
        let cases: [(String, [String: Any], String)] = [
            ("documents.updateMany", update(["update": ["$set": ["x": 1]]]), "filter manquant"),
            ("documents.deleteMany", update([:]), "filter manquant"),
            ("documents.updateMany", update(["filter": [:]]), "update manquant"),
            ("documents.updateMany", update(["filter": [:], "update": [:]]), "update vide"),
            ("documents.updateMany", update(["filter": [:], "update": ["x": 1]]), operators),
            ("documents.updateMany", update(["filter": [:], "update": ["$set": ["x": 1], "y": 2]]), operators),
            (
                "documents.updateMany", update(["filter": [:], "update": [["$set": ["x": 1]]]]),
                "pipeline d’agrégation non pris en charge : utilisez des opérateurs ($set, $unset, $inc…)"
            ),
            ("documents.updateMany", update(["filter": [:], "update": ["$set": ["x": 1]]]), "aucune connexion"),
            ("documents.deleteMany", update(["filter": [:]]), "aucune connexion"),
        ]
        for (method, params, message) in cases {
            await assertFailure(engine, method, params, message)
        }
    }

    // MARK: - Temporary mongod

    func testBulkWritesOnTemporaryMongod() async throws {
        let mongod = try await TemporaryMongod.start()
        var failure: Error?
        do {
            try await bulkWrites(mongod: mongod)
        } catch {
            failure = error
        }
        mongod.stop()
        if let failure { throw failure }
    }

    private func bulkWrites(mongod: TemporaryMongod) async throws {
        let uri = "mongodb://127.0.0.1:\(mongod.port)"
        let direct = try await MongoCluster(connectingTo: ConnectionSettings(uri))
        defer { Task { await direct.disconnect() } }
        let journalURL = mongod.directory.appendingPathComponent("journal.sqlite")

        try await countsAndPreImages(direct, uri, journalURL)
        try await limitAndOverride(direct, uri, journalURL)
        try await readOnlyConnection(direct, uri, journalURL)
        try await lateDocumentIsNotWritten(direct, uri, journalURL)
        try await partialFailureIsReported(direct, uri, journalURL)
    }

    /// 5 documents match, 3 do not: the counts are those of the server, the journal holds the 5 images.
    private func countsAndPreImages(_ direct: MongoCluster, _ uri: String, _ journalURL: URL) async throws {
        let collection = direct["bulk_counts"]["c"]
        try await seed(collection, matching: 5, others: 3)
        let before = try await collection.find(["group": "a"]).sort(["_id": 1]).drain()
        let engine = SwiftEngine(journalURL: journalURL)
        _ = try await call(engine, "connections.connect", ["connection": "c", "uri": uri])
        let target: [String: Any] = ["connection": "c", "database": "bulk_counts", "collection": "c"]

        let displayed = try await call(engine, "documents.count", target.merging(["filter": ["group": "a"]]) { $1 }) as? [String: Any]
        let updated = try await call(engine, "documents.updateMany", target.merging([
            "filter": ["group": "a"], "update": ["$inc": ["n": 10], "$set": ["touched": true]],
        ]) { $1 }) as? [String: Any]
        XCTAssertEqual(updated?["matchedCount"] as? Int, 5)
        XCTAssertEqual(updated?["modifiedCount"] as? Int, 5)
        XCTAssertEqual(updated?["modifiedCount"] as? Int, displayed?["count"] as? Int, "the count shown is the count written")
        try await assertCount(collection, ["touched": true], 5)
        try await assertCount(collection, ["group": "b", "touched": true], 0)

        let journal = try Journal(url: journalURL)
        var operation = try XCTUnwrap(journal.operations(connection: "c").first)
        XCTAssertEqual(operation.kind, "updateMany")
        XCTAssertEqual(operation.status, "applied")
        XCTAssertEqual(operation.documentCount, 5)
        XCTAssertEqual(operation.filter.makeData(), (["group": "a"] as Document).makeData())
        XCTAssertEqual(try sortedImages(journal, operation), before.map { $0.makeData() })

        let afterUpdate = try await collection.find(["group": "a"]).sort(["_id": 1]).drain()
        let deleted = try await call(engine, "documents.deleteMany", target.merging(["filter": ["group": "a"]]) { $1 }) as? [String: Any]
        XCTAssertEqual(deleted?["deletedCount"] as? Int, 5)
        try await assertCount(collection, [:], 3)
        operation = try XCTUnwrap(journal.operations(connection: "c").first)
        XCTAssertEqual(operation.kind, "deleteMany")
        XCTAssertEqual(operation.status, "applied")
        XCTAssertEqual(try sortedImages(journal, operation), afterUpdate.map { $0.makeData() })

        // Nothing matches: nothing is journaled, nothing is sent.
        let operations = try journal.operations(connection: "c").count
        let none = try await call(engine, "documents.deleteMany", target.merging(["filter": ["group": "none"]]) { $1 }) as? [String: Any]
        XCTAssertEqual(none?["deletedCount"] as? Int, 0)
        XCTAssertEqual(try journal.operations(connection: "c").count, operations)
        _ = try await call(engine, "connections.disconnect", ["connection": "c"])
    }

    /// Above the cap nothing is journaled nor written; with the override everything is journaled and written.
    private func limitAndOverride(_ direct: MongoCluster, _ uri: String, _ journalURL: URL) async throws {
        let collection = direct["bulk_limit"]["c"]
        try await seed(collection, matching: 5, others: 2)
        let engine = SwiftEngine(journalURL: journalURL, journalLimit: 3)
        _ = try await call(engine, "connections.connect", ["connection": "l", "uri": uri])
        let target: [String: Any] = ["connection": "l", "database": "bulk_limit", "collection": "c", "filter": ["group": "a"]]
        let update = target.merging(["update": ["$set": ["touched": true]]]) { $1 }
        let refusal = "5 documents concernés, au-delà du plafond du journal (3) : écriture refusée"

        for (method, params) in [("documents.updateMany", update), ("documents.deleteMany", target)] {
            do {
                _ = try await call(engine, method, params)
                XCTFail("\(method) should be refused")
            } catch SwiftEngineError.overJournalLimit(let count, let limit) {
                XCTAssertEqual(count, 5, method)
                XCTAssertEqual(limit, 3, method)
                XCTAssertEqual(SwiftEngineError.overJournalLimit(count: count, limit: limit).localizedDescription, refusal)
            }
        }
        try await assertCount(collection, [:], 7)
        try await assertCount(collection, ["touched": true], 0)
        XCTAssertTrue(try Journal(url: journalURL).operations(connection: "l").isEmpty)

        // Exactly at the cap is accepted.
        let atCap = try await call(engine, "documents.updateMany", update.merging(["filter": ["group": "a", "n": ["$lt": 4]]]) { $1 }) as? [String: Any]
        XCTAssertEqual(atCap?["modifiedCount"] as? Int, 3)

        // Without the journal, chosen by the user past the cap: written at once, nothing journaled.
        let journaledBefore = try Journal(url: journalURL).operations(connection: "l").count
        let unjournaled = try await call(engine, "documents.updateMany", target.merging([
            "update": ["$set": ["fast": true]], "unjournaled": true,
        ]) { $1 }) as? [String: Any]
        XCTAssertEqual(unjournaled?["modifiedCount"] as? Int, 5)
        XCTAssertEqual(unjournaled?["journaled"] as? Bool, false)
        try await assertCount(collection, ["fast": true], 5)
        XCTAssertEqual(try Journal(url: journalURL).operations(connection: "l").count, journaledBefore)

        let before = try await collection.find(["group": "a"]).sort(["_id": 1]).drain()
        let overridden = try await call(engine, "documents.updateMany", update.merging(["overrideJournalLimit": true]) { $1 }) as? [String: Any]
        XCTAssertEqual(overridden?["matchedCount"] as? Int, 5)
        XCTAssertEqual(overridden?["modifiedCount"] as? Int, 2, "3 of the 5 already had the value")
        let journal = try Journal(url: journalURL)
        var operation = try XCTUnwrap(journal.operations(connection: "l").first)
        XCTAssertEqual(operation.documentCount, 5)
        XCTAssertEqual(operation.status, "applied")
        XCTAssertEqual(try sortedImages(journal, operation), before.map { $0.makeData() })

        let deleted = try await call(engine, "documents.deleteMany", target.merging(["overrideJournalLimit": true]) { $1 }) as? [String: Any]
        XCTAssertEqual(deleted?["deletedCount"] as? Int, 5)
        operation = try XCTUnwrap(journal.operations(connection: "l").first)
        XCTAssertEqual(operation.documentCount, 5)
        try await assertCount(collection, [:], 2)
        let journaledNow = try journal.operations(connection: "l").count
        let wiped = try await call(engine, "documents.deleteMany", target.merging(["filter": [String: Any](), "unjournaled": true]) { $1 }) as? [String: Any]
        XCTAssertEqual(wiped?["deletedCount"] as? Int, 2)
        try await assertCount(collection, [:], 0)
        XCTAssertEqual(try journal.operations(connection: "l").count, journaledNow)
        _ = try await call(engine, "connections.disconnect", ["connection": "l"])
    }

    private func readOnlyConnection(_ direct: MongoCluster, _ uri: String, _ journalURL: URL) async throws {
        let collection = direct["bulk_readonly"]["c"]
        try await seed(collection, matching: 2, others: 1)
        let engine = SwiftEngine(journalURL: journalURL)
        _ = try await call(engine, "connections.connect", ["connection": "ro", "uri": uri, "readOnly": true])
        let target: [String: Any] = ["connection": "ro", "database": "bulk_readonly", "collection": "c", "filter": [:]]
        await assertFailure(engine, "documents.updateMany", target.merging(["update": ["$set": ["x": 1]]]) { $1 }, "lecture seule")
        await assertFailure(engine, "documents.deleteMany", target, "lecture seule")
        await assertFailure(engine, "documents.deleteMany", target.merging(["unjournaled": true]) { $1 }, "lecture seule")
        try await assertCount(collection, [:], 3)
        try await assertCount(collection, ["x": 1], 0)
        XCTAssertTrue(try Journal(url: journalURL).operations(connection: "ro").isEmpty)
        _ = try await call(engine, "connections.disconnect", ["connection": "ro"])
    }

    /// A document that matches after the engine read the matches is not part of the journal: it is not written.
    /// The journal file is locked to hold the engine between its read and its write.
    private func lateDocumentIsNotWritten(_ direct: MongoCluster, _ uri: String, _ journalURL: URL) async throws {
        let engine = SwiftEngine(journalURL: journalURL)
        _ = try await call(engine, "connections.connect", ["connection": "late", "uri": uri])
        for method in ["documents.updateMany", "documents.deleteMany"] {
            let name = "bulk_late_\(method.dropFirst(10))"
            let collection = direct[name]["c"]
            try await seed(collection, matching: 3, others: 1)
            var params: [String: Any] = ["connection": "late", "database": name, "collection": "c", "filter": ["group": "a"]]
            if method == "documents.updateMany" { params["update"] = ["$set": ["touched": true]] }

            var lock: OpaquePointer?
            XCTAssertEqual(sqlite3_open(journalURL.path, &lock), SQLITE_OK)
            defer { sqlite3_close(lock) }
            XCTAssertEqual(sqlite3_exec(lock, "BEGIN IMMEDIATE", nil, nil, nil), SQLITE_OK)
            let finds = try await opcounter(direct, "query")
            async let reply = call(engine, method, params)
            try await waitUntil { try await self.opcounter(direct, "query") > finds }

            try await collection.insert(["_id": 100, "group": "a", "n": 100])
            XCTAssertEqual(sqlite3_exec(lock, "COMMIT", nil, nil, nil), SQLITE_OK)
            let done = try await reply as? [String: Any]

            if method == "documents.updateMany" {
                XCTAssertEqual(done?["matchedCount"] as? Int, 3)
                XCTAssertEqual(done?["modifiedCount"] as? Int, 3)
                try await assertCount(collection, ["touched": true], 3)
                try await assertCount(collection, ["_id": 100, "touched": ["$exists": false]], 1)
            } else {
                XCTAssertEqual(done?["deletedCount"] as? Int, 3)
                try await assertCount(collection, [:], 2)
                try await assertCount(collection, ["_id": 100], 1)
            }
            let journal = try Journal(url: journalURL)
            let operation = try XCTUnwrap(journal.operations(connection: "late").first)
            XCTAssertEqual(operation.documentCount, 3)
            XCTAssertFalse(try journal.documents(operation: operation.id).contains { $0["_id"] as? Int == 100 })
        }
        _ = try await call(engine, "connections.disconnect", ["connection": "late"])
    }

    /// A unique index stops the write after some documents: the error says some may be written, the journal says `failed`.
    private func partialFailureIsReported(_ direct: MongoCluster, _ uri: String, _ journalURL: URL) async throws {
        let collection = direct["bulk_partial"]["c"]
        try await seed(collection, matching: 3, others: 0)
        var unique = CreateIndexes.Index(named: "n_unique", keys: ["n": 1])
        unique.unique = true
        try await collection.createIndexes([unique])
        let engine = SwiftEngine(journalURL: journalURL)
        _ = try await call(engine, "connections.connect", ["connection": "p", "uri": uri])
        let params: [String: Any] = [
            "connection": "p", "database": "bulk_partial", "collection": "c", "filter": ["group": "a"],
            "update": ["$set": ["n": 7]],
        ]
        do {
            _ = try await call(engine, "documents.updateMany", params)
            XCTFail("a duplicate key should stop the write")
        } catch {
            XCTAssertTrue(
                error.localizedDescription.hasPrefix("écriture interrompue : certains des 3 documents ont peut-être été écrits : "),
                error.localizedDescription
            )
        }
        try await assertCount(collection, ["n": 7], 1, "the first document was written before the error")
        XCTAssertEqual(try Journal(url: journalURL).operations(connection: "p").first?.status, "failed")
        _ = try await call(engine, "connections.disconnect", ["connection": "p"])
    }

    // MARK: - Helpers

    /// `matching` documents of group `a` (`_id` 1…), then `others` of group `b`; `n` is the `_id`.
    private func seed(_ collection: MongoCollection, matching: Int, others: Int) async throws {
        var documents: [Document] = []
        for index in 1 ... matching + others {
            documents.append(["_id": index, "group": index <= matching ? "a" : "b", "n": index, "tags": ["x", index] as Document])
        }
        try await collection.insertMany(documents)
    }

    private func assertCount(
        _ collection: MongoCollection,
        _ filter: Document,
        _ expected: Int,
        _ message: String = "",
        line: UInt = #line
    ) async throws {
        let count = try await collection.count(filter)
        XCTAssertEqual(count, expected, message, line: line)
    }

    private func sortedImages(_ journal: Journal, _ operation: Journal.Operation) throws -> [Data] {
        try journal.documents(operation: operation.id)
            .sorted { ($0["_id"] as? Int ?? 0) < ($1["_id"] as? Int ?? 0) }
            .map { $0.makeData() }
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

    private func waitUntil(_ condition: () async throws -> Bool) async throws {
        let deadline = Date().addingTimeInterval(10)
        while try await !condition() {
            guard Date() < deadline else { throw SwiftEngineError.failure("condition not met within 10 s") }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    /// `serverStatus.opcounters.<name>`: the operations the server received.
    private func opcounter(_ cluster: MongoCluster, _ name: String) async throws -> Int {
        let reply = try await cluster.next(for: .basic).execute(["serverStatus": 1], namespace: .administrativeCommand)
        let value = (try reply.getDocument()["opcounters"] as? Document)?[name]
        return try XCTUnwrap((value as? Int) ?? (value as? Int32).map(Int.init))
    }
}
