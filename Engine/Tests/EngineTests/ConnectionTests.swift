import BSON
import MongoClient
import MongoKitten
import XCTest
@testable import Engine

final class ConnectionTests: XCTestCase {
    // MARK: - Without Mongo

    func testHandlesConnectionMethods() {
        let engine = SwiftEngine(journalURL: nil)
        for method in [
            "ping", "connections.connect", "connections.disconnect", "databases.list", "collections.list",
            "documents.find", "documents.count", "documents.insert", "documents.update", "documents.delete",
            "documents.replace", "aggregate.run", "indexes.list", "explain.find", "journal.operations",
            "journal.documents",
        ] {
            XCTAssertTrue(engine.handles(method), method)
        }
    }

    func testFindCountMissingParams() async {
        let engine = SwiftEngine(journalURL: nil)
        for method in ["documents.find", "documents.count"] {
            await assertFailure(engine, method, [:], "connection manquant")
            await assertFailure(engine, method, ["connection": "a"], "database manquant")
            await assertFailure(engine, method, ["connection": "a", "database": "d"], "collection manquant")
            await assertFailure(
                engine, method, ["connection": "a", "database": "d", "collection": "c"], "aucune connexion"
            )
        }
    }

    func testConnectMissingParams() async {
        let engine = SwiftEngine(journalURL: nil)
        await assertFailure(engine, "connections.connect", [:], "connection manquant")
        await assertFailure(engine, "connections.connect", ["connection": "a"], "uri manquant")
        await assertFailure(engine, "connections.disconnect", [:], "connection manquant")
        await assertFailure(engine, "databases.list", [:], "connection manquant")
        await assertFailure(engine, "collections.list", ["connection": "a"], "database manquant")
    }

    func testUnknownConnection() async {
        let engine = SwiftEngine(journalURL: nil)
        await assertFailure(engine, "databases.list", ["connection": "a"], "aucune connexion")
        await assertFailure(engine, "collections.list", ["connection": "a", "database": "d"], "aucune connexion")
    }

    func testDisconnectUnknownIsOk() async throws {
        let result = try await call(SwiftEngine(journalURL: nil), "connections.disconnect", ["connection": "a"])
        XCTAssertEqual((result as? [String: Any])?["ok"] as? Bool, true)
    }

    // MARK: - Live Mongo (MONGO_TEST_URI)

    func testConnectListDisconnect() async throws {
        let uri = try testURI()
        let engine = SwiftEngine(journalURL: nil)
        let connected = try await call(engine, "connections.connect", ["connection": "a", "uri": uri])
        XCTAssertEqual((connected as? [String: Any])?["ok"] as? Bool, true)

        let databases = try await call(engine, "databases.list", ["connection": "a"]) as? [String]
        XCTAssertEqual(databases, databases?.sorted())
        XCTAssertFalse(databases?.isEmpty ?? true)

        let name = "mongoexplorer_test_\(UUID().uuidString.prefix(8))"
        let cluster = try await MongoCluster(connectingTo: ConnectionSettings(uri))
        do {
            try await cluster[name]["zeta"].insert(["a": 1])
            try await cluster[name]["alpha"].insert(["a": 1])
            let collections = try await call(engine, "collections.list", ["connection": "a", "database": name])
            XCTAssertEqual(collections as? [String], ["alpha", "zeta"])
            try await cluster[name].drop()
        } catch {
            try? await cluster[name].drop()
            await cluster.disconnect()
            throw error
        }
        await cluster.disconnect()

        let closed = try await call(engine, "connections.disconnect", ["connection": "a"])
        XCTAssertEqual((closed as? [String: Any])?["ok"] as? Bool, true)
        await assertFailure(engine, "databases.list", ["connection": "a"], "aucune connexion")
    }

