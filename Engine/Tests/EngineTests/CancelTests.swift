import BSON
import MongoClient
import MongoKitten
import XCTest
@testable import Engine

final class CancelTests: XCTestCase {
    func testHandlesCancel() {
        XCTAssertTrue(SwiftEngine(journalURL: nil).handles("queries.cancel"))
    }

    func testCancelUnknownRequestDoesNothing() async throws {
        let result = try await call(SwiftEngine(journalURL: nil), "queries.cancel", ["requestId": "nothing"]) as? [String: Any]
        XCTAssertEqual(result?["cancelled"] as? Bool, false)
    }

    func testCancelNeedsRequestId() async {
        do {
            _ = try await call(SwiftEngine(journalURL: nil), "queries.cancel", [:])
            XCTFail("should fail")
        } catch {
            XCTAssertEqual(error.localizedDescription, "requestId manquant")
        }
    }

    // MARK: - Temporary mongod

    func testCancelledFindAndAggregateStopOnTheServer() async throws {
        let mongod = try await TemporaryMongod.start()
        var failure: Error?
        do {
            try await cancelSlowQueries(mongod: mongod)
        } catch {
            failure = error
        }
        mongod.stop()
        if let failure { throw failure }
    }

    private func cancelSlowQueries(mongod: TemporaryMongod) async throws {
        let direct = try await MongoCluster(connectingTo: ConnectionSettings("mongodb://127.0.0.1:\(mongod.port)"))
        defer { Task { await direct.disconnect() } }
        try await direct["cancel"]["c"].insert(["_id": 1])

        let engine = SwiftEngine(journalURL: nil)
        _ = try await call(engine, "connections.connect", ["connection": "c", "uri": "mongodb://127.0.0.1:\(mongod.port)"])
        let target: [String: Any] = ["connection": "c", "database": "cancel", "collection": "c"]
        let slowFind = target.merging(["filter": ["$where": "sleep(5000)"]]) { $1 }
        let function = ["body": "function() { sleep(5000); return true }", "args": [Any](), "lang": "js"] as [String: Any]
        let slowAggregate = target.merging(["pipeline": [["$match": ["$expr": ["$function": function]]]]]) { $1 }

        for (method, params) in [("documents.find", slowFind), ("aggregate.run", slowAggregate)] {
            let requestId = "test-\(method)"
            let tag = "mongoexplorer:" + requestId
            async let outcome = outcome(of: call(engine, method, params.merging(["requestId": requestId]) { $1 }))
            try await waitUntil { try await !self.operations(tagged: tag, on: direct).isEmpty }
            try await Task.sleep(nanoseconds: 300_000_000)

            let cancelStart = Date()
            let reply = try await call(engine, "queries.cancel", ["requestId": requestId]) as? [String: Any]
            XCTAssertEqual(reply?["cancelled"] as? Bool, true, method)
            XCTAssertEqual(reply?["serverKilled"] as? Bool, true, method)
            let ended = await outcome
            XCTAssertLessThan(Date().timeIntervalSince(cancelStart), 1, "\(method) returns within 1 s of the cancellation")
            guard case .failure(let error) = ended, case SwiftEngineError.cancelled = error else {
                return XCTFail("\(method): expected a cancellation, got \(ended)")
            }

            try await waitUntil { try await self.operations(tagged: tag, on: direct).isEmpty }
        }

        // A late answer does not come back, and the connection still works.
        let found = try await call(engine, "documents.find", target) as? [String: Any]
        XCTAssertEqual((found?["documents"] as? [Any])?.count, 1)
        _ = try await call(engine, "connections.disconnect", ["connection": "c"])
    }

    // MARK: - Helpers

    private func outcome(of work: @autoclosure () async throws -> Any) async -> Result<Any, Error> {
        do { return .success(try await work()) } catch { return .failure(error) }
    }

    /// The operations `$currentOp` lists whose command carries `tag`, as the engine marks them.
    private func operations(tagged tag: String, on cluster: MongoCluster) async throws -> [Document] {
        let connection = try await cluster.next(for: [.notPooled])
        defer { Task { await connection.close() } }
        let reply = try await connection.execute(
            ["aggregate": 1, "pipeline": [["$currentOp": ["allUsers": true] as Document] as Document] as Document, "cursor": [:] as Document],
            namespace: .administrativeCommand
        )
        try reply.assertOK()
        let batch = ((try reply.getDocument())["cursor"] as? Document)?["firstBatch"] as? Document
        return (batch?.values ?? []).compactMap { $0 as? Document }.filter { operation in
            guard let command = operation["command"] as? Document else { return false }
            return (command["comment"] as? String) == tag || ((command["filter"] as? Document)?["$comment"] as? String) == tag
        }
    }

    private func waitUntil(_ condition: () async throws -> Bool) async throws {
        let deadline = Date().addingTimeInterval(3)
        while try await !condition() {
            guard Date() < deadline else { throw SwiftEngineError.failure("condition not met within 3 s") }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    private func call(_ engine: SwiftEngine, _ method: String, _ params: [String: Any]) async throws -> Any {
        try await withCheckedThrowingContinuation { continuation in
            engine.request(method: method, params: params) { continuation.resume(with: $0) }
        }
    }
}
