import MongoClient
import NIOCore
import NIOEmbedded
import NIOPosix
import NIOSSH
import XCTest
@testable import Engine

final class SSHTunnelTests: XCTestCase {
    // MARK: - ~/.ssh/config

    private let config = """
        # comment
        Host demo demo-alias  # trailing comment
          HostName demo.example.com
          Port 2222
          User victor
          IdentityFile ~/.ssh/id_demo
          IdentityFile "~/.ssh/second key"
          User ignored
          ProxyJump bastion

        Host bastion\r
          HostName bastion.example.com\r
          User jump\r

        Host badport
          Port zero
        """

    func testResolveAlias() {
        let host = SSHConfig.resolve(config, host: "demo-alias")
        XCTAssertEqual(host.hostname, "demo.example.com")
        XCTAssertEqual(host.port, 2222)
        XCTAssertEqual(host.user, "victor")
        XCTAssertEqual(host.identityFiles, ["~/.ssh/id_demo", "~/.ssh/second key"])
        XCTAssertEqual(host.proxyJump, "bastion")
    }

    func testResolveCRLFAndDefaults() {
        let bastion = SSHConfig.resolve(config, host: "bastion")
        XCTAssertEqual(bastion, SSHConfig.Host(
            hostname: "bastion.example.com", port: 22, user: "jump", identityFiles: [], proxyJump: nil
        ))
        XCTAssertEqual(SSHConfig.resolve(config, host: "badport").port, 22)
        XCTAssertEqual(SSHConfig.resolve(config, host: "other.example.com"), SSHConfig.Host(
            hostname: "other.example.com", port: 22, user: nil, identityFiles: [], proxyJump: nil
        ))
        XCTAssertEqual(SSHConfig.resolve("", host: "demo").hostname, "demo")
    }

    func testResolveJump() throws {
        let jump = try SSHConfig.resolveJump(config, "root@bastion:2200")
        XCTAssertEqual(jump.hostname, "bastion.example.com")
        XCTAssertEqual(jump.user, "root")
        XCTAssertEqual(jump.port, 2200)
        XCTAssertEqual(try SSHConfig.resolveJump(config, "bastion").user, "jump")
        XCTAssertThrowsError(try SSHConfig.resolveJump(config, "a,b")) {
            XCTAssertEqual($0.localizedDescription, "un seul ProxyJump")
        }
        for value in ["a b", "a:x", "a:", "@a"] {
            XCTAssertThrowsError(try SSHConfig.resolveJump(config, value), value) {
                XCTAssertEqual($0.localizedDescription, "ProxyJump illisible")
            }
        }
    }

    // MARK: - Keys

    func testDetectRSA() {
        XCTAssertTrue(SSHPrivateKey.isRSA(Data(Self.rsaPEM.utf8)))
        XCTAssertTrue(SSHPrivateKey.isRSA(Data(Self.rsaOpenSSH.utf8)))
        XCTAssertFalse(SSHPrivateKey.isRSA(Data(Self.ed25519.utf8)))
        XCTAssertFalse(SSHPrivateKey.isRSA(Data(Self.ed25519Encrypted.utf8)))
        XCTAssertFalse(SSHPrivateKey.isRSA(Data([0xFF, 0xFE])))
        XCTAssertTrue(SSHPrivateKey.isRSA(Data(Self.rsaPKCS8.utf8)))
        XCTAssertFalse(SSHPrivateKey.isRSA(Data(Self.ed25519PKCS8.utf8)))
        XCTAssertTrue(SSHPrivateKey.isRSA(Data(Self.crlf(Self.rsaOpenSSH).utf8)))
        XCTAssertFalse(SSHPrivateKey.isRSA(Data(Self.crlf(Self.ed25519).utf8)))
    }

    func testCRLFKey() throws {
        _ = try SSHPrivateKey.authentication(user: "u", key: Data(Self.crlf(Self.ed25519).utf8), passphrase: nil)
        _ = try SSHPrivateKey.authentication(user: "u", key: Data(Self.crlf(Self.ed25519Encrypted).utf8), passphrase: "test")
    }