    func testWriteMissingParams() async throws {
        let engine = SwiftEngine(journalURL: nil)
        for method in ["documents.insert", "documents.update", "documents.delete", "documents.replace"] {
            await assertFailure(engine, method, [:], "connection manquant")
            await assertFailure(engine, method, ["connection": "a"], "database manquant")
            await assertFailure(engine, method, ["connection": "a", "database": "d"], "collection manquant")
        }
        await assertFailure(
            engine, "documents.insert",
            ["connection": "a", "database": "d", "collection": "c"], "document manquant"
        )
        await assertFailure(
            engine, "documents.update",
            ["connection": "a", "database": "d", "collection": "c"], "id manquant"
        )
        await assertFailure(
            engine, "documents.delete",
            ["connection": "a", "database": "d", "collection": "c"], "id manquant"
        )
        await assertFailure(
            engine, "documents.replace",
            ["connection": "a", "database": "d", "collection": "c"], "id manquant"
        )
        await assertFailure(
            engine, "documents.replace",
            ["connection": "a", "database": "d", "collection": "c", "id": ["$oid": "507f1f77bcf86cd799439011"]],
            "document manquant"
        )
        await assertFailure(
            engine, "documents.insert",
            ["connection": "a", "database": "d", "collection": "c", "document": ["x": 1]], "aucune connexion"
        )
        await assertFailure(
            engine, "documents.update",
            [
                "connection": "a", "database": "d", "collection": "c", "id": ["$oid": "507f1f77bcf86cd799439011"],
                "set": ["x": 1],
            ],
            "aucune connexion"
        )
        let uri = try testURI()
        _ = try await call(engine, "connections.connect", ["connection": "a", "uri": uri])
        _ = try await call(engine, "connections.disconnect", ["connection": "a"])
    }

    func testInsertUpdateReplaceDelete() async throws {
        let uri = try testURI()
        let engine = SwiftEngine(journalURL: nil)
        _ = try await call(engine, "connections.connect", ["connection": "a", "uri": uri])
        let name = "mongoexplorer_test_\(UUID().uuidString.prefix(8))"
        let cluster = try await MongoCluster(connectingTo: ConnectionSettings(uri))
        do {
            let inserted = try await call(
                engine, "documents.insert",
                ["connection": "a", "database": name, "collection": "c", "document": ["name": "one", "n": 1]]
            ) as? [String: Any]
            let insertedId = inserted?["insertedId"] as? [String: Any]
            XCTAssertNotNil(insertedId?["$oid"] as? String)

            let updated = try await call(
                engine, "documents.update",
                [
                    "connection": "a", "database": name, "collection": "c", "id": insertedId as Any,
                    "set": ["name": "two", "extra": 2],
                ]
            ) as? [String: Any]
            XCTAssertEqual(updated?["matchedCount"] as? Int, 1)
            XCTAssertEqual(updated?["modifiedCount"] as? Int, 1)

            let found = try await call(
                engine, "documents.find",
                ["connection": "a", "database": name, "collection": "c", "filter": ["name": "two"], "limit": 1]
            ) as? [String: Any]
            let doc = (found?["documents"] as? [[String: Any]])?.first
            XCTAssertEqual(doc?["name"] as? String, "two")
            XCTAssertEqual(doc?["extra"] as? Int, 2)

            let unset = try await call(
                engine, "documents.update",
                ["connection": "a", "database": name, "collection": "c", "id": insertedId as Any, "unset": ["extra": ""]]
            ) as? [String: Any]
            XCTAssertEqual(unset?["modifiedCount"] as? Int, 1)
            let afterUnset = try await call(
                engine, "documents.find",
                ["connection": "a", "database": name, "collection": "c", "filter": ["name": "two"], "limit": 1]
            ) as? [String: Any]
            XCTAssertNil((afterUnset?["documents"] as? [[String: Any]])?.first?["extra"])

            let replaced = try await call(
                engine, "documents.replace",
                [
                    "connection": "a", "database": name, "collection": "c", "id": insertedId as Any,
                    "document": ["name": "three"],
                ]
            ) as? [String: Any]
            XCTAssertEqual(replaced?["matchedCount"] as? Int, 1)
            let afterReplace = try await call(
                engine, "documents.find",
                ["connection": "a", "database": name, "collection": "c", "filter": ["_id": insertedId as Any], "limit": 1]
            ) as? [String: Any]
            let replacedDoc = (afterReplace?["documents"] as? [[String: Any]])?.first
            XCTAssertEqual(replacedDoc?["name"] as? String, "three")
            XCTAssertNil(replacedDoc?["n"])

            let deleted = try await call(
                engine, "documents.delete",
                ["connection": "a", "database": name, "collection": "c", "id": insertedId as Any]
            ) as? [String: Any]
            XCTAssertEqual(deleted?["deletedCount"] as? Int, 1)
            let count = try await call(
                engine, "documents.count",
                ["connection": "a", "database": name, "collection": "c"]
            ) as? [String: Any]
            XCTAssertEqual(count?["count"] as? Int, 0)

            try await cluster[name].drop()
        } catch {
            try? await cluster[name].drop()
            await cluster.disconnect()
            throw error
        }
        await cluster.disconnect()
    }

