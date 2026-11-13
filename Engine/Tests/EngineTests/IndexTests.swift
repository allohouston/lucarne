import BSON
import MongoKitten
import XCTest
@testable import Engine

final class IndexTests: XCTestCase {
    func testSpecificationKeepsKeyOrderAndOptions() throws {
        let index = try SwiftEngine.indexSpecification([
            "keys": [["b", -1], ["a", 1]], "unique": true,
        ])
        let key = try XCTUnwrap(index["key"] as? Document)
        XCTAssertEqual(key.keys, ["b", "a"])
        XCTAssertEqual(key["b"] as? Int32, -1)
        XCTAssertEqual(index["name"] as? String, "b_-1_a_1")
        XCTAssertEqual(index["unique"] as? Bool, true)
        XCTAssertNil(index["expireAfterSeconds"])
    }

    func testSpecificationRefusesWhatTheServerWouldMisread() {
        let cases: [([String: Any], String)] = [
            ([:], "keys manquant"),
            (["keys": [] as [Any]], "keys manquant"),
            (["keys": [["a"]]], "keys illisible"),
            (["keys": [["a", 2]]], "direction invalide pour a : 1, -1, \"text\", \"2dsphere\", \"2d\" ou \"hashed\""),
            (["keys": [["a", 1], ["a", -1]]], "champ en double dans l’index : a"),
            (["keys": [["a", 1], ["b", 1]], "expireAfterSeconds": 60], "un index TTL porte sur un seul champ"),
            (["keys": [["a", 1]], "expireAfterSeconds": -1], "expireAfterSeconds invalide"),
        ]
        for (params, message) in cases {
            XCTAssertThrowsError(try SwiftEngine.indexSpecification(params), message) { error in
                XCTAssertEqual(error.localizedDescription, message)
            }
        }
    }

    func testShellPairsKeepTheWrittenOrder() throws {
        let pairs = try ShellSyntax.parsePairs("{ zeta: 1, 'alpha': -1, address.city: \"text\" }")
        XCTAssertEqual(pairs.map(\.key), ["zeta", "alpha", "address.city"])
        XCTAssertEqual(pairs[2].value as? String, "text")
        XCTAssertEqual(try ShellSyntax.parseArray("[{ $match: { a: 1 } }, { $limit: 2 }]").count, 2)
        XCTAssertThrowsError(try ShellSyntax.parseArray("{ a: 1 }"))
    }

    // MARK: - Temporary mongod

    func testCreateHideAndDropOnTemporaryMongod() async throws {
        let mongod = try await TemporaryMongod.start()
        var failure: Error?
        do {
            try await createHideDrop(mongod: mongod)
        } catch {
            failure = error
        }
        mongod.stop()
        if let failure { throw failure }
    }

    private func createHideDrop(mongod: TemporaryMongod) async throws {
        let uri = "mongodb://127.0.0.1:\(mongod.port)"
        let engine = SwiftEngine(journalURL: nil)
        _ = try await call(engine, "connections.connect", ["connection": "c", "uri": uri])
        _ = try await call(engine, "documents.insert", ["connection": "c", "database": "idx", "collection": "c", "document": ["a": 1]])
        let target: [String: Any] = ["connection": "c", "database": "idx", "collection": "c"]
        func with(_ extra: [String: Any]) -> [String: Any] { target.merging(extra) { $1 } }
        func indexes() async throws -> [[String: Any]] {
            let reply = try await call(engine, "indexes.list", target) as? [String: Any]
            return try XCTUnwrap(reply?["indexes"] as? [[String: Any]])
        }

        let created = try await call(engine, "indexes.create", with(["keys": [["b", -1], ["a", 1]], "unique": true])) as? [String: Any]
        XCTAssertEqual(created?["name"] as? String, "b_-1_a_1")
        _ = try await call(engine, "indexes.create", with(["keys": [["at", 1]], "expireAfterSeconds": 3600, "name": "ttl"]))

        var listed = try await indexes()
        XCTAssertEqual(listed.map { $0["name"] as? String }, ["_id_", "b_-1_a_1", "ttl"])
        let compound = listed[1]
        XCTAssertEqual((compound["keys"] as? [[Any]])?.map { $0[0] as? String }, ["b", "a"])
        XCTAssertEqual(compound["unique"] as? Bool, true)
        XCTAssertEqual(listed[2]["expireAfterSeconds"] as? Int, 3600)

        func summary(_ filter: [String: Any]) async throws -> ExplainSummary {
            let reply = try await call(engine, "explain.find", with(["filter": filter])) as? [String: Any]
            return ExplainSummary(explain: try XCTUnwrap(reply?["explain"] as? [String: Any]))
        }
        let indexed = try await summary(["b": 1])
        XCTAssertEqual(indexed.indexes, ["b_-1_a_1"])
        XCTAssertFalse(indexed.collectionScan)
        XCTAssertEqual(indexed.returned, 0)
        let scanned = try await summary(["a": 1])
        XCTAssertTrue(scanned.collectionScan, "\(scanned.stages)")
        XCTAssertEqual(scanned.docsExamined, 1)

        _ = try await call(engine, "indexes.hide", with(["name": "ttl", "hidden": true]))
        listed = try await indexes()
        XCTAssertEqual(listed[2]["hidden"] as? Bool, true)
        _ = try await call(engine, "indexes.hide", with(["name": "ttl", "hidden": false]))
        listed = try await indexes()
        XCTAssertNotEqual(listed[2]["hidden"] as? Bool, true)

        await assertFailure(engine, "indexes.drop", with(["name": "_id_"]), "l’index _id ne peut pas être supprimé")
        _ = try await call(engine, "indexes.drop", with(["name": "b_-1_a_1"]))
        listed = try await indexes()
        XCTAssertEqual(listed.map { $0["name"] as? String }, ["_id_", "ttl"])

        _ = try await call(engine, "connections.connect", ["connection": "r", "uri": uri, "readOnly": true])
        await assertFailure(
            engine, "indexes.create", ["connection": "r", "database": "idx", "collection": "c", "keys": [["z", 1]]], "lecture seule"
        )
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
