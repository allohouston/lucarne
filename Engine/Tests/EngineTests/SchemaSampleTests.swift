import BSON
import XCTest
@testable import Engine

final class SchemaSampleTests: XCTestCase {
    private let documents: [Document] = [
        ["_id": ObjectId(), "name": "Ann", "age": Int32(30), "createdAt": Date(), "address": ["city": "Lyon"] as Document,
         "items": [["sku": "a", "qty": Int32(1)] as Document] as Document],
        ["_id": ObjectId(), "name": "Bob", "age": 41.5, "createdAt": Date(), "address": ["city": "Paris", "zip": "75001"] as Document],
        ["_id": ObjectId(), "name": Null(), "age": Int32(25), "items": [["sku": "b"] as Document, ["sku": "c"] as Document] as Document],
    ]

    func testPathsAndDominantTypes() {
        let fields = SchemaAnalysis.analyze(documents)
        let dominant = Dictionary(uniqueKeysWithValues: fields.map { ($0.path, SchemaAnalysis.dominantType($0.types)) })
        XCTAssertEqual(fields.map(\.path), ["_id", "name", "age", "createdAt", "address", "address.city", "items", "items.sku", "items.qty", "address.zip"])
        XCTAssertEqual(dominant["_id"], "objectId")
        XCTAssertEqual(dominant["name"], "string")
        XCTAssertEqual(dominant["age"], "int")
        XCTAssertEqual(dominant["createdAt"], "date")
        XCTAssertEqual(dominant["address"], "object")
        XCTAssertEqual(dominant["address.city"], "string")
        XCTAssertEqual(dominant["items"], "array")
        XCTAssertEqual(dominant["items.qty"], "int")
        XCTAssertEqual(SchemaAnalysis.dominantType(["null": 3]), "null")
        XCTAssertNil(SchemaAnalysis.dominantType([:]))
    }

    func testSampleOnAServer() async throws {
        let mongod = try await TemporaryMongod.start()
        var failure: Error?
        do {
            let engine = SwiftEngine(journalURL: nil)
            _ = try await call(engine, "connections.connect", ["connection": "c", "uri": "mongodb://127.0.0.1:\(mongod.port)"])
            let target: [String: Any] = ["connection": "c", "database": "sample", "collection": "c"]
            for index in 0 ..< 250 {
                let document: [String: Any] = ["_id": index, "n": index % 3 == 0 ? 1.5 : index, "tags": [["k": "x"]]]
                _ = try await call(engine, "documents.insert", target.merging(["document": document]) { $1 })
            }
            let reply = try await call(engine, "schema.sample", target) as? [String: Any]
            let fields = reply?["fields"] as? [String: [String: Int]] ?? [:]
            XCTAssertEqual(reply?["order"] as? [String], ["_id", "n", "tags", "tags.k"])
            XCTAssertEqual(fields["_id"]?.values.reduce(0, +), 200)
            XCTAssertEqual(fields["tags.k"], ["string": 200])
            XCTAssertEqual(fields["n"].flatMap(SchemaAnalysis.dominantType), "int")
            // The builder's live count, bounded in time.
            let counted = try await call(engine, "documents.count", target.merging(["filter": ["_id": ["$gte": 200]], "maxTimeMS": 2000]) { $1 })
            XCTAssertEqual((counted as? [String: Any])?["count"] as? Int, 50)
        } catch {
            failure = error
        }
        mongod.stop()
        if let failure { throw failure }
    }

    private func call(_ engine: SwiftEngine, _ method: String, _ params: [String: Any]) async throws -> Any {
        try await withCheckedThrowingContinuation { continuation in
            engine.request(method: method, params: params) { continuation.resume(with: $0) }
        }
    }
}
