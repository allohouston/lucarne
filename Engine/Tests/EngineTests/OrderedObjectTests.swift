import BSON
import XCTest
@testable import Engine

final class OrderedObjectTests: XCTestCase {
    func testShellObjectsKeepTheirKeyOrderInBSON() throws {
        let object = try ShellSyntax.parseOrdered("{ zeta: 1, alpha: { b: 2, a: 1 }, list: [{ y: 1, x: 2 }] }")
        let document = try EJSON.document(from: object)
        XCTAssertEqual(document.keys, ["zeta", "alpha", "list"])
        XCTAssertEqual((document["alpha"] as? Document)?.keys, ["b", "a"])
        XCTAssertEqual(((document["list"] as? Document)?.values.first as? Document)?.keys, ["y", "x"])
    }

    func testFieldOrderFollowsTheDocuments() {
        let first: Document = ["_id": 1, "zeta": 1, "name": "a"]
        let second: Document = ["_id": 2, "alpha": 1, "zeta": 2]
        XCTAssertEqual(SwiftEngine.fieldOrder([first, second]), ["_id", "zeta", "name", "alpha"])
        XCTAssertEqual(SwiftEngine.fieldOrder([]), [])
    }

    func testCloseAllWithoutConnectionsFinishes() {
        let done = expectation(description: "closed")
        SwiftEngine(journalURL: nil).closeAll { done.fulfill() }
        wait(for: [done], timeout: 2)
    }

    func testTypeWrappersAreStillRead() throws {
        let object = try ShellSyntax.parseOrdered(
            "{ _id: ObjectId(\"64b7f0c2a1b2c3d4e5f60718\"), n: { $numberLong: \"5\" }, r: { $regularExpression: { pattern: \"^a\", options: \"i\" } } }"
        )
        let document = try EJSON.document(from: object)
        XCTAssertEqual((document["_id"] as? ObjectId)?.hexString, "64b7f0c2a1b2c3d4e5f60718")
        XCTAssertEqual(document["n"] as? Int, 5)
        XCTAssertEqual((document["r"] as? RegularExpression)?.pattern, "^a")
    }

    func testBareObjectIdAndRepeatedKeys() throws {
        XCTAssertEqual(try ShellSyntax.parseOrdered("ObjectId(\"64b7f0c2a1b2c3d4e5f60718\")").keys, ["_id"])
        let repeated = try ShellSyntax.parseOrdered("{ a: 1, b: 2, a: 3 }")
        XCTAssertEqual(repeated.keys, ["a", "b"])
        XCTAssertEqual(repeated["a"] as? Int, 3)
    }

    func testOrderedSortOnTemporaryMongod() async throws {
        let mongod = try await TemporaryMongod.start()
        var failure: Error?
        do {
            let engine = SwiftEngine(journalURL: nil)
            _ = try await call(engine, "connections.connect", ["connection": "c", "uri": "mongodb://127.0.0.1:\(mongod.port)"])
            let target: [String: Any] = ["connection": "c", "database": "ordered", "collection": "c"]
            for (index, (a, b)) in [(1, 2), (2, 1), (3, 1), (0, 2)].enumerated() {
                _ = try await call(engine, "documents.insert", target.merging(["document": ["_id": index, "a": a, "b": b]]) { $1 })
            }
            // b ascending first, then a descending: alphabetical order (a then b) would give 0, 1, 2, 3.
            let expected = [2, 1, 0, 3]
            let pipeline = try ShellSyntax.parseArray("[{ $sort: { b: 1, a: -1 } }, { $project: { _id: 1 } }]")
            let aggregated = try await call(engine, "aggregate.run", target.merging(["pipeline": pipeline]) { $1 })
            XCTAssertEqual(ids(aggregated), expected)
            let sort = try ShellSyntax.parseOrdered("{ b: 1, a: -1 }")
            let found = try await call(engine, "documents.find", target.merging(["sort": sort]) { $1 })
            XCTAssertEqual(ids(found), expected)
        } catch {
            failure = error
        }
        mongod.stop()
        if let failure { throw failure }
    }

    private func ids(_ reply: Any) -> [Int] {
        ((reply as? [String: Any])?["documents"] as? [[String: Any]] ?? []).compactMap { $0["_id"] as? Int }
    }

    private func call(_ engine: SwiftEngine, _ method: String, _ params: [String: Any]) async throws -> Any {
        try await withCheckedThrowingContinuation { continuation in
            engine.request(method: method, params: params) { continuation.resume(with: $0) }
        }
    }
}