    func testKeyAuthentication() throws {
        for rsa in [Self.rsaPEM, Self.rsaOpenSSH] {
            XCTAssertThrowsError(try SSHPrivateKey.authentication(user: "u", key: Data(rsa.utf8), passphrase: nil)) {
                XCTAssertEqual($0.localizedDescription, SSHPrivateKey.rsaUnsupported)
            }
        }
        XCTAssertTrue(SSHPrivateKey.rsaUnsupported.contains("ssh-keygen -t ed25519"))
        let encrypted = Data(Self.ed25519Encrypted.utf8)
        XCTAssertThrowsError(try SSHPrivateKey.authentication(user: "u", key: encrypted, passphrase: nil)) {
            XCTAssertEqual($0.localizedDescription, "passphrase requise")
        }
        XCTAssertThrowsError(try SSHPrivateKey.authentication(user: "u", key: encrypted, passphrase: "wrong")) {
            XCTAssertEqual($0.localizedDescription, "passphrase incorrecte")
        }
        _ = try SSHPrivateKey.authentication(user: "u", key: encrypted, passphrase: "test")
        _ = try SSHPrivateKey.authentication(user: "u", key: Data(Self.ed25519.utf8), passphrase: nil)
        XCTAssertThrowsError(try SSHPrivateKey.authentication(user: "u", key: Data("nope".utf8), passphrase: nil)) {
            XCTAssertTrue($0.localizedDescription.hasPrefix("clé SSH illisible"))
        }
    }

    // MARK: - Host keys

    private static let keyA = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIHfcqw9ryCzOBE4Jp7wz+G45Wp1vyurhmHQR+cWJk8e0"
    private static let fingerprintA = "SHA256:SaN3ZoTaaDS1pjUkrZlDvZQaPsEHElRGeW7KnkkHTI4"
    private static let keyB = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIG8WoBUuYeOt4/hnhxNz9PflvVHEFdSZ5RET2rgpy3q6"
    private static let fingerprintB = "SHA256:47boDle1+TYLeX7x+YrzRDRh0+j2cKOXu2WfbQORUvo"

    func testFingerprintMatchesSSHKeygen() throws {
        XCTAssertEqual(try SSHHostKeyVerifier.fingerprint(of: NIOSSHPublicKey(openSSHPublicKey: Self.keyA)), Self.fingerprintA)
        XCTAssertEqual(try SSHHostKeyVerifier.fingerprint(of: NIOSSHPublicKey(openSSHPublicKey: Self.keyB)), Self.fingerprintB)
        XCTAssertEqual(
            SSHHostKeyVerifier.fingerprint(blob: Data()), "SHA256:47DEQpj8HBSa+/TImW+5JCeuQeRkm5NMpJWZG3hSuFU"
        )
    }

    func testFingerprintOfUnreadableKeyIsAnError() throws {
        XCTAssertEqual(try SSHHostKeyVerifier.fingerprint(openSSHPublicKey: Self.keyA), Self.fingerprintA)
        for line in ["", "ssh-ed25519", "ssh-ed25519 !!!", "ssh-ed25519 ="] {
            XCTAssertThrowsError(try SSHHostKeyVerifier.fingerprint(openSSHPublicKey: line), line) {
                XCTAssertEqual($0.localizedDescription, "clé d’hôte SSH illisible")
            }
        }
    }

    func testHostKeyDecision() {
        XCTAssertEqual(SSHHostKeyVerifier.decide(stored: nil, presented: Self.fingerprintA), .ask)
        XCTAssertEqual(SSHHostKeyVerifier.decide(stored: Self.fingerprintA, presented: Self.fingerprintA), .trust)
        XCTAssertEqual(
            SSHHostKeyVerifier.decide(stored: Self.fingerprintA, presented: Self.fingerprintB),
            .changed(old: Self.fingerprintA)
        )
        XCTAssertEqual(SSHHostKeyVerifier.identifier(host: "Demo.Example.com", port: 2222), "demo.example.com:2222")
        let message = SSHHostKeyVerifier.changedMessage(id: "h:22", old: "OLD", new: "NEW")
        for part in ["Clé d’hôte SSH modifiée", "OLD", "NEW", "known_hosts.json", "« h:22 »"] {
            XCTAssertTrue(message.contains(part), part)
        }
    }

