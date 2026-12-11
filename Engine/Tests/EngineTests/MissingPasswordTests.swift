import BSON
import MongoClient
import MongoKitten
import XCTest
@testable import Engine

/// A user sent without a password (missing from the keychain, never typed) is refused by MongoDB like a wrong
/// password: the message says the password is missing instead.
final class MissingPasswordTests: XCTestCase {
    func testMissingPasswordIsExplainedWhenConnectingAndTesting() async throws {
        let mongod = try await TemporaryMongod.start(arguments: ["--auth"])
        var failure: Error?
        do {
            try await check(mongod: mongod)
        } catch {
            failure = error
        }
        mongod.stop()
        if let failure { throw failure }
    }

    private func check(mongod: TemporaryMongod) async throws {
        let engine = SwiftEngine(journalURL: nil)
        let uri = "mongodb://127.0.0.1:\(mongod.port)/app"

        let missing = try await connectFailure(engine, ["connection": "c", "uri": uri, "user": "alice", "password": ""])
        XCTAssertTrue(mentionsMissingPassword(missing), missing)
        let wrong = try await connectFailure(engine, ["connection": "c", "uri": uri, "user": "alice", "password": "wrong"])
        XCTAssertFalse(mentionsMissingPassword(wrong), wrong)
        XCTAssertTrue(wrong.contains("MongoDB"), wrong)

        let testedMissing = try await authStep(engine, ["uri": uri, "user": "alice"])
        XCTAssertEqual(testedMissing["status"] as? String, "failed")
        XCTAssertTrue(mentionsMissingPassword(testedMissing["message"] as? String ?? ""), "\(testedMissing)")
        let testedWrong = try await authStep(engine, ["uri": uri, "user": "alice", "password": "wrong"])
        XCTAssertEqual(testedWrong["status"] as? String, "failed")
        XCTAssertFalse(mentionsMissingPassword(testedWrong["message"] as? String ?? ""), "\(testedWrong)")

        // Without a user nothing is missing: the connection opens.
        _ = try await call(engine, "connections.connect", ["connection": "c", "uri": uri])
    }

    /// A user created with SCRAM-SHA-256 only: MongoKitten derives the key from the password before sending
    /// anything, and stopped the app on an empty one (PBKDF2 precondition) instead of failing.
    func testEmptyPasswordForAScramSHA256UserFailsWithoutCrashing() async throws {
        let mongod = try await TemporaryMongod.start(arguments: ["--auth"])
        var failure: Error?
        do {
            let cluster = try await MongoCluster(connectingTo: ConnectionSettings("mongodb://127.0.0.1:\(mongod.port)/admin"))
            _ = try await cluster.next(for: .writable).execute(
                ["createUser": "alice", "pwd": "secret", "roles": ["root"] as Document, "mechanisms": ["SCRAM-SHA-256"] as Document],
                namespace: .administrativeCommand
            )
            await cluster.disconnect()

            let engine = SwiftEngine(journalURL: nil)
            let uri = "mongodb://127.0.0.1:\(mongod.port)/admin"
            let missing = try await connectFailure(engine, ["connection": "c", "uri": uri, "user": "alice", "password": ""])
            XCTAssertTrue(mentionsMissingPassword(missing), missing)
            let tested = try await authStep(engine, ["uri": uri, "user": "alice"])
            XCTAssertEqual(tested["status"] as? String, "failed")
            XCTAssertTrue(mentionsMissingPassword(tested["message"] as? String ?? ""), "\(tested)")
            _ = try await call(engine, "connections.connect", ["connection": "c", "uri": uri, "user": "alice", "password": "secret"])
        } catch {
            failure = error
        }
        mongod.stop()
        if let failure { throw failure }
    }

    private func mentionsMissingPassword(_ message: String) -> Bool {
        message.contains("trousseau") || message.contains("keychain")
    }

    private func connectFailure(_ engine: SwiftEngine, _ params: [String: Any]) async throws -> String {
        do {
            _ = try await call(engine, "connections.connect", params)
        } catch {
            return error.localizedDescription
        }
        XCTFail("should fail")
        return ""
    }

    private func authStep(_ engine: SwiftEngine, _ params: [String: Any]) async throws -> [String: Any] {
        let steps = try await withCheckedThrowingContinuation { continuation in
            engine.testConnection(params: params, onStep: { _ in }) { continuation.resume(with: $0) }
        } as? [[String: Any]] ?? []
        return try XCTUnwrap(steps.first { $0["step"] as? String == "auth" })
    }

    private func call(_ engine: SwiftEngine, _ method: String, _ params: [String: Any]) async throws -> Any {
        try await withCheckedThrowingContinuation { continuation in
            engine.request(method: method, params: params) { continuation.resume(with: $0) }
        }
    }
}
