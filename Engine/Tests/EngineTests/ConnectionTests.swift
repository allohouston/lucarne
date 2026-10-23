import BSON
import MongoClient
import MongoKitten
import XCTest
@testable import Engine

final class ConnectionTests: XCTestCase {
    // MARK: - Without Mongo

    func testHandlesConnectionMethods() {
        let engine = SwiftEngine()
        for method in ["ping", "connections.connect", "connections.disconnect", "databases.list", "collections.list"] {
            XCTAssertTrue(engine.handles(method), method)
        }
        XCTAssertFalse(engine.handles("documents.find"))
    }

    func testConnectMissingParams() async {
        let engine = SwiftEngine()
        await assertFailure(engine, "connections.connect", [:], "connection manquant")
        await assertFailure(engine, "connections.connect", ["connection": "a"], "uri manquant")
        await assertFailure(engine, "connections.disconnect", [:], "connection manquant")
        await assertFailure(engine, "databases.list", [:], "connection manquant")
        await assertFailure(engine, "collections.list", ["connection": "a"], "database manquant")
    }

    func testUnknownConnection() async {
        let engine = SwiftEngine()
        await assertFailure(engine, "databases.list", ["connection": "a"], "aucune connexion")
        await assertFailure(engine, "collections.list", ["connection": "a", "database": "d"], "aucune connexion")
    }

    func testSSHNotHandled() async {
        let engine = SwiftEngine()
        await assertFailure(
            engine,
            "connections.connect",
            ["connection": "a", "uri": "mongodb://localhost", "ssh": ["host": "h"]],
            "SSH pas encore géré par le moteur Swift"
        )
    }

    func testDisconnectUnknownIsOk() async throws {
        let result = try await call(SwiftEngine(), "connections.disconnect", ["connection": "a"])
        XCTAssertEqual((result as? [String: Any])?["ok"] as? Bool, true)
    }

    // MARK: - Live Mongo (MONGO_TEST_URI)

    func testConnectListDisconnect() async throws {
        let uri = try testURI()
        let engine = SwiftEngine()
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

    func testConnectFailsOnUnreachableHost() async throws {
        _ = try testURI()
        let started = Date()
        let engine = SwiftEngine()
        do {
            _ = try await call(engine, "connections.connect", ["connection": "a", "uri": "mongodb://127.0.0.1:1"])
            XCTFail("connect should fail")
        } catch {
            XCTAssertFalse(error.localizedDescription.isEmpty)
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 15)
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