    /// Runs `SSHTunnel.verified` with a handshake that only presents `key`, and no server.
    /// `whileOpening` and `whileAsking` let another connection change the store meanwhile.
    private func connect(
        key: String, store: MemoryHostKeys, accept: Bool, host: String = "h", port: Int = 22,
        whileOpening: @escaping @Sendable () -> Void = {}, whileAsking: @escaping @Sendable () -> Void = {}
    ) async throws -> (opened: Int, asked: [String]) {
        let presented = try NIOSSHPublicKey(openSSHPublicKey: key)
        let asked = Asked()
        let verifier = SSHHostKeyVerifier(store: store) { host, port, fingerprint in
            asked.add("\(host):\(port) \(fingerprint)")
            whileAsking()
            return accept
        }
        let loop = EmbeddedEventLoop()
        let opened = Asked()
        let target = SSHConfig.Host(hostname: host, port: port, user: nil, identityFiles: [], proxyJump: nil)
        try await SSHTunnel.verified(target, verifier) { validator -> Void in
            opened.add("")
            whileOpening()
            let promise = loop.makePromise(of: Void.self)
            validator.validateHostKey(hostKey: presented, validationCompletePromise: promise)
            try await promise.futureResult.get()
        }
        return (opened.values.count, asked.values)
    }

    func testUnknownHostKeyIsAskedThenStored() async throws {
        let store = MemoryHostKeys()
        let result = try await connect(key: Self.keyA, store: store, accept: true, host: "Demo", port: 2222)
        XCTAssertEqual(result.asked, ["Demo:2222 \(Self.fingerprintA)"])
        XCTAssertEqual(result.opened, 2)
        XCTAssertEqual(store.entries, ["demo:2222": Self.fingerprintA])
    }

    func testUnknownHostKeyRefusedIsNotStored() async throws {
        let store = MemoryHostKeys()
        do {
            _ = try await connect(key: Self.keyA, store: store, accept: false)
            XCTFail("should be refused")
        } catch {
            XCTAssertEqual(error.localizedDescription, "Connexion annulée : clé d’hôte SSH non acceptée")
        }
        XCTAssertTrue(store.entries.isEmpty)
    }

    func testKnownHostKeyConnectsWithoutAsking() async throws {
        let store = MemoryHostKeys(["h:22": Self.fingerprintA])
        let result = try await connect(key: Self.keyA, store: store, accept: false)
        XCTAssertEqual(result.asked, [])
        XCTAssertEqual(result.opened, 1)
    }

    func testChangedHostKeyIsRefusedWithoutAsking() async throws {
        let store = MemoryHostKeys(["h:22": Self.fingerprintA])
        let asked = Asked()
        let verifier = SSHHostKeyVerifier(store: store) { _, _, _ in
            asked.add("asked")
            return true
        }
        let presented = try NIOSSHPublicKey(openSSHPublicKey: Self.keyB)
        let loop = EmbeddedEventLoop()
        let target = SSHConfig.Host(hostname: "h", port: 22, user: nil, identityFiles: [], proxyJump: nil)
        do {
            try await SSHTunnel.verified(target, verifier) { validator -> Void in
                let promise = loop.makePromise(of: Void.self)
                validator.validateHostKey(hostKey: presented, validationCompletePromise: promise)
                // Like Citadel, which reports a refused key as a generic failure.
                do { try await promise.futureResult.get() } catch { throw SwiftEngineError.failure("handshake") }
            }
            XCTFail("should be refused")
        } catch {
            assertChanged(error)
        }
        XCTAssertTrue(asked.values.isEmpty)
        XCTAssertEqual(store.entries, ["h:22": Self.fingerprintA])
    }

    func testSameKeyRecordedMeanwhileConnectsWithoutAsking() async throws {
        let store = MemoryHostKeys()
        let result = try await connect(key: Self.keyA, store: store, accept: false, whileOpening: {
            store.put(Self.fingerprintA, for: "h:22")
        })
        XCTAssertEqual(result.asked, [])
        XCTAssertEqual(result.opened, 2)
    }

    func testOtherKeyRecordedBeforeAskingIsRefused() async throws {
        let store = MemoryHostKeys()
        do {
            _ = try await connect(key: Self.keyB, store: store, accept: true, whileOpening: {
                store.put(Self.fingerprintA, for: "h:22")
            })
            XCTFail("should be refused")
        } catch {
            assertChanged(error)
        }
        XCTAssertEqual(store.entries, ["h:22": Self.fingerprintA])
    }

