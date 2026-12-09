import BSON
import MongoClient
import MongoKitten
import NIOCore
import NIOPosix
import XCTest
@testable import Engine

final class ReconnectTests: XCTestCase {
    func testHandlesReconnect() {
        XCTAssertTrue(SwiftEngine(journalURL: nil).handles("connections.reconnect"))
    }

    func testConnectionLostClassification() {
        XCTAssertTrue(SwiftEngine.isConnectionLost(TunnelClosed()))
        XCTAssertTrue(SwiftEngine.isConnectionLost(MongoError(.queryFailure, reason: .connectionClosed)))
        XCTAssertTrue(SwiftEngine.isConnectionLost(ChannelError.ioOnClosedChannel))
        XCTAssertTrue(SwiftEngine.isConnectionLost(ChannelError.eof))
        XCTAssertTrue(SwiftEngine.isConnectionLost(IOError(errnoCode: ECONNRESET, reason: "read")))
        XCTAssertFalse(SwiftEngine.isConnectionLost(MongoError(.queryTimeout, reason: nil)))
        XCTAssertFalse(SwiftEngine.isConnectionLost(MongoError(.authenticationFailure, reason: .scramFailure)))
        XCTAssertFalse(SwiftEngine.isConnectionLost(SwiftEngineError.failure("authentification SSH refusée")))
        XCTAssertFalse(SwiftEngine.isConnectionLost(IOError(errnoCode: ECONNREFUSED, reason: "connect")))
    }

    func testReconnectUnknownConnection() async {
        do {
            _ = try await call(SwiftEngine(journalURL: nil), "connections.reconnect", ["connection": "a"])
            XCTFail("should fail")
        } catch {
            XCTAssertEqual(error.localizedDescription, "aucune connexion")
        }
    }

    // MARK: - Temporary mongod behind a relay

    /// A mongod in /tmp, reached through a relay whose connections the test cuts, as a dropped tunnel would.
    func testCutConnectionsReconnectReadsAndNeverResendWrites() async throws {
        let mongod = try await TemporaryMongod.start()
        let relay = Relay()
        var failure: Error?
        do {
            try await relay.start(to: "127.0.0.1", port: mongod.port)
            try await cutConnections(mongod: mongod, relay: relay)
        } catch {
            failure = error
        }
        await relay.stop()
        mongod.stop()
        if let failure { throw failure }
    }

    private func cutConnections(mongod: TemporaryMongod, relay: Relay) async throws {
        let direct = try await MongoCluster(connectingTo: ConnectionSettings("mongodb://127.0.0.1:\(mongod.port)"))
        defer { Task { await direct.disconnect() } }
        let documents = direct["reconnect"]["c"]
        try await documents.insert(["_id": 1, "n": 1])

        let engine = SwiftEngine(journalURL: mongod.directory.appendingPathComponent("journal.sqlite"))
        _ = try await call(engine, "connections.connect", ["connection": "r", "uri": "mongodb://127.0.0.1:\(relay.port)"])
        let target: [String: Any] = ["connection": "r", "database": "reconnect", "collection": "c"]
        @Sendable func find() async throws -> [Any] {
            let result = try await self.call(engine, "documents.find", target) as? [String: Any]
            return try XCTUnwrap(result?["documents"] as? [Any])
        }
        var found = try await find()
        XCTAssertEqual(found.count, 1)

        // Idle connection cut: the next find works.
        await relay.cut()
        found = try await find()
        XCTAssertEqual(found.count, 1)

        // Cut while a find waits for its reply: the find is sent again on a new connection.
        relay.holdReplies(after: "find")
        async let pendingFind = find()
        try await waitUntil { relay.isHolding }
        await relay.cut()
        found = try await pendingFind
        XCTAssertEqual(found.count, 1)

        // Cut after the server applied an insert, before its reply: an unknown outcome, never sent again.
        let insertsBefore = try await opcounter(direct, "insert")
        relay.holdReplies(after: "insert")
        async let pendingInsert = call(engine, "documents.insert", target.merging(["document": ["n": 2]]) { $1 })
        try await waitUntil { try await documents.count() == 2 }
        await relay.cut()
        do {
            _ = try await pendingInsert
            XCTFail("the insert lost its reply and should fail")
        } catch {
            guard case SwiftEngineError.connectionLost? = error as? SwiftEngineError else {
                return XCTFail("expected connectionLost, got \(error)")
            }
        }
        found = try await find()
        XCTAssertEqual(found.count, 2)
        let count = try await documents.count()
        XCTAssertEqual(count, 2)
        let insertsAfter = try await opcounter(direct, "insert")
        XCTAssertEqual(insertsAfter - insertsBefore, 1)

        // Same for a journaled update: its operation stays pending, never applied.
        relay.holdReplies(after: "update")
        async let pendingUpdate = call(engine, "documents.update", target.merging(["id": 1, "set": ["n": 10]]) { $1 })
        try await waitUntil { try await documents.count(["_id": 1, "n": 10]) == 1 }
        await relay.cut()
        do {
            _ = try await pendingUpdate
            XCTFail("the update lost its reply and should fail")
        } catch {
            guard case SwiftEngineError.connectionLost? = error as? SwiftEngineError else {
                return XCTFail("expected connectionLost, got \(error)")
            }
        }
        let journal = try await call(engine, "journal.operations", ["connection": "r"]) as? [String: Any]
        let operations = try XCTUnwrap(journal?["operations"] as? [[String: Any]])
        XCTAssertEqual(operations.count, 1)
        XCTAssertEqual(operations.first?["kind"] as? String, "update")
        XCTAssertEqual(operations.first?["status"] as? String, "pending")
        found = try await find()
        XCTAssertEqual(found.count, 2)

        // Concurrent reads cut while waiting: all of them get their documents.
        relay.holdReplies(after: "find")
        async let first = find()
        async let second = find()
        async let third = find()
        try await waitUntil { relay.isHolding }
        try await Task.sleep(nanoseconds: 100_000_000)
        await relay.cut()
        let counts = try await [first.count, second.count, third.count]
        XCTAssertEqual(counts, [2, 2, 2])

        _ = try await call(engine, "connections.disconnect", ["connection": "r"])
    }

