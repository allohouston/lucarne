import Citadel
import Crypto
import MongoClient
import NIOCore
import NIOEmbedded
import NIOPosix
import NIOSSH
import Security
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

    /// The same RSA key in every format a user may hold, encrypted ones with the passphrase "secret".
    private static var rsaKeys: [(name: String, text: String, passphrase: String?)] {
        [
            ("OpenSSH", rsaOpenSSH, nil), ("OpenSSH encrypted", rsaOpenSSHEncrypted, "secret"),
            ("PEM", rsaPEM, nil), ("PEM encrypted", rsaPEMEncrypted, "secret"),
            ("PKCS#8", rsaPKCS8, nil), ("PKCS#8 encrypted", rsaPKCS8Encrypted, "secret"),
        ]
    }

    private static func rsaKey(_ text: String, passphrase: String?) throws -> SSHRSAKey {
        if text.contains("OPENSSH") { return try SSHRSAKey.openSSH(Insecure.RSA.PrivateKey(sshRsa: text, decryptionKey: passphrase.map { Data($0.utf8) })) }
        return try XCTUnwrap(SSHRSAKey.pem(text, passphrase: passphrase))
    }

    /// Every format gives the key of `ssh-keygen -y`, and NIOSSH sends it as an rsa-sha2-256 key whose blob says ssh-rsa.
    func testRSAKeyFormats() throws {
        let blob = try XCTUnwrap(Data(base64Encoded: String(Self.rsaPublic.split(separator: " ")[1])))
        for (name, text, passphrase) in Self.rsaKeys {
            let key = try Self.rsaKey(text, passphrase: passphrase)
            XCTAssertEqual(Data(SSHRSAKey.sshString(Array("ssh-rsa".utf8)) + key.publicKeyBody), blob, name)
            let publicKey = NIOSSHPrivateKey(custom: SSHRSAPrivateKey(key: key)).publicKey
            XCTAssertEqual(String(openSSHPublicKey: publicKey), "rsa-sha2-256 " + blob.base64EncodedString(), name)
        }
    }

    /// The signature checks with Security.framework, independent from BoringSSL, as an RSA PKCS#1 v1.5 SHA-256 signature.
    func testRSASignature() throws {
        let der = try XCTUnwrap(Data(
            base64Encoded: Self.rsaPEM.split(separator: "\n").filter { !$0.hasPrefix("-----") }.joined()
        ))
        let attributes: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPrivate]
        let privateKey = try XCTUnwrap(SecKeyCreateWithData(der as CFData, attributes as CFDictionary, nil))
        let publicKey = try XCTUnwrap(SecKeyCopyPublicKey(privateKey))
        let message = Data("session id and user auth request".utf8)
        for (name, text, passphrase) in Self.rsaKeys {
            let signature = try Data(Self.rsaKey(text, passphrase: passphrase).signature(for: message))
            XCTAssertTrue(
                SecKeyVerifySignature(publicKey, .rsaSignatureMessagePKCS1v15SHA256, message as CFData, signature as CFData, nil), name
            )
        }
        XCTAssertEqual(SSHRSASignature.signaturePrefix, "rsa-sha2-256")
    }

    func testCRLFKey() throws {
        _ = try SSHPrivateKey.authentication(user: "u", key: Data(Self.crlf(Self.ed25519).utf8), passphrase: nil)
        _ = try SSHPrivateKey.authentication(user: "u", key: Data(Self.crlf(Self.ed25519Encrypted).utf8), passphrase: "test")
    }

    func testKeyAuthentication() throws {
        for (name, text, passphrase) in Self.rsaKeys {
            _ = try SSHPrivateKey.authentication(user: "u", key: Data(text.utf8), passphrase: passphrase)
            _ = try SSHPrivateKey.authentication(user: "u", key: Data(Self.crlf(text).utf8), passphrase: passphrase)
            guard passphrase != nil else { continue }
            XCTAssertThrowsError(try SSHPrivateKey.authentication(user: "u", key: Data(text.utf8), passphrase: nil), name) {
                XCTAssertEqual($0.localizedDescription, "passphrase requise", name)
            }
            XCTAssertThrowsError(try SSHPrivateKey.authentication(user: "u", key: Data(text.utf8), passphrase: "wrong"), name) {
                XCTAssertEqual($0.localizedDescription, "passphrase incorrecte", name)
            }
        }
        let encrypted = Data(Self.ed25519Encrypted.utf8)
        XCTAssertThrowsError(try SSHPrivateKey.authentication(user: "u", key: encrypted, passphrase: nil)) {
            XCTAssertEqual($0.localizedDescription, "passphrase requise")
        }
        XCTAssertThrowsError(try SSHPrivateKey.authentication(user: "u", key: encrypted, passphrase: "wrong")) {
            XCTAssertEqual($0.localizedDescription, "passphrase incorrecte")
        }
        _ = try SSHPrivateKey.authentication(user: "u", key: encrypted, passphrase: "test")
        _ = try SSHPrivateKey.authentication(user: "u", key: Data(Self.ed25519.utf8), passphrase: nil)
        let unreadable = "clé SSH illisible : seules les clés RSA et ed25519 sont prises en charge"
        for key in [Data("nope".utf8), Data([0xFF, 0xFE]), Data(Self.ed25519PKCS8.utf8)] {
            XCTAssertThrowsError(try SSHPrivateKey.authentication(user: "u", key: key, passphrase: nil)) {
                XCTAssertEqual($0.localizedDescription, unreadable)
            }
        }
        XCTAssertThrowsError(try SSHPrivateKey.authentication(user: "u", key: Data(Self.rsaTruncated.utf8), passphrase: nil)) {
            XCTAssertEqual($0.localizedDescription, "clé SSH illisible")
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
            engine, with(tunnel.merging(["privateKey": Data(Self.rsaTruncated.utf8)]) { $1 }), "clé SSH illisible"
        )
        await assertFailure(
            engine,
            with(tunnel.merging(["privateKey": Data(Self.rsaPEMEncrypted.utf8), "passphrase": "wrong"]) { $1 }),
            "passphrase incorrecte"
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

    private func tunnelError(host: String, port: Int, connectTimeout: TimeInterval?) async -> String? {
        let request = SSHTunnel.Request(
            host: host, user: "u", mongoHost: "127.0.0.1", mongoPort: 27017, passphrase: nil, config: "Host \(host)\n  Port \(port)\n",
            privateKey: Data(Self.ed25519.utf8), jumpPrivateKey: nil, connectTimeout: connectTimeout
        )
        let verifier = SSHHostKeyVerifier(store: MemoryHostKeys()) { _, _, _ in true }
        do {
            try await SSHTunnel.open(request, verifier: verifier).close()
            return nil
        } catch SwiftEngineError.failure(let message) {
            return message
        } catch {
            return "\(error)"
        }
    }

    /// No server listens on the port: the message says the host refuses, with its name and port.
    func testRefusedSSHHostSaysSo() async throws {
        let server = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .bind(host: "127.0.0.1", port: 0)
            .get()
        let port = try XCTUnwrap(server.localAddress?.port)
        try await server.close()
        let message = await tunnelError(host: "127.0.0.1", port: port, connectTimeout: 2)
        XCTAssertEqual(message, SSHTunnel.refused(host: "127.0.0.1", port: port))
        XCTAssertTrue(message?.contains("(port \(port))") == true, "\(String(describing: message))")
    }

    /// A host that does not answer (a VPN that is not connected) fails after the connect timeout, not the system's.
    func testUnreachableSSHHostFailsWithinTheTimeout() async {
        let start = Date()
        let message = await tunnelError(host: "10.255.255.1", port: 22, connectTimeout: 1)
        XCTAssertEqual(message, SSHTunnel.unreachable(host: "10.255.255.1", port: 22))
        XCTAssertLessThan(Date().timeIntervalSince(start), 4)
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

    /// SSH_TEST_HOST, SSH_TEST_USER, SSH_TEST_KEY (path of an RSA or ed25519 key), SSH_TEST_PASSPHRASE (optional),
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

    /// A hardened OpenSSH server that offers only encrypt-then-MAC MACs (and no NIST curve): with AES-GCM the MAC is
    /// not used, but the negotiation still needs a MAC name in common, and Lucarne offered only "hmac-sha2-256"
    /// (NIOSSHError.keyExchangeNegotiationFailure). Runs a local sshd as the current user, and a temporary mongod.
    func testTunnelThroughServerWithEncryptThenMACOnly() async throws {
        try await tunnelThroughLocalSSHD(algorithms: """
        KexAlgorithms sntrup761x25519-sha512@openssh.com,curve25519-sha256@libssh.org,curve25519-sha256,diffie-hellman-group18-sha512,diffie-hellman-group16-sha512
        HostKeyAlgorithms rsa-sha2-512,rsa-sha2-256,ssh-ed25519
        Ciphers chacha20-poly1305@openssh.com,aes256-gcm@openssh.com,aes128-gcm@openssh.com,aes256-ctr,aes192-ctr,aes128-ctr
        MACs hmac-sha2-512-etm@openssh.com,hmac-sha2-256-etm@openssh.com,umac-128-etm@openssh.com
        """)
    }

    /// The same through an OpenSSH server with its default algorithms.
    func testTunnelThroughServerWithDefaultAlgorithms() async throws {
        try await tunnelThroughLocalSSHD(algorithms: "")
    }

    private func tunnelThroughLocalSSHD(algorithms: String) async throws {
        let sshd = "/usr/sbin/sshd"
        guard FileManager.default.isExecutableFile(atPath: sshd) else { throw XCTSkip("sshd not installed") }
        let mongod = try await TemporaryMongod.start()
        defer { mongod.stop() }
        let directory = URL(fileURLWithPath: "/tmp/lucarne-sshd-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        func run(_ path: String, _ arguments: [String]) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: path)
            process.arguments = arguments
            try process.run()
            process.waitUntilExit()
        }
        for name in ["host_key", "user_key"] {
            try run("/usr/bin/ssh-keygen", ["-q", "-t", "ed25519", "-N", "", "-f", directory.appendingPathComponent(name).path])
        }
        try FileManager.default.copyItem(at: directory.appendingPathComponent("user_key.pub"), to: directory.appendingPathComponent("authorized_keys"))
        let probe = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton).bind(host: "127.0.0.1", port: 0).get()
        let port = try XCTUnwrap(probe.localAddress?.port)
        try await probe.close()
        let config = """
        Port \(port)
        ListenAddress 127.0.0.1
        HostKey \(directory.path)/host_key
        AuthorizedKeysFile \(directory.path)/authorized_keys
        PidFile \(directory.path)/sshd.pid
        PasswordAuthentication no
        KbdInteractiveAuthentication no
        UsePAM no
        StrictModes no
        AllowTcpForwarding yes
        \(algorithms)

        """
        try config.write(to: directory.appendingPathComponent("sshd_config"), atomically: true, encoding: .utf8)
        let server = Process()
        server.executableURL = URL(fileURLWithPath: sshd)
        server.arguments = ["-D", "-f", directory.appendingPathComponent("sshd_config").path, "-E", directory.appendingPathComponent("sshd.log").path]
        try server.run()
        defer { server.terminate(); server.waitUntilExit() }
        let deadline = Date().addingTimeInterval(10)
        while (try? await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton).connect(host: "127.0.0.1", port: port).get().close()) == nil {
            guard server.isRunning, Date() < deadline else { return XCTFail("sshd did not start") }
            try await Task.sleep(nanoseconds: 100_000_000)
        }

        let engine = SwiftEngine(journalURL: nil)
        engine.hostKeyVerifier = SSHHostKeyVerifier(store: MemoryHostKeys()) { _, _, _ in true }
        let ssh: [String: Any] = [
            "host": "hardened", "user": NSUserName(), "mongoHost": "127.0.0.1", "mongoPort": mongod.port,
            "privateKey": try Data(contentsOf: directory.appendingPathComponent("user_key")),
            "config": "Host hardened\n  HostName 127.0.0.1\n  Port \(port)\n",
        ]
        let params: [String: Any] = ["connection": "a", "uri": "mongodb://127.0.0.1:\(mongod.port)", "ssh": ssh]
        _ = try await call(engine, "connections.connect", params)
        let databases = try await call(engine, "databases.list", ["connection": "a"]) as? [String]
        XCTAssertTrue(databases?.contains("admin") ?? false, "\(String(describing: databases))")
        _ = try await call(engine, "connections.disconnect", ["connection": "a"])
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

    // Throwaway keys generated for these tests only: one 1024-bit RSA key, converted with ssh-keygen -m and openssl pkcs8.
    private static let rsaPublic = """
        ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAAAgQCdo81P+VnTTI8W2gTfGMN+eMgWa7SRe6z3SszEGJrs4tD64SMvBANgMFjPdT3ZwK6HkJ3jHrEjnJTzVU8I7OQfki36geX7EjKRpKMn7edvyI8JNpzrP+3YZ1IziRoGtk8WjyesR8Ss3q5j7CWuYJxEe8mvWre2caHvWJ6K+4nHCQ==
        """

    private static let rsaOpenSSH = """
        -----BEGIN OPENSSH PRIVATE KEY-----
        b3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAAAEbm9uZQAAAAAAAAABAAAAlwAAAAdzc2gtcn
        NhAAAAAwEAAQAAAIEAnaPNT/lZ00yPFtoE3xjDfnjIFmu0kXus90rMxBia7OLQ+uEjLwQD
        YDBYz3U92cCuh5Cd4x6xI5yU81VPCOzkH5It+oHl+xIykaSjJ+3nb8iPCTac6z/t2GdSM4
        kaBrZPFo8nrEfErN6uY+wlrmCcRHvJr1q3tnGh71ieivuJxwkAAAH42niUlNp4lJQAAAAH
        c3NoLXJzYQAAAIEAnaPNT/lZ00yPFtoE3xjDfnjIFmu0kXus90rMxBia7OLQ+uEjLwQDYD
        BYz3U92cCuh5Cd4x6xI5yU81VPCOzkH5It+oHl+xIykaSjJ+3nb8iPCTac6z/t2GdSM4ka
        BrZPFo8nrEfErN6uY+wlrmCcRHvJr1q3tnGh71ieivuJxwkAAAADAQABAAAAgAzRcfNr0i
        sFUalJBxZg/Bx/k72G+oLN7K2bDnVvjsFuXBHaVrMO/3tF0yLjZKkdKtPpJX1/VGYR6Ga0
        7B1MrevmlEbNkqu6sACJA+O/LwdyuoPxmgqNro6X1FyQPJCc/aa99lKSGUniw+IXbMveMN
        7IU+VfW4BYT2EAWtQ38BTVAAAAQQCTaucd1nvCU/9Hi1mU08cxxhK/sGsRX1ew7ShULLYT
        AjOxYnW4lwi+DCuDeYdTWdQZLxfvxSBn6ChjS7EOXFAsAAAAQQDQzSEtymkhiKdtmpnWuV
        Mvufba/oA4TXqE2JqT47cpe0wbEf6I/a4VzfoyF4o5s11N5NpRawA18BIZJL7/nV7HAAAA
        QQDBRhKldoqe9lWU1U8PT/81cPlfOPPDHhJZRxbvfUWIArzggXPi0DgwUNTKfW7/VpPScW
        il6be7QG3btPQPURuvAAAAAAEC
        -----END OPENSSH PRIVATE KEY-----
        """

    private static let rsaOpenSSHEncrypted = """
        -----BEGIN OPENSSH PRIVATE KEY-----
        b3BlbnNzaC1rZXktdjEAAAAACmFlczI1Ni1jdHIAAAAGYmNyeXB0AAAAGAAAABD4zeyN32
        kfVJjFsEGm1WgHAAAAGAAAAAEAAACXAAAAB3NzaC1yc2EAAAADAQABAAAAgQCdo81P+VnT
        TI8W2gTfGMN+eMgWa7SRe6z3SszEGJrs4tD64SMvBANgMFjPdT3ZwK6HkJ3jHrEjnJTzVU
        8I7OQfki36geX7EjKRpKMn7edvyI8JNpzrP+3YZ1IziRoGtk8WjyesR8Ss3q5j7CWuYJxE
        e8mvWre2caHvWJ6K+4nHCQAAAgBkJ/sCl/eykObs2zSED7SV/yF7AR6XHp3NlLNoLBNzTQ
        JCNkOZTBR5TGw9sk/on7Ok4gfzykzPdo4WjU1v1j+ZfB39hPJDihqPQ/ADBKmSgLNkibVp
        bxC/nSPgo7RA5KzTzLTVrDF703G3ord23Z/5vmqeYExKBHrGvm5G/llAjOnBnyOnNcwqye
        vsQnuMcSh9UpyMnTbAY6xi+qrz9JcycM8FwEfMqExcj3xGjnnQXjTbcGgrfKfH3P3GrAy1
        cERwBZLWcO2D6iMPmz3r74tLpdCfDGnvbDuNt43T7AxgAnW+luc7s+XyC/KD/mMyc6O0LZ
        KKuocEbUKMJIFYgkSITLPIE9Km6cGTV5rAPbTfzyIjbsD2MhqBSGnHZ+m1TZMnv1b3D1wY
        FII6iaADBzmTfM9+JZJjZ3K1D3Re4bQygexaEKo9+5RUsUI6QBDrhIwILenigaRRgAqKQL
        j/cD8gnUTyywZX/ibDGa3fyP6dWJqFkdN43G66OWmTbctg9NyeSdT+ZQLQxQjV5pK2ppcY
        iPQw8W6v3zPzjPmNKi7Ky6EQx8Jdz8vDY2NineBvOlqt41YlBRmUB10smKI4hfmG7UHnKG
        AdzG//skcDTvE9LlaPu17RpkzNbSDqa8JiksfviwWYaMobIGz/YGW0AgQPOMSfBYvKazIs
        wpuIbFcmRA==
        -----END OPENSSH PRIVATE KEY-----
        """

    private static let rsaPEM = """
        -----BEGIN RSA PRIVATE KEY-----
        MIICXQIBAAKBgQCdo81P+VnTTI8W2gTfGMN+eMgWa7SRe6z3SszEGJrs4tD64SMv
        BANgMFjPdT3ZwK6HkJ3jHrEjnJTzVU8I7OQfki36geX7EjKRpKMn7edvyI8JNpzr
        P+3YZ1IziRoGtk8WjyesR8Ss3q5j7CWuYJxEe8mvWre2caHvWJ6K+4nHCQIDAQAB
        AoGADNFx82vSKwVRqUkHFmD8HH+TvYb6gs3srZsOdW+OwW5cEdpWsw7/e0XTIuNk
        qR0q0+klfX9UZhHoZrTsHUyt6+aURs2Sq7qwAIkD478vB3K6g/GaCo2ujpfUXJA8
        kJz9pr32UpIZSeLD4hdsy94w3shT5V9bgFhPYQBa1DfwFNUCQQDQzSEtymkhiKdt
        mpnWuVMvufba/oA4TXqE2JqT47cpe0wbEf6I/a4VzfoyF4o5s11N5NpRawA18BIZ
        JL7/nV7HAkEAwUYSpXaKnvZVlNVPD0//NXD5Xzjzwx4SWUcW731FiAK84IFz4tA4
        MFDUyn1u/1aT0nFopem3u0Bt27T0D1EbrwJBALK8JX6xGbVe6RNll/K6yX69TZbA
        7LlFeW9mi0u1TgDwToGNsblKjk6T92wRwn0KEQCwukGfuppxWsyzK9xbtdkCQBbL
        3xMpIjyRrZJ6fnK96sow4xj6LLZM67kgC3KAAh2CxSht3G9aQ+ZfAlpH5Tm0yoa9
        3awEHym09cA+XbMYy/0CQQCTaucd1nvCU/9Hi1mU08cxxhK/sGsRX1ew7ShULLYT
        AjOxYnW4lwi+DCuDeYdTWdQZLxfvxSBn6ChjS7EOXFAs
        -----END RSA PRIVATE KEY-----
        """

    private static let rsaPEMEncrypted = """
        -----BEGIN RSA PRIVATE KEY-----
        Proc-Type: 4,ENCRYPTED
        DEK-Info: AES-128-CBC,F55846E677E220F0386EF8A4978E8655
        
        SkryPG01cj+2ZIp61anGeB4cu5fdQES8KATowfSTXMEWAFyA2VU6HuIUqwEpj22B
        JsCNAHwoHYdyIdVpRIk6A5i75YMv0M/u1H62GvLNDSxwhss9hyf01cE51JNLkF2D
        Lr7flNc09s98nR9EaO8+tKVuUgsrMsco1uRLLBSJqai7UHqmD/Hh2fhc/NpjC0lQ
        fBD//tBYVjjEBN3pzFw9sCXgJavdCog5aEO5qUpaTDFQoZ4baBbetQ0xBF4wnZG6
        jG9Z5aFJGTrr2MogAKIK3SYtapR1WwgB/wgilz2zhTdVOKBBksdQFCBypGsmMpzL
        kvPo3BXzuOGHxtqVrLeot4alsU4gGV5RdG+SSRDj6QR01UbP8Ipdu9337bhk/hVf
        QwYl+at0f0vggOwx69CQ0PjysmsxsAK/Syy6id3j7uTk6Am6JFDaVEl7+01q5u+p
        JdxJ0EsBYqtlQ4UeTQn4PupZ+hA16cPgXTYUSv4A+xMtKe+s6Xft7Fpza57LWoGl
        20zIfjfUBLHrS9OSdgkdkY6X40pt10FFY61Gpcz9UNLgeC71h5JbfvJSerp9ALjz
        90+mXX4L1e2hcDSObILqrcy/0hIHPyZG47MHdCuu7jhWMrqLeMkmu8u78IQwRsDw
        Awc2aw0uyTyeJ9692j2VDL8lWCn2ZCIbQqcP+909sSdxWG19Ja+qyw4fuNNcByz9
        cJabalADAI1kbsWXNvTFqQxE6evKkYECYCMw8XwRjef3jMgDpbLHH0dguVedXdHm
        Tvb95XLiP2YI+DFed8QrYubCvmzSYvYNXgfen/1zOaPLvAP9QtHGpt6viBV0y8NT
        -----END RSA PRIVATE KEY-----
        """

    private static let rsaPKCS8 = """
        -----BEGIN PRIVATE KEY-----
        MIICdwIBADANBgkqhkiG9w0BAQEFAASCAmEwggJdAgEAAoGBAJ2jzU/5WdNMjxba
        BN8Yw354yBZrtJF7rPdKzMQYmuzi0PrhIy8EA2AwWM91PdnAroeQneMesSOclPNV
        Twjs5B+SLfqB5fsSMpGkoyft52/Ijwk2nOs/7dhnUjOJGga2TxaPJ6xHxKzermPs
        Ja5gnER7ya9at7Zxoe9Ynor7iccJAgMBAAECgYAM0XHza9IrBVGpSQcWYPwcf5O9
        hvqCzeytmw51b47BblwR2lazDv97RdMi42SpHSrT6SV9f1RmEehmtOwdTK3r5pRG
        zZKrurAAiQPjvy8HcrqD8ZoKja6Ol9RckDyQnP2mvfZSkhlJ4sPiF2zL3jDeyFPl
        X1uAWE9hAFrUN/AU1QJBANDNIS3KaSGIp22amda5Uy+59tr+gDhNeoTYmpPjtyl7
        TBsR/oj9rhXN+jIXijmzXU3k2lFrADXwEhkkvv+dXscCQQDBRhKldoqe9lWU1U8P
        T/81cPlfOPPDHhJZRxbvfUWIArzggXPi0DgwUNTKfW7/VpPScWil6be7QG3btPQP
        URuvAkEAsrwlfrEZtV7pE2WX8rrJfr1NlsDsuUV5b2aLS7VOAPBOgY2xuUqOTpP3
        bBHCfQoRALC6QZ+6mnFazLMr3Fu12QJAFsvfEykiPJGtknp+cr3qyjDjGPostkzr
        uSALcoACHYLFKG3cb1pD5l8CWkflObTKhr3drAQfKbT1wD5dsxjL/QJBAJNq5x3W
        e8JT/0eLWZTTxzHGEr+waxFfV7DtKFQsthMCM7FidbiXCL4MK4N5h1NZ1BkvF+/F
        IGfoKGNLsQ5cUCw=
        -----END PRIVATE KEY-----
        """

    private static let rsaPKCS8Encrypted = """
        -----BEGIN ENCRYPTED PRIVATE KEY-----
        MIICzzBJBgkqhkiG9w0BBQ0wPDAbBgkqhkiG9w0BBQwwDgQIogrhXwS93PcCAggA
        MB0GCWCGSAFlAwQBKgQQ15BXSDAUAvHJBjil2z5p0QSCAoCdZ3dqUGET3Rat3v9r
        ddYr0WQgQBB5p5YdcRoUldNzmcEKq5pnXJyHLvUdtMzn/GPLxPUedIFFzu1nEcOy
        TdeLqTkWSoLvrTQuE7xXgcAoC/uyPCnMadsXezYV3mDCSB26fGI4Osjj9yO3xIHt
        MOt+mIKuizjkDPCxV2WCYV3QxldmhHcMTu+ojW7hdt74GGmt00ieSUoXIJXHc6fJ
        ralFrxpJn2oDPWOgnOv2ahhRVCMSw+xTBRfg1CthGTeo5xwzKNPtt/ACtomQu9/Z
        n4m3Sb+48dZV+06l6gP9cyIyvGUEWRlEpKcXKJc6NvqXSW7kbON3Y8c/zJRkMc5/
        JbqWXeCv+gag+n3h8PK73SLy4bbPbQzfUc95HCTrkTaJi0iMa6hmwuOq+o5k7EGy
        6opl6fMdNMOz5vL8Y5oQcuneVouIUiB70G2+mE/AQ29GNTo9bbcqeHGjXMC3ZczC
        JORqnEJdtPlGYI5/DuXZj0Qh3sxS+wcsB5jbYNQvCSaEYB5UBThz9ixwbfItZnbN
        GFI5/Rlz0hZlGjCEEsLvz3f6HWnqjJQdasUgJPlHM0PBHCY7fC8egqPNAEyH34oG
        Uo1lUxJY60VbmYek3NqtWnHKs3cktFAxZlNqHaolf3Og6BxBEZlGo6CoyJ1Rp23S
        TkOgDmK1L8/4v68geMnvFqOOCaK4FbUqZPF4eIKHIL8NR0fBr5k1PdPY+Bjv/zwf
        CXwyNIgEGugoytMrYZmQQM/TLE1PokVKLtyepdklAtzv9q4rSsRED3qdixKAZvd3
        5Qpgwd7BhgAvZj5iJI5PGeD0DQAYQT0AbTJKu+I2S7R7PsQn/mtjNPrdi5LayVqQ
        6eJY
        -----END ENCRYPTED PRIVATE KEY-----
        """

    /// The RFC 8410 example key.
    private static let ed25519PKCS8 = """
        -----BEGIN PRIVATE KEY-----
        MC4CAQAwBQYDK2VwBCIEINTuctv5E1hK1bbY8fdp+K06/nwoy/HU++CXqI9EdVhC
        -----END PRIVATE KEY-----
        """

    private static let rsaTruncated = """
        -----BEGIN RSA PRIVATE KEY-----
        MIICXQIBAAKBgQC7
        -----END RSA PRIVATE KEY-----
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