    func testOtherKeyRecordedWhileAskingIsNotReplaced() async throws {
        let store = MemoryHostKeys()
        do {
            let result = try await connect(key: Self.keyB, store: store, accept: true, whileAsking: {
                store.put(Self.fingerprintA, for: "h:22")
            })
            XCTFail("should be refused, opened \(result.opened)")
        } catch {
            assertChanged(error)
        }
        XCTAssertEqual(store.entries, ["h:22": Self.fingerprintA])
    }

    func testChangedHostKeyKeepsItsCaseThroughTheEngine() {
        let changed = SSHHostKeyVerifier.changed(id: "h:22", old: "OLD", new: "NEW")
        guard case .hostKeyChanged(let message) = SwiftEngine.reported(changed) else {
            return XCTFail("hostKeyChanged expected")
        }
        XCTAssertEqual(message, changed.localizedDescription)
        guard case .failure("x") = SwiftEngine.reported(SwiftEngineError.failure("x")) else {
            return XCTFail("failure expected")
        }
    }

    private func assertChanged(_ error: Error, file: StaticString = #filePath, line: UInt = #line) {
        guard case .hostKeyChanged(let message)? = error as? SwiftEngineError else {
            return XCTFail("hostKeyChanged expected, got \(error)", file: file, line: line)
        }
        XCTAssertTrue(message.contains(Self.fingerprintA) && message.contains(Self.fingerprintB), message, file: file, line: line)
        XCTAssertTrue(message.hasPrefix(SSHHostKeyVerifier.changedTitle), message, file: file, line: line)
    }

    func testUnreadableKnownHostsIsAnError() async throws {
        let store = MemoryHostKeys()
        store.failure = "illisible"
        do {
            _ = try await connect(key: Self.keyA, store: store, accept: true)
            XCTFail("should fail")
        } catch {
            XCTAssertTrue(error.localizedDescription.hasPrefix("known_hosts.json illisible"))
        }
    }

    func testEngineRefusesTunnelWithoutVerifier() async {
        let params: [String: Any] = [
            "connection": "a", "uri": "mongodb://localhost",
            "ssh": ["host": "h", "user": "u", "mongoHost": "localhost", "mongoPort": 27017],
        ]
        await assertFailure(SwiftEngine(journalURL: nil), params, "vérification de la clé d’hôte SSH indisponible")
    }

    // MARK: - connections.connect, before any network

    func testConnectSSHParams() async {
        let engine = SwiftEngine(journalURL: nil)
        engine.hostKeyVerifier = SSHHostKeyVerifier(store: MemoryHostKeys()) { _, _, _ in false }
        let base: [String: Any] = ["connection": "a", "uri": "mongodb://localhost"]
        func with(_ ssh: Any) -> [String: Any] { base.merging(["ssh": ssh]) { $1 } }
        let tunnel: [String: Any] = ["host": "h", "user": "u", "mongoHost": "localhost", "mongoPort": 27017]

        await assertFailure(engine, with("x"), "ssh illisible")
        await assertFailure(engine, with(["host": "h"]), "port Mongo manquant")
        await assertFailure(engine, with(["mongoHost": "m", "mongoPort": 27017]), "host manquant")
        await assertFailure(engine, with(["host": "h", "mongoPort": 27017]), "mongoHost manquant")
        var srv = with(tunnel)
        srv["uri"] = "mongodb+srv://cluster.example.com"
        await assertFailure(engine, srv, "mongodb+srv n’est pas pris en charge à travers un tunnel SSH.")
        var tls = with(tunnel)
        tls["uri"] = "mongodb://localhost/?tls=true"
        await assertFailure(engine, tls, "le tunnel ne gère pas TLS")
        await assertFailure(engine, with(tunnel.merging(["user": ""]) { $1 }), "utilisateur SSH manquant")
        await assertFailure(engine, with(tunnel), SSHTunnel.keyMissing)
        await assertFailure(engine, with(tunnel.merging(["password": "p"]) { $1 }), SSHTunnel.passwordRefused)
        await assertFailure(
            engine,
            with(tunnel.merging(["password": "p", "privateKey": Data(Self.rsaPEM.utf8)]) { $1 }),
            SSHTunnel.passwordRefused
        )
        await assertFailure(
            engine, with(tunnel.merging(["privateKey": Data(Self.rsaPEM.utf8)]) { $1 }), SSHPrivateKey.rsaUnsupported
        )
        await assertFailure(
            engine,
            with(tunnel.merging(["privateKey": Data(Self.ed25519Encrypted.utf8), "passphrase": "wrong"]) { $1 }),
            "passphrase incorrecte"
        )
        let viaConfig: [String: Any] = [
            "host": "demo", "mongoHost": "localhost", "mongoPort": 27017,
            "config": "Host demo\n  User\n",
        ]
        await assertFailure(engine, with(viaConfig), "utilisateur SSH manquant")
    }

