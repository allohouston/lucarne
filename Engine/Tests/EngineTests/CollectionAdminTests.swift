@testable import Engine
import MongoKitten
import XCTest

/// Stats, create, rename and drop, against a live server (MONGO_TEST_URI).
final class CollectionAdminTests: XCTestCase {
    func testStatsCreateRenameDrop() async throws {
        guard let uri = ProcessInfo.processInfo.environment["MONGO_TEST_URI"] else {
            throw XCTSkip("MONGO_TEST_URI not set")
        }
        let database = "lucarne_test_\(UUID().uuidString.prefix(8))"
        let cluster = try await MongoCluster(connectingTo: ConnectionSettings(uri))
        try await cluster[database]["people"].insertMany([["name": "a"], ["name": "b"], ["name": "c"]])
        let engine = SwiftEngine(journalURL: nil)
        _ = try await call(engine, "connections.connect", ["connection": "c", "uri": uri])
        let base: [String: Any] = ["connection": "c", "database": database]

        // Stats: the count and sizes; an unknown collection is left out.
        let reply = try await call(engine, "collections.stats", base.merging(["collections": ["people", "missing"]]) { $1 })
        let stats = (reply as? [String: Any])?["stats"] as? [String: Any]
        let people = stats?["people"] as? [String: Double]
        XCTAssertEqual(people?["count"], 3)
        XCTAssertGreaterThan(people?["size"] ?? 0, 0)
        XCTAssertEqual(people?["nindexes"], 1)
        XCTAssertNil(stats?["missing"])

        // Create, then rename, then drop.
        _ = try await call(engine, "collections.create", base.merging(["collection": "fresh"]) { $1 })
        await assertFailure(engine, "collections.create", base.merging(["collection": "bad$name"]) { $1 }, "nom de collection invalide : bad$name")
        _ = try await call(engine, "collections.rename", base.merging(["collection": "fresh", "name": "renamed"]) { $1 })
        var names = try await cluster[database].listCollections().map(\.name)
        XCTAssertEqual(Set(names), ["people", "renamed"])
        // Renaming onto an existing collection is refused, never replaces it.
        do {
            _ = try await call(engine, "collections.rename", base.merging(["collection": "renamed", "name": "people"]) { $1 })
            XCTFail("rename onto an existing name should fail")
        } catch {}
        _ = try await call(engine, "collections.drop", base.merging(["collection": "renamed"]) { $1 })
        names = try await cluster[database].listCollections().map(\.name)
        XCTAssertEqual(names, ["people"])

        // System databases are never dropped; a read-only connection drops nothing.
        await assertFailure(engine, "databases.drop", ["connection": "c", "database": "admin"], "la base admin est une base système : suppression refusée")
        _ = try await call(engine, "connections.connect", ["connection": "ro", "uri": uri, "readOnly": true])
        await assertFailure(engine, "databases.drop", ["connection": "ro", "database": database], "lecture seule")
        _ = try await call(engine, "databases.drop", base)
        let databases = try await cluster.listDatabases().map(\.name)
        XCTAssertFalse(databases.contains(database))

        for id in ["c", "ro"] { _ = try await call(engine, "connections.disconnect", ["connection": id]) }
        await cluster.disconnect()
    }

    private func call(_ engine: SwiftEngine, _ method: String, _ params: [String: Any]) async throws -> Any {
        try await withCheckedThrowingContinuation { continuation in
            engine.request(method: method, params: params) { continuation.resume(with: $0) }
        }
    }

    private func assertFailure(
        _ engine: SwiftEngine, _ method: String, _ params: [String: Any], _ message: String, line: UInt = #line
    ) async {
        do {
            _ = try await call(engine, method, params)
            XCTFail("\(method) should fail", line: line)
        } catch {
            XCTAssertEqual(error.localizedDescription, message, line: line)
        }
    }
}
