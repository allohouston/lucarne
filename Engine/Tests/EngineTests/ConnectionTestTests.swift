import NIOCore
import NIOPosix
import XCTest
@testable import Engine

final class ConnectionTestTests: XCTestCase {
    // MARK: - Without Mongo

    func testHandlesConnectionsTest() {
        XCTAssertTrue(SwiftEngine(journalURL: nil).handles("connections.test"))
    }

    func testUnreadableParamsFailBeforeAnyStep() async {
        let seen = Seen()
        do {
            _ = try await test(["uri": "mongodb://localhost", "ssh": "x"], seen: seen)
            XCTFail("should fail")
        } catch {
            XCTAssertEqual(error.localizedDescription, "ssh illisible")
        }
        XCTAssertEqual(seen.count, 0)
    }

    func testRequestReturnsTheSteps() async throws {
        let result = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Any, Error>) in
            SwiftEngine(journalURL: nil).request(
                method: "connections.test", params: ["uri": "mongodb://nonexistent.invalid"]
            ) { continuation.resume(with: $0) }
        }
        let steps = try XCTUnwrap(result as? [[String: Any]])
        XCTAssertEqual(steps.map { $0["step"] as? String }, ["dns", "tcp", "ssh", "auth", "ping"])
        XCTAssertEqual(steps.map { $0["title"] as? String }, ["DNS", "TCP", "SSH", "Authentification", "Ping"])
        XCTAssertEqual(statuses(steps), ["failed", "pending", "skipped", "pending", "pending"])
    }

    func testDNSFailure() async throws {
        let steps = try await test(["uri": "mongodb://nonexistent.invalid:27017"])
        XCTAssertEqual(statuses(steps), ["failed", "pending", "skipped", "pending", "pending"])
        XCTAssertEqual(steps[0]["message"] as? String, "Hôte introuvable : nonexistent.invalid.")
    }

    func testSRVFailure() async throws {
        let steps = try await test(["uri": "mongodb+srv://nonexistent.invalid"])
        XCTAssertEqual(statuses(steps), ["failed", "pending", "skipped", "pending", "pending"])
        XCTAssertEqual(steps[0]["message"] as? String, "Enregistrement SRV introuvable pour nonexistent.invalid.")
    }

    func testTCPFailureOnAClosedPort() async throws {
        let server = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton).bind(host: "127.0.0.1", port: 0).get()
        let port = try XCTUnwrap(server.localAddress?.port)
        try await server.close()
        let seen = Seen()
        let steps = try await test(["uri": "mongodb://127.0.0.1:\(port)"], seen: seen)
        XCTAssertEqual(statuses(steps), ["ok", "failed", "skipped", "pending", "pending"])
        XCTAssertEqual(steps[1]["message"] as? String, "127.0.0.1:\(port) : Hôte injoignable.")
        // Each step is reported as it moves: pending, running, then its end.
        XCTAssertEqual(seen.statuses("tcp"), ["pending", "running", "failed"])
        XCTAssertEqual(seen.statuses("dns"), ["pending", "running", "ok"])
        XCTAssertEqual(seen.statuses("ssh"), ["skipped"])
    }

    // MARK: - Live Mongo (MONGO_TEST_URI)

    func testAllStepsPassAgainstMongo() async throws {
        let uri = try testURI()
        let steps = try await test(["uri": uri])
        XCTAssertEqual(statuses(steps), ["ok", "ok", "skipped", "ok", "ok"])
    }

    func testAuthenticationFailure() async throws {
        let uri = try testURI()
        let steps = try await test(["uri": uri, "user": "mongoexplorer_nobody", "password": "wrong"])
        XCTAssertEqual(statuses(steps), ["ok", "ok", "skipped", "failed", "pending"])
        XCTAssertEqual(steps[3]["message"] as? String, "Authentification MongoDB refusée.")
    }

    // MARK: - Helpers

    private final class Seen: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [[String: Any]] = []
        var count: Int { lock.withLock { entries.count } }
        func add(_ entry: [String: Any]) { lock.withLock { entries.append(entry) } }
        func statuses(_ step: String) -> [String] {
            lock.withLock { entries.filter { $0["step"] as? String == step }.compactMap { $0["status"] as? String } }
        }
    }

    private func test(_ params: [String: Any], seen: Seen = Seen()) async throws -> [[String: Any]] {
        let result = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Any, Error>) in
            SwiftEngine(journalURL: nil).testConnection(params: params, onStep: { seen.add($0) }) {
                continuation.resume(with: $0)
            }
        }
        return try XCTUnwrap(result as? [[String: Any]])
    }

    private func statuses(_ steps: [[String: Any]]) -> [String?] {
        steps.map { $0["status"] as? String }
    }

    private func testURI() throws -> String {
        guard let uri = ProcessInfo.processInfo.environment["MONGO_TEST_URI"] else {
            throw XCTSkip("MONGO_TEST_URI not set")
        }
        return uri
    }
}