    // MARK: - Local server

    /// A server that answers with an invalid banner: the handshake fails and the client socket is closed.
    func testBogusServerFailsAndClosesTheSocket() async throws {
        let closed = MultiThreadedEventLoopGroup.singleton.next().makePromise(of: Void.self)
        let server = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer { $0.pipeline.addHandler(BogusBanner(closed: closed)) }
            .bind(host: "127.0.0.1", port: 0)
            .get()
        defer { server.close(promise: nil) }
        let port = try XCTUnwrap(server.localAddress?.port)
        let request = SSHTunnel.Request(
            host: "bogus", user: "u", mongoHost: "127.0.0.1", mongoPort: 27017, passphrase: nil,
            config: "Host bogus\n  HostName 127.0.0.1\n  Port \(port)\n", privateKey: Data(Self.ed25519.utf8),
            jumpPrivateKey: nil
        )
        let verifier = SSHHostKeyVerifier(store: MemoryHostKeys()) { _, _, _ in true }
        let start = Date()
        do {
            try await SSHTunnel.open(request, verifier: verifier).close()
            XCTFail("should fail")
        } catch {
            XCTAssertTrue(error is SwiftEngineError, "\(error)")
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
        let timeout = closed.futureResult.eventLoop.scheduleTask(in: .seconds(2)) {
            closed.fail(ChannelError.connectTimeout(.seconds(2)))
        }
        try await closed.futureResult.get()
        timeout.cancel()
    }

    /// The test stops at the SSH step against that server, and nothing stays open.
    func testConnectionTestFailsAtTheSSHStep() async throws {
        let closed = MultiThreadedEventLoopGroup.singleton.next().makePromise(of: Void.self)
        let server = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer { $0.pipeline.addHandler(BogusBanner(closed: closed)) }
            .bind(host: "127.0.0.1", port: 0)
            .get()
        defer { server.close(promise: nil) }
        let port = try XCTUnwrap(server.localAddress?.port)
        let engine = SwiftEngine(journalURL: nil)
        engine.hostKeyVerifier = SSHHostKeyVerifier(store: MemoryHostKeys()) { _, _, _ in true }
        let ssh: [String: Any] = [
            "host": "bogus", "user": "u", "mongoHost": "127.0.0.1", "mongoPort": 27017,
            "config": "Host bogus\n  HostName 127.0.0.1\n  Port \(port)\n", "privateKey": Data(Self.ed25519.utf8),
        ]
        let steps = try await call(engine, "connections.test", ["uri": "mongodb://127.0.0.1:27017", "ssh": ssh])
            as? [[String: Any]]
        XCTAssertEqual(steps?.map { $0["step"] as? String }, ["dns", "tcp", "ssh", "auth", "ping"])
        XCTAssertEqual(steps?.map { $0["status"] as? String }, ["ok", "ok", "failed", "pending", "pending"])
        XCTAssertTrue((steps?[2]["message"] as? String)?.hasPrefix("tunnel SSH") == true, "\(String(describing: steps))")
        let timeout = closed.futureResult.eventLoop.scheduleTask(in: .seconds(2)) {
            closed.fail(ChannelError.connectTimeout(.seconds(2)))
        }
        try await closed.futureResult.get()
        timeout.cancel()
    }

    private final class BogusBanner: ChannelInboundHandler, Sendable {
        typealias InboundIn = ByteBuffer
        let closed: EventLoopPromise<Void>

        init(closed: EventLoopPromise<Void>) {
            self.closed = closed
        }

        func channelActive(context: ChannelHandlerContext) {
            context.writeAndFlush(NIOAny(ByteBuffer(string: "SSH-1.0-bogus\r\n")), promise: nil)
        }

        func channelInactive(context: ChannelHandlerContext) {
            closed.succeed(())
        }
    }

    // MARK: - Live sshd (SSH_TEST_HOST)

    /// SSH_TEST_HOST, SSH_TEST_USER, SSH_TEST_KEY (path of an ed25519 key), SSH_TEST_PASSPHRASE (optional),
    /// SSH_TEST_MONGO_URI (Mongo as seen from the SSH server, e.g. mongodb://localhost:27017).
    func testTunnelLive() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let host = environment["SSH_TEST_HOST"] else { throw XCTSkip("SSH_TEST_HOST not set") }
        guard let user = environment["SSH_TEST_USER"], let keyPath = environment["SSH_TEST_KEY"],
              let uri = environment["SSH_TEST_MONGO_URI"] else {
            return XCTFail("SSH_TEST_USER, SSH_TEST_KEY and SSH_TEST_MONGO_URI are required with SSH_TEST_HOST")
        }
        let key = try Data(contentsOf: URL(fileURLWithPath: (keyPath as NSString).expandingTildeInPath))
        let mongo = try XCTUnwrap(ConnectionSettings(uri).hosts.first)
        var ssh: [String: Any] = [
            "host": host, "user": user, "mongoHost": mongo.hostname, "mongoPort": mongo.port, "privateKey": key,
        ]
        if let passphrase = environment["SSH_TEST_PASSPHRASE"] { ssh["passphrase"] = passphrase }
        let engine = SwiftEngine(journalURL: nil)
        engine.hostKeyVerifier = SSHHostKeyVerifier(store: MemoryHostKeys()) { _, _, _ in true }
        let params: [String: Any] = ["connection": "a", "uri": uri, "ssh": ssh]

        _ = try await call(engine, "connections.connect", params)
        let databases = try await call(engine, "databases.list", ["connection": "a"]) as? [String]
        XCTAssertFalse(databases?.isEmpty ?? true)
        _ = try await call(engine, "connections.disconnect", ["connection": "a"])
        await assertFailure(engine, "databases.list", ["connection": "a"], "aucune connexion")

        if environment["SSH_TEST_PASSPHRASE"] != nil {
            ssh["passphrase"] = "wrong passphrase"
            await assertFailure(engine, params.merging(["ssh": ssh]) { $1 }, "passphrase incorrecte")
        }
    }

