import XCTest
@testable import Engine

final class IndexStatsTests: XCTestCase {
    func testSizesAndUsageOfEachIndex() async throws {
        let mongod = try await TemporaryMongod.start()
        var failure: Error?
        do {
            let engine = SwiftEngine(journalURL: nil)
            _ = try await call(engine, "connections.connect", ["connection": "c", "uri": "mongodb://127.0.0.1:\(mongod.port)"])
            let target: [String: Any] = ["connection": "c", "database": "stats", "collection": "c"]
            for index in 0..<20 {
                _ = try await call(engine, "documents.insert", target.merging(["document": ["_id": index, "a": index]]) { $1 })
            }
            _ = try await call(engine, "indexes.create", target.merging(["keys": [["a", 1]]]) { $1 })
            _ = try await call(engine, "documents.find", target.merging(["filter": ["a": 3]]) { $1 })
            let reply = try await call(engine, "indexes.stats", target) as? [String: Any]
            let sizes = reply?["sizes"] as? [String: Double] ?? [:]
            XCTAssertGreaterThan(sizes["_id_"] ?? 0, 0)
            XCTAssertGreaterThan(sizes["a_1"] ?? 0, 0)
            let usage = reply?["usage"] as? [String: [String: Any]] ?? [:]
            XCTAssertGreaterThanOrEqual(usage["a_1"]?["ops"] as? Double ?? 0, 1)
            XCTAssertNotNil(usage["a_1"]?["since"] as? String)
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