    // MARK: - Live sshd (SSH_TEST_HOST)

    /// The SSH connection itself goes through the relay: cutting it drops the tunnel, and the next request reopens it,
    /// checking the host key again. SSH_TEST_HOST, SSH_TEST_USER, SSH_TEST_KEY, SSH_TEST_PASSPHRASE (optional),
    /// SSH_TEST_MONGO_URI, as in `SSHTunnelTests.testTunnelLive`; SSH_TEST_PORT defaults to 22.
    func testTunnelCutReconnectsLive() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let host = environment["SSH_TEST_HOST"] else { throw XCTSkip("SSH_TEST_HOST not set") }
        guard let user = environment["SSH_TEST_USER"], let keyPath = environment["SSH_TEST_KEY"],
              let uri = environment["SSH_TEST_MONGO_URI"] else {
            return XCTFail("SSH_TEST_USER, SSH_TEST_KEY and SSH_TEST_MONGO_URI are required with SSH_TEST_HOST")
        }
        let key = try Data(contentsOf: URL(fileURLWithPath: (keyPath as NSString).expandingTildeInPath))
        let mongo = try XCTUnwrap(ConnectionSettings(uri).hosts.first)
        let relay = Relay()
        try await relay.start(to: host, port: Int(environment["SSH_TEST_PORT"] ?? "22") ?? 22)
        var ssh: [String: Any] = [
            "host": "relay", "user": user, "mongoHost": mongo.hostname, "mongoPort": mongo.port, "privateKey": key,
            "config": "Host relay\n  HostName 127.0.0.1\n  Port \(relay.port)\n",
        ]
        if let passphrase = environment["SSH_TEST_PASSPHRASE"] { ssh["passphrase"] = passphrase }
        let engine = SwiftEngine(journalURL: nil)
        let keys = HostKeys()
        engine.hostKeyVerifier = SSHHostKeyVerifier(store: keys) { _, _, _ in true }
        var failure: Error?
        do {
            _ = try await call(engine, "connections.connect", ["connection": "a", "uri": uri, "ssh": ssh])
            var databases = try await call(engine, "databases.list", ["connection": "a"]) as? [String]
            XCTAssertFalse(databases?.isEmpty ?? true)
            await relay.cut()
            databases = try await call(engine, "databases.list", ["connection": "a"]) as? [String]
            XCTAssertFalse(databases?.isEmpty ?? true)
            XCTAssertEqual(keys.saved, 1, "the host key is checked against the stored one, not asked again")
            _ = try await call(engine, "connections.disconnect", ["connection": "a"])
        } catch {
            failure = error
        }
        await relay.stop()
        if let failure { throw failure }
    }

    // MARK: - Helpers

    private func call(_ engine: SwiftEngine, _ method: String, _ params: [String: Any]) async throws -> Any {
        try await Self.call(engine, method, params)
    }

    private static func call(_ engine: SwiftEngine, _ method: String, _ params: [String: Any]) async throws -> Any {
        try await withCheckedThrowingContinuation { continuation in
            engine.request(method: method, params: params) { continuation.resume(with: $0) }
        }
    }

    private func waitUntil(_ condition: () async throws -> Bool) async throws {
        let deadline = Date().addingTimeInterval(10)
        while try await !condition() {
            guard Date() < deadline else { throw SwiftEngineError.failure("condition not met within 10 s") }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    /// `serverStatus.opcounters.<name>`: the operations the server received, failed ones included.
    private func opcounter(_ cluster: MongoCluster, _ name: String) async throws -> Int {
        let reply = try await cluster.next(for: .basic).execute(["serverStatus": 1], namespace: .administrativeCommand)
        let value = (try reply.getDocument()["opcounters"] as? Document)?[name]
        return try XCTUnwrap((value as? Int) ?? (value as? Int32).map(Int.init))
    }

    private final class HostKeys: SSHHostKeyStore, @unchecked Sendable {
        private let lock = NSLock()
        private var map: [String: String] = [:]
        var saved: Int { lock.withLock { map.count } }

        func fingerprint(for id: String) throws -> String? {
            lock.withLock { map[id] }
        }

        func save(_ fingerprint: String, for id: String) throws -> String {
            lock.withLock {
                if let existing = map[id] { return existing }
                map[id] = fingerprint
                return fingerprint
            }
        }
    }
}

/// mongod on a free port, its data in /tmp; `stop()` ends it and deletes the data.
final class TemporaryMongod {
    let port: Int
    let directory: URL
    private let process: Process

    private init(port: Int, directory: URL, process: Process) {
        self.port = port
        self.directory = directory
        self.process = process
    }

    static func start(arguments extra: [String] = []) async throws -> TemporaryMongod {
        let candidates = ["/opt/homebrew/bin/mongod", "/usr/local/bin/mongod", "/usr/bin/mongod"]
        guard let binary = candidates.first(where: FileManager.default.isExecutableFile(atPath:)) else {
            throw XCTSkip("mongod not installed")
        }
        let probe = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton).bind(host: "127.0.0.1", port: 0).get()
        let port = try XCTUnwrap(probe.localAddress?.port)
        try await probe.close()
        let directory = URL(fileURLWithPath: "/tmp/lucarne-reconnect-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: binary)
        process.arguments = [
            "--dbpath", directory.path, "--port", String(port), "--bind_ip", "127.0.0.1", "--nounixsocket",
            "--logpath", directory.appendingPathComponent("mongod.log").path,
            "--setParameter", "diagnosticDataCollectionEnabled=false",
        ] + extra
        let mongod = TemporaryMongod(port: port, directory: directory, process: process)
        do {
            try process.run()
            let deadline = Date().addingTimeInterval(30)
            while true {
                if let channel = try? await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
                    .connect(host: "127.0.0.1", port: port).get() {
                    try? await channel.close()
                    break
                }
                guard process.isRunning, Date() < deadline else {
                    throw SwiftEngineError.failure("mongod did not start, see \(directory.path)/mongod.log")
                }
                try await Task.sleep(nanoseconds: 100_000_000)
            }
        } catch {
            mongod.stop()
            throw error
        }
        return mongod
    }

    func stop() {
        if process.isRunning {
            process.terminate()
            process.waitUntilExit()
        }
        try? FileManager.default.removeItem(at: directory)
    }
}

/// A TCP relay. `cut()` closes every relayed connection. After `holdReplies(after:)`, once a command whose first key
/// is that name goes through a connection, the replies on that connection are dropped: the server runs the command,
/// the client never hears back. Connections opened afterwards, by a reconnection, are relayed normally.
final class Relay: @unchecked Sendable {
    private let lock = NSLock()
    private var channels: [Channel] = []
    private var marker: [UInt8]?
    private var held: Set<ObjectIdentifier> = []
    private var server: Channel?
    private(set) var port = 0

    var isHolding: Bool { lock.withLock { !held.isEmpty } }

    func start(to host: String, port target: Int) async throws {
        let server = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelOption(ChannelOptions.autoRead, value: false)
            .childChannelInitializer { local in
                let id = ObjectIdentifier(local)
                return ClientBootstrap(group: local.eventLoop)
                    .channelInitializer { remote in
                        remote.pipeline.addHandler(Pipe(to: local) { _ in self.lock.withLock { self.held.contains(id) } })
                    }
                    .connect(host: host, port: target)
                    .flatMap { remote in
                        self.lock.withLock { self.channels += [local, remote] }
                        return local.pipeline.addHandler(Pipe(to: remote) { self.sent($0, on: id) }).flatMap {
                            local.setOption(ChannelOptions.autoRead, value: true)
                        }
                    }
            }
            .bind(host: "127.0.0.1", port: 0)
            .get()
        self.server = server
        port = server.localAddress?.port ?? 0
    }

    func holdReplies(after command: String) {
        lock.withLock {
            marker = Array(command.utf8) + [0]
            held = []
        }
    }

    func cut() async {
        let open = lock.withLock { () -> [Channel] in
            defer { channels = [] }
            return channels
        }
        for channel in open {
            try? await channel.close()
        }
        lock.withLock {
            marker = nil
            held = []
        }
    }

    func stop() async {
        await cut()
        try? await server?.close()
    }

    /// Never drops what the client sends.
    private func sent(_ buffer: ByteBuffer, on connection: ObjectIdentifier) -> Bool {
        lock.withLock {
            if let marker, buffer.readableBytesView.firstRange(of: marker) != nil { _ = held.insert(connection) }
        }
        return false
    }

    private final class Pipe: ChannelInboundHandler {
        typealias InboundIn = ByteBuffer
        let peer: Channel
        let drop: (ByteBuffer) -> Bool

        init(to peer: Channel, drop: @escaping (ByteBuffer) -> Bool) {
            self.peer = peer
            self.drop = drop
        }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            let buffer = unwrapInboundIn(data)
            if !drop(buffer) { peer.writeAndFlush(buffer, promise: nil) }
        }

        func channelInactive(context: ChannelHandlerContext) {
            peer.close(promise: nil)
        }

        func errorCaught(context: ChannelHandlerContext, error: Error) {
            context.close(promise: nil)
        }
    }
}