    /// Host key on first use through Citadel: asked once without waiting for its 10 s handshake limit, then
    /// trusted, and refused when the store holds another key. With SSH_TEST_JUMP (a ProxyJump value such as
    /// `user@bastion`), the target is reached through that jump host.
    func testHostKeyLive() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let host = environment["SSH_TEST_HOST"] else { throw XCTSkip("SSH_TEST_HOST not set") }
        guard let user = environment["SSH_TEST_USER"], let keyPath = environment["SSH_TEST_KEY"] else {
            return XCTFail("SSH_TEST_USER and SSH_TEST_KEY are required with SSH_TEST_HOST")
        }
        let key = try Data(contentsOf: URL(fileURLWithPath: (keyPath as NSString).expandingTildeInPath))
        var request = SSHTunnel.Request(
            host: host, user: user, mongoHost: "127.0.0.1", mongoPort: 27017,
            passphrase: environment["SSH_TEST_PASSPHRASE"], config: "", privateKey: key, jumpPrivateKey: nil
        )
        if let jump = environment["SSH_TEST_JUMP"] {
            request.host = "target"
            request.config = "Host target\n  HostName \(host)\n  ProxyJump \(jump)\n"
            request.jumpPrivateKey = key
        }
        let id = SSHHostKeyVerifier.identifier(host: host, port: 22)
        let store = MemoryHostKeys()
        let asked = Asked()
        let verifier = SSHHostKeyVerifier(store: store) { host, port, fingerprint in
            asked.add("\(host):\(port) \(fingerprint)")
            return true
        }

        let start = Date()
        try await SSHTunnel.open(request, verifier: verifier).close()
        XCTAssertLessThan(Date().timeIntervalSince(start), 10)
        XCTAssertNotNil(store.entries[id])
        XCTAssertEqual(asked.values.count, store.entries.count)
        try await SSHTunnel.open(request, verifier: verifier).close()
        XCTAssertEqual(asked.values.count, store.entries.count)

