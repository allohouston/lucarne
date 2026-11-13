import BSON
import MongoClient
import MongoKitten
import XCTest
@testable import Engine

final class ClipboardTests: XCTestCase {
    func testPastedTextIsParsedInOrderWithTypes() throws {
        let documents = try SwiftEngine.pastedDocuments("""
        [{"_id":{"$numberLong":"5"},"b":{"$numberInt":"1"},"a":{"$date":{"$numberLong":"0"}}}, { name: 'no id' }]
        """)
        XCTAssertEqual(documents.count, 2)
        XCTAssertEqual(documents[0]["_id"] as? Int, 5)
        XCTAssertEqual(documents[0].keys, ["_id", "b", "a"])
        XCTAssertEqual(documents[0]["b"] as? Int32, 1)
        XCTAssertTrue(documents[1]["_id"] is ObjectId)
        XCTAssertEqual(documents[1].keys, ["_id", "name"])
        XCTAssertEqual(try SwiftEngine.pastedDocuments("{ x: 1 }").count, 1)
    }

    func testPastedTextIsRefusedWhenAmbiguous() {
        let cases: [(String, String)] = [
            ("[]", "presse-papiers : aucun document"),
            ("[1]", "presse-papiers : l’élément 1 n’est pas un document"),
            ("[{_id: 1}, {_id: 1}]", "presse-papiers : _id en double, élément 2"),
            ("{ a: ", "presse-papiers illisible : unexpected end of input (position 4)"),
        ]
        for (text, message) in cases {
            XCTAssertThrowsError(try SwiftEngine.pastedDocuments(text), text) { XCTAssertEqual($0.localizedDescription, message) }
        }
    }

    // MARK: - Temporary mongod

    func testCopyBetweenConnectionsKeepsTypesOnTemporaryMongod() async throws {
        let mongod = try await TemporaryMongod.start()
        var failure: Error?
        do {
            try await copyBetweenConnections(mongod: mongod)
        } catch {
            failure = error
        }
        mongod.stop()
        if let failure { throw failure }
    }

    private func copyBetweenConnections(mongod: TemporaryMongod) async throws {
        let uri = "mongodb://127.0.0.1:\(mongod.port)"
        let direct = try await MongoCluster(connectingTo: ConnectionSettings(uri))
        defer { Task { await direct.disconnect() } }
        let at = Date(timeIntervalSince1970: 1_700_000_000.25)
        let originals: [Document] = [
            ["_id": ObjectId(), "long": 5, "int": Int32(5), "double": 2.0, "at": at, "nested": ["z": 1, "a": 2] as Document],
            ["_id": 42, "label": "second"],
        ]
        _ = try await direct["source"]["c"].insertMany(originals)
        let engine = SwiftEngine(journalURL: mongod.directory.appendingPathComponent("journal.sqlite"))
        _ = try await call(engine, "connections.connect", ["connection": "prod", "uri": uri])
        _ = try await call(engine, "connections.connect", ["connection": "local", "uri": uri])
        let source: [String: Any] = ["connection": "prod", "database": "source", "collection": "c"]
        let target: [String: Any] = ["connection": "local", "database": "target", "collection": "c"]

        // The app holds relaxed `_id`s, as the table shows them.
        let shown = try await call(engine, "documents.find", source.merging(["sort": ["_id": 1]]) { $1 }) as? [String: Any]
        let ids = (shown?["documents"] as? [[String: Any]] ?? []).compactMap { $0["_id"] }.reversed()
        let copied = try await call(engine, "documents.canonical", source.merging(["ids": Array(ids)]) { $1 }) as? [String: Any]
        XCTAssertEqual(copied?["count"] as? Int, 2)
        let text = try XCTUnwrap(copied?["text"] as? String)
        XCTAssertTrue(text.contains("\"long\":{\"$numberLong\":\"5\"},\"int\":{\"$numberInt\":\"5\"}"), text)

        let check = try await call(engine, "documents.paste", target.merging(["text": text, "mode": "check"]) { $1 }) as? [String: Any]
        XCTAssertEqual(check?["count"] as? Int, 2)
        XCTAssertEqual(check?["existing"] as? Int, 0)
        let inserted = try await call(engine, "documents.paste", target.merging(["text": text, "mode": "skip"]) { $1 }) as? [String: Any]
        XCTAssertEqual(inserted?["inserted"] as? Int, 2)

        let pasted = try await direct["target"]["c"].find().sort(["label": 1]).drain()
        let first = try XCTUnwrap(pasted.first { $0["_id"] is ObjectId })
        XCTAssertEqual(first["long"] as? Int, 5)
        XCTAssertEqual(first["int"] as? Int32, 5)
        XCTAssertEqual(first["double"] as? Double, 2.0)
        XCTAssertEqual((first["at"] as? Date)?.timeIntervalSince1970, at.timeIntervalSince1970)
        XCTAssertEqual((first["nested"] as? Document)?.keys, ["z", "a"])

        _ = try await direct["target"]["c"].updateOne(where: ["_id": 42], to: ["$set": ["label": "changed"]])
        let again = try await call(engine, "documents.paste", target.merging(["text": text, "mode": "skip"]) { $1 }) as? [String: Any]
        XCTAssertEqual(again?["inserted"] as? Int, 0)
        XCTAssertEqual(again?["skipped"] as? Int, 2)
        let changed = try await direct["target"]["c"].findOne(["_id": 42])
        XCTAssertEqual(changed?["label"] as? String, "changed")

        let replaced = try await call(engine, "documents.paste", target.merging(["text": text, "mode": "replace"]) { $1 }) as? [String: Any]
        XCTAssertEqual(replaced?["replaced"] as? Int, 2)
        XCTAssertEqual(replaced?["inserted"] as? Int, 0)
        let restored = try await direct["target"]["c"].findOne(["_id": 42])
        XCTAssertEqual(restored?["label"] as? String, "second")
        let operations = try await call(engine, "journal.operations", ["connection": "local"]) as? [String: Any]
        let paste = (operations?["operations"] as? [[String: Any]])?.first
        XCTAssertEqual(paste?["kind"] as? String, "paste")
        XCTAssertEqual(paste?["documentCount"] as? Int, 2)

        _ = try await call(engine, "connections.connect", ["connection": "ro", "uri": uri, "readOnly": true])
        do {
            _ = try await call(engine, "documents.paste", ["connection": "ro", "database": "target", "collection": "c", "text": text, "mode": "skip"])
            XCTFail("a read-only connection must refuse a paste")
        } catch {
            XCTAssertEqual(error.localizedDescription, "lecture seule")
        }
    }

    private func call(_ engine: SwiftEngine, _ method: String, _ params: [String: Any]) async throws -> Any {
        try await withCheckedThrowingContinuation { continuation in
            engine.request(method: method, params: params) { continuation.resume(with: $0) }
        }
    }
}