    func testFindAndCount() async throws {
        let uri = try testURI()
        let engine = SwiftEngine(journalURL: nil)
        _ = try await call(engine, "connections.connect", ["connection": "a", "uri": uri])
        let name = "mongoexplorer_test_\(UUID().uuidString.prefix(8))"
        let cluster = try await MongoCluster(connectingTo: ConnectionSettings(uri))
        func find(_ extra: [String: Any]) async throws -> [[String: Any]] {
            var params: [String: Any] = ["connection": "a", "database": name, "collection": "c"]
            params.merge(extra) { $1 }
            let result = try await call(engine, "documents.find", params) as? [String: Any]
            return result?["documents"] as? [[String: Any]] ?? []
        }
        do {
            for index in 0 ..< 60 { try await cluster[name]["c"].insert(["n": index, "even": index % 2 == 0]) }

            // Default limit is 50, a limit above 200 is capped, a limit below 1 falls back to 50.
            let page = try await find([:])
            XCTAssertEqual(page.count, 50)
            let capped = try await find(["limit": 500])
            XCTAssertEqual(capped.count, 60)
            let fallback = try await find(["limit": 0])
            XCTAssertEqual(fallback.count, 50)

            let sorted = try await find(["sort": ["n": -1], "skip": 5, "limit": 3, "projection": ["n": 1, "_id": 0]])
            XCTAssertEqual(sorted.map { $0["n"] as? Int }, [54, 53, 52])
            XCTAssertEqual(Set(sorted[0].keys), ["n"])

            let evens = try await find(["filter": ["even": true], "limit": 100])
            XCTAssertEqual(evens.count, 30)
            let byID = try await find(["filter": ["_id": evens[0]["_id"] as Any]])
            XCTAssertEqual(byID.count, 1)

            let total = try await call(engine, "documents.count", ["connection": "a", "database": name, "collection": "c"])
            XCTAssertEqual((total as? [String: Any])?["count"] as? Int, 60)
            let counted = try await call(
                engine, "documents.count",
                ["connection": "a", "database": name, "collection": "c", "filter": ["even": true]]
            )
            XCTAssertEqual((counted as? [String: Any])?["count"] as? Int, 30)

            await assertFailure(
                engine, "documents.find",
                ["connection": "a", "database": name, "collection": "c", "filter": "x"], "filter illisible"
            )
            try await cluster[name].drop()
        } catch {
            try? await cluster[name].drop()
            await cluster.disconnect()
            throw error
        }
        await cluster.disconnect()
    }

    func testConnectFailsOnUnreachableHost() async throws {
        _ = try testURI()
        let started = Date()
        let engine = SwiftEngine(journalURL: nil)
        do {
            _ = try await call(engine, "connections.connect", ["connection": "a", "uri": "mongodb://127.0.0.1:1"])
            XCTFail("connect should fail")
        } catch {
            XCTAssertFalse(error.localizedDescription.isEmpty)
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 15)
    }

    func testConnectTimeoutOnNonRoutableHost() async throws {
        let started = Date()
        let engine = SwiftEngine(journalURL: nil)
        do {
            _ = try await call(
                engine, "connections.connect",
                [
                    "connection": "a",
                    "uri": "mongodb://10.255.255.1:27017",
                    "connectTimeout": 3,
                ]
            )
            XCTFail("connect should fail")
        } catch {
            XCTAssertEqual(error.localizedDescription, "Délai de connexion dépassé.")
        }
        let elapsed = Date().timeIntervalSince(started)
        XCTAssertGreaterThanOrEqual(elapsed, 2)
        XCTAssertLessThan(elapsed, 8)
    }

    // MARK: - Helpers

    private func testURI() throws -> String {
        guard let uri = ProcessInfo.processInfo.environment["MONGO_TEST_URI"] else {
            throw XCTSkip("MONGO_TEST_URI not set")
        }
        return uri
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
}