        let wrong = MemoryHostKeys(store.entries.merging([id: Self.fingerprintA]) { $1 })
        let askedAgain = Asked()
        do {
            try await SSHTunnel.open(request, verifier: SSHHostKeyVerifier(store: wrong) { _, _, _ in
                askedAgain.add("asked")
                return true
            }).close()
            XCTFail("should be refused")
        } catch {
            guard case .hostKeyChanged? = error as? SwiftEngineError else { return XCTFail("\(error)") }
        }
        XCTAssertEqual(askedAgain.values, [])
        XCTAssertEqual(wrong.entries[id], Self.fingerprintA)
    }

    // MARK: - Helpers

    private final class Asked: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String] = []
        var values: [String] { lock.withLock { items } }
        func add(_ item: String) { lock.withLock { items.append(item) } }
    }

    private final class MemoryHostKeys: SSHHostKeyStore, @unchecked Sendable {
        private let lock = NSLock()
        private var map: [String: String]
        var failure: String?
        var entries: [String: String] { lock.withLock { map } }

        init(_ map: [String: String] = [:]) { self.map = map }

        func fingerprint(for id: String) throws -> String? {
            if let failure { throw SwiftEngineError.failure(failure) }
            return lock.withLock { map[id] }
        }

        func save(_ fingerprint: String, for id: String) throws -> String {
            lock.withLock {
                if let existing = map[id] { return existing }
                map[id] = fingerprint
                return fingerprint
            }
        }

        func put(_ fingerprint: String, for id: String) {
            lock.withLock { map[id] = fingerprint }
        }
    }

    private func call(_ engine: SwiftEngine, _ method: String, _ params: [String: Any]) async throws -> Any {
        try await withCheckedThrowingContinuation { continuation in
            engine.request(method: method, params: params) { continuation.resume(with: $0) }
        }
    }

    private func assertFailure(
        _ engine: SwiftEngine,
        _ params: [String: Any],
        _ message: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        await assertFailure(engine, "connections.connect", params, message, file: file, line: line)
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

    private static func crlf(_ text: String) -> String {
        text.replacingOccurrences(of: "\n", with: "\r\n")
    }

    // Throwaway keys generated for these tests only.
    private static let rsaPKCS8 = """
        -----BEGIN PRIVATE KEY-----
        MIIBVQIBADANBgkqhkiG9w0BAQEFAASCAT8wggE7AgEAAkEAuomlcSoJHE9ypSTw
        NfX0GyMGj89vCYf1tWxnv4QAcMG+FnR9pzuPsi/jQZw4h77/b9wZexwahNYuddFZ
        jLBo0QIDAQABAkAPWxNufGphlTy30ZGgr42XyktY/VeDrliQxcrInkI3Befwfhb3
        H171E7aLcsjcMqvp9pHgJzyw+vWU2XeulQ5dAiEA49ZE+wMeSyxH6LH+ZHPn7TX9
        OTkh32k2N6/QAym3SysCIQDRmH28YRjZ1MkzZmnCeVA1jBSxiAKjHGaRkZ3arbit
        8wIgDe/ojlZVfxG5YGGrBygT8u3PjLWS/eCowWVO2zKtFLsCIQCfFm/ZnJmQPcK6
        EPIVep83BaxvVB0sUVJJC44Vfea/oQIhAL1V/X1cP9B4Ag599fDFBPGVxZSRonfk
        3TlUJefiCa17
        -----END PRIVATE KEY-----
        """

    /// The RFC 8410 example key.
    private static let ed25519PKCS8 = """
        -----BEGIN PRIVATE KEY-----
        MC4CAQAwBQYDK2VwBCIEINTuctv5E1hK1bbY8fdp+K06/nwoy/HU++CXqI9EdVhC
        -----END PRIVATE KEY-----
        """

    private static let rsaPEM = """
        -----BEGIN RSA PRIVATE KEY-----
        MIICXQIBAAKBgQC7
        -----END RSA PRIVATE KEY-----
        """

    private static let rsaOpenSSH = """
        -----BEGIN OPENSSH PRIVATE KEY-----
        b3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAAAEbm9uZQAAAAAAAAABAAAAlwAAAAdzc2gtcn
        NhAAAAAwEAAQAAAIEAxc7W6O5dz3CYBVfo9pq2zPGm9huTkzuk+GR8Oue3Kz7ZgiAOQerd
        DnXDPFmHGLijimeRwjoSY4Gk/7dIYkLvcovgBEhaQJHvzUoXYM5hqRLUSep7KTe59dJId4
        X0jRdlcvq21VzGzPfxvIDSvZdAHCcC7MXYCzI5i/a1dr1/2D0AAAH4iGGPWYhhj1kAAAAH
        c3NoLXJzYQAAAIEAxc7W6O5dz3CYBVfo9pq2zPGm9huTkzuk+GR8Oue3Kz7ZgiAOQerdDn
        XDPFmHGLijimeRwjoSY4Gk/7dIYkLvcovgBEhaQJHvzUoXYM5hqRLUSep7KTe59dJId4X0
        jRdlcvq21VzGzPfxvIDSvZdAHCcC7MXYCzI5i/a1dr1/2D0AAAADAQABAAAAgBcnMcKL/B
        EG1dRySMNsso7kji1qZuip55JneJ8QdkEqlx0DEYgnrH4/zH1o4UZEfmf53XbFg1eAWkbQ
        NjnCKfKirbeLc7tX4+YcfbOyYnM0AeTf8fdax29hX30sEYe2gt5WiIgF4zrpmg+h821nr+
        Pur7IOPGfP9Uv2jeLuTBPhAAAAQFk3MAqob9udEz3uSlIx/rE7+gOkeZDtMk8uenZ6q6iP
        KOSetEhaD3xAudvDXbVicsG2gc2LSsqM5U7SjqAaTz0AAABBAOvh6bxOHW9uwtgXedBtjy
        qNcyc/LAxPPRnjGLrS2tCjGrqxR75Pez33jtk2GwLnljzvKjq89BMDLAonA3E2S+kAAABB
        ANatoqJdRcEuk9OeyEDLKr7CFleuJWRS6/QR/Nwx46qOhbkrAwrrBzYfpdQYZs48tAQNqV
        DsGa3xVGpgJYi5eTUAAAAAAQID
        -----END OPENSSH PRIVATE KEY-----
        """

    private static let ed25519 = """
        -----BEGIN OPENSSH PRIVATE KEY-----
        b3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAAAEbm9uZQAAAAAAAAABAAAAMwAAAAtzc2gtZW
        QyNTUxOQAAACC8B+DOihVCiJQN1NfRhwQImH7xj2Ji6mUY9iaOFStr3wAAAIg7E+zrOxPs
        6wAAAAtzc2gtZWQyNTUxOQAAACC8B+DOihVCiJQN1NfRhwQImH7xj2Ji6mUY9iaOFStr3w
        AAAEDUhYE28KrlAEZOqoUiOKSkBedFothgEYR/bvTd7HiVO7wH4M6KFUKIlA3U19GHBAiY
        fvGPYmLqZRj2Jo4VK2vfAAAAAAECAwQF
        -----END OPENSSH PRIVATE KEY-----
        """

    /// Passphrase: "test".
    private static let ed25519Encrypted = """
        -----BEGIN OPENSSH PRIVATE KEY-----
        b3BlbnNzaC1rZXktdjEAAAAACmFlczI1Ni1jdHIAAAAGYmNyeXB0AAAAGAAAABAwWd9W2b
        uNI2r6tKTjTvbXAAAAGAAAAAEAAAAzAAAAC3NzaC1lZDI1NTE5AAAAIFrByPj9t/sf8IQR
        flvMjyTLIsEbBOHA4aARMWVLiZrlAAAAkHw4L/qP/ai33Oii6P4ZsYS4aGzRb1E9mM5pV3
        BvaDcWDajuflqIemJoSNqTZBoTXXWODERiVME6l3bkflOUhG8YmStJYS3eGBBFxoygiT3f
        WwC5r7hnw7CzcN75QzrPmqw9jzUqigAun054GWvV48B17tyWwktoSWWkgpwkKwEEFUvIsU
        LQDpVvGiHWNxGKYw==
        -----END OPENSSH PRIVATE KEY-----
        """
}
