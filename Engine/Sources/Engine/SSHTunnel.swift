import Citadel
import Crypto
import Foundation
import NIOCore
import NIOPosix
import NIOSSH

/// Reads `~/.ssh/config` from its text: the engine never reads the disk, the app passes the file content.
public enum SSHConfig {
    public struct Host: Equatable {
        public var hostname: String
        public var port: Int
        public var user: String?
        /// Paths as written in the file (`~` not expanded).
        public var identityFiles: [String]
        public var proxyJump: String?
    }

    public static func resolve(_ config: String, host name: String) -> Host {
        guard let block = blocks(config).first(where: { $0.patterns.contains(name) }) else {
            return Host(hostname: name, port: 22, user: nil, identityFiles: [], proxyJump: nil)
        }
        let port = block.values["port"].flatMap(Int.init).flatMap { $0 > 0 ? $0 : nil } ?? 22
        return Host(
            hostname: block.values["hostname"] ?? name,
            port: port,
            user: block.values["user"],
            identityFiles: block.identityFiles,
            proxyJump: block.values["proxyjump"]
        )
    }

    /// Reads one `ProxyJump` value, `[user@]host[:port]`, where host may be an alias of the file.
    public static func resolveJump(_ config: String, _ value: String) throws -> Host {
        if value.contains(",") { throw SwiftEngineError.failure(String(localized: "un seul ProxyJump", bundle: .module)) }
        if value.contains(where: \.isWhitespace) { throw SwiftEngineError.failure(String(localized: "ProxyJump illisible", bundle: .module)) }
        var rest = Substring(value)
        var user: String?
        if let at = rest.firstIndex(of: "@") {
            user = String(rest[..<at])
            rest = rest[rest.index(after: at)...]
        }
        var port: Int?
        if let colon = rest.firstIndex(of: ":") {
            let digits = rest[rest.index(after: colon)...]
            guard !digits.isEmpty, digits.allSatisfy(\.isASCII), digits.allSatisfy(\.isNumber), let number = Int(digits) else {
                throw SwiftEngineError.failure(String(localized: "ProxyJump illisible", bundle: .module))
            }
            port = number
            rest = rest[..<colon]
        }
        if user?.isEmpty == true || rest.isEmpty { throw SwiftEngineError.failure(String(localized: "ProxyJump illisible", bundle: .module)) }
        var resolved = resolve(config, host: String(rest))
        if let user { resolved.user = user }
        if let port { resolved.port = port }
        return resolved
    }

    private struct Block {
        var patterns: [String]
        var values: [String: String] = [:]
        var identityFiles: [String] = []
    }

    private static func blocks(_ text: String) -> [Block] {
        var blocks: [Block] = []
        for raw in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let uncommented = raw.firstIndex(of: "#").map { raw[..<$0] } ?? raw
            let line = uncommented.trimmingCharacters(in: .whitespaces)
            guard let space = line.firstIndex(where: \.isWhitespace) else { continue }
            let key = line[..<space].lowercased()
            var value = line[space...].trimmingCharacters(in: .whitespaces)
            if value.count >= 2, value.hasPrefix("\""), value.hasSuffix("\"") {
                value = String(value.dropFirst().dropLast())
            }
            if key == "host" {
                blocks.append(Block(patterns: value.split(whereSeparator: \.isWhitespace).map(String.init)))
                continue
            }
            guard !blocks.isEmpty else { continue }
            if key == "identityfile" {
                blocks[blocks.count - 1].identityFiles.append(value)
            } else if blocks[blocks.count - 1].values[key] == nil {
                blocks[blocks.count - 1].values[key] = value
            }
        }
        return blocks
    }
}

public enum SSHPrivateKey {
    /// Citadel's parser only strips `\n`: a key saved with CRLF would not decode.
    private static func text(_ key: Data) -> String? {
        String(data: key, encoding: .utf8)?.replacingOccurrences(of: "\r\n", with: "\n")
    }

    private static func unreadable() -> SwiftEngineError {
        .failure(String(localized: "clé SSH illisible : seules les clés RSA et ed25519 sont prises en charge", bundle: .module))
    }

    /// Reads the key once and returns a factory: Citadel consumes an authentication method, so each connection needs its own.
    static func authentication(user: String, key: Data, passphrase: String?) throws -> @Sendable () -> SSHAuthenticationMethod {
        guard let text = text(key) else { throw unreadable() }
        // PEM and PKCS#8 keys, which Citadel does not read.
        if !text.contains("-----BEGIN OPENSSH PRIVATE KEY-----"), text.contains("PRIVATE KEY-----") {
            guard let rsa = try SSHRSAKey.pem(text, passphrase: passphrase) else { throw unreadable() }
            return { rsa.authentication(user: user) }
        }
        guard let type = try? SSHKeyDetection.detectPrivateKeyType(from: text) else { throw unreadable() }
        switch type {
        case .ed25519:
            let privateKey = try decrypting(passphrase) {
                try Curve25519.Signing.PrivateKey(sshEd25519: text, decryptionKey: $0)
            }
            return { .ed25519(username: user, privateKey: privateKey) }
        case .rsa:
            let rsa = try SSHRSAKey.openSSH(decrypting(passphrase) { try Insecure.RSA.PrivateKey(sshRsa: text, decryptionKey: $0) })
            return { rsa.authentication(user: user) }
        default:
            let typeName = String(describing: type)
            throw SwiftEngineError.failure(
                String(localized: "clé SSH \(typeName) non prise en charge : utilise une clé RSA ou ed25519", bundle: .module)
            )
        }
    }

    /// Decodes an OpenSSH key, turning Citadel's errors into messages.
    private static func decrypting<Key>(_ passphrase: String?, _ decode: (Data?) throws -> Key) throws -> Key {
        do {
            return try decode(passphrase.map { Data($0.utf8) })
        } catch {
            // A wrong passphrase decrypts to garbage and fails the check bytes; no passphrase fails before.
            let reason = String(describing: error)
            if reason.contains("missingDecryptionKey") { throw SwiftEngineError.failure(String(localized: "passphrase requise", bundle: .module)) }
            if reason.contains("invalidCheck") {
                if passphrase == nil { throw SwiftEngineError.failure(String(localized: "passphrase requise", bundle: .module)) }
                throw SwiftEngineError.failure(String(localized: "passphrase incorrecte", bundle: .module))
            }
            throw SwiftEngineError.failure(String(localized: "clé SSH illisible", bundle: .module))
        }
    }
}

/// A local port on 127.0.0.1 relayed through SSH to the Mongo host.
final class SSHTunnel {
    static let passwordRefused = String(
        localized: "L’authentification SSH par mot de passe n’est pas prise en charge : utilise une clé (ssh-keygen -t ed25519).",
        bundle: .module
    )

    static let keyMissing = String(
        localized: "clé SSH manquante : choisissez une clé dans la connexion ou déclarez un IdentityFile dans ~/.ssh/config",
        bundle: .module
    )

    struct Request {
        var host: String
        var user: String?
        var mongoHost: String
        var mongoPort: Int
        var passphrase: String?
        /// Text of `~/.ssh/config`, read by the app.
        var config: String
        /// Key file content for the target host, and for the ProxyJump host when there is one.
        var privateKey: Data?
        var jumpPrivateKey: Data?
        /// Limit for reaching each SSH host over TCP: the connection's connect timeout, else `defaultConnectTimeout`.
        var connectTimeout: TimeInterval? = nil
    }

    /// Seconds to reach an SSH host when the connection sets no connect timeout: an unreachable host (a VPN
    /// that is not connected) fails after this delay instead of the system's.
    static let defaultConnectTimeout: TimeInterval = 10

    let port: Int
    private let server: Channel
    private let clients: [SSHClient]
    private let groups: [EventLoopGroup]

    private init(port: Int, server: Channel, clients: [SSHClient], groups: [EventLoopGroup]) {
        self.port = port
        self.server = server
        self.clients = clients
        self.groups = groups
    }

    /// Each server's host key is checked by `verifier`, the user being asked the first time.
    static func open(_ request: Request, verifier: SSHHostKeyVerifier) async throws -> SSHTunnel {
        var target = SSHConfig.resolve(request.config, host: request.host)
        if let user = request.user { target.user = user }
        var clients: [SSHClient] = []
        var groups: [EventLoopGroup] = []
        do {
            if let proxyJump = target.proxyJump {
                if proxyJump.contains(",") || proxyJump.contains(where: \.isWhitespace) {
                    throw SwiftEngineError.failure(String(localized: "un seul ProxyJump", bundle: .module))
                }
                let jumpHost = try SSHConfig.resolveJump(request.config, proxyJump)
                let jumpSettings = try settings(jumpHost, request, key: request.jumpPrivateKey)
                let targetSettings = try settings(target, request, key: request.privateKey)
                // Each attempt has its own jump connection: Citadel leaves the channel of a refused handshake open.
                let (jump, group, inner) = try await verified(target, verifier) { validator in
                    let (jump, group) = try await verified(jumpHost, verifier) { try await connect(jumpSettings.with($0)) }
                    do {
                        return (jump, group, try await sshMessage { try await jump.jump(to: targetSettings.with(validator)) })
                    } catch {
                        try? await jump.close()
                        try? await group.shutdownGracefully()
                        throw error
                    }
                }
                clients = [inner, jump]
                groups = [group]
            } else {
                let targetSettings = try settings(target, request, key: request.privateKey)
                let (client, group) = try await verified(target, verifier) { try await connect(targetSettings.with($0)) }
                clients = [client]
                groups = [group]
            }
            let mongoHost = request.mongoHost == "localhost" || request.mongoHost == "::1" ? "127.0.0.1" : request.mongoHost
            let server = try await listen(through: clients[0], mongoHost: mongoHost, mongoPort: request.mongoPort)
            guard let port = server.localAddress?.port else {
                try? await server.close()
                throw SwiftEngineError.failure(String(localized: "port local du tunnel introuvable", bundle: .module))
            }
            return SSHTunnel(port: port, server: server, clients: clients, groups: groups)
        } catch {
            for client in clients { try? await client.close() }
            for group in groups { try? await group.shutdownGracefully() }
            throw error
        }
    }

    func close() async {
        try? await server.close()
        for client in clients { try? await client.close() }
        for group in groups { try? await group.shutdownGracefully() }
    }

    private static func settings(
        _ host: SSHConfig.Host,
        _ request: Request,
        key: Data?
    ) throws -> SSHClientSettings {
        guard let user = host.user, !user.isEmpty else { throw SwiftEngineError.failure(String(localized: "utilisateur SSH manquant", bundle: .module)) }
        guard let key else {
            throw SwiftEngineError.failure(keyMissing)
        }
        let authentication = try SSHPrivateKey.authentication(user: user, key: key, passphrase: request.passphrase)
        var settings = SSHClientSettings(
            host: host.hostname,
            port: host.port,
            authenticationMethod: authentication,
            // Replaced by `with(_:)` before any connection: this one trusts nothing.
            hostKeyValidator: .trustedKeys([])
        )
        let seconds = request.connectTimeout.flatMap { $0 > 0 ? $0 : nil } ?? defaultConnectTimeout
        settings.connectTimeout = .milliseconds(Int64((seconds * 1000).rounded()))
        settings.algorithms.transportProtectionSchemes = .add([SSHAEADMACNames.self])
        return settings
    }

    /// Connects to `host` with a validator that pins its key. An unknown key ends the handshake, the user is
    /// asked, then the connection is opened again with the accepted key. A changed key is refused, also when
    /// another connection recorded a different key for the same host in the meantime.
    static func verified<Connection>(
        _ host: SSHConfig.Host,
        _ verifier: SSHHostKeyVerifier,
        _ open: (SSHHostKeyValidator) async throws -> Connection
    ) async throws -> Connection {
        let id = SSHHostKeyVerifier.identifier(host: host.hostname, port: host.port)
        func stored() throws -> String? {
            do {
                return try verifier.store.fingerprint(for: id)
            } catch {
                throw SwiftEngineError.failure(String(localized: "known_hosts.json illisible : \(error.localizedDescription)", bundle: .module))
            }
        }
        var known = try stored()
        while true {
            let recorder = SSHHostKeyRecorder()
            do {
                return try await open(.custom(SSHHostKeyDelegate(id: id, known: known, recorder: recorder)))
            } catch {
                if let failure = recorder.failure { throw failure }
                guard known == nil, let presented = recorder.unknown else { throw error }
                if let current = try stored() {
                    guard current == presented else {
                        throw SSHHostKeyVerifier.changed(id: id, old: current, new: presented)
                    }
                    known = current
                    continue
                }
                if !verifier.store.systemTrusts(host: host.hostname, port: host.port, fingerprint: presented) {
                    guard await verifier.prompt(host.hostname, host.port, presented) else {
                        throw SwiftEngineError.failure(String(localized: "Connexion annulée : clé d’hôte SSH non acceptée", bundle: .module))
                    }
                }
                let saved: String
                do {
                    saved = try verifier.store.save(presented, for: id)
                } catch {
                    throw SwiftEngineError.failure(String(localized: "known_hosts.json non enregistré : \(error.localizedDescription)", bundle: .module))
                }
                guard saved == presented else { throw SSHHostKeyVerifier.changed(id: id, old: saved, new: presented) }
                known = presented
            }
        }
    }

    /// Each connection has its own event loop group: Citadel leaves the socket of a failed handshake or login
    /// open, and shutting the group down closes it. `SSHClient.connect(on:)` cannot be used instead, it adds
    /// its handlers off the channel's event loop.
    private static func connect(_ settings: SSHClientSettings) async throws -> (SSHClient, EventLoopGroup) {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        var settings = settings
        settings.group = group
        do {
            return (try await sshMessage { try await reaching(settings.host, settings.port) { try await SSHClient.connect(to: settings) } }, group)
        } catch {
            try? await group.shutdownGracefully()
            throw error
        }
    }

    static func unreachable(host: String, port: Int) -> String {
        String(localized: "Hôte SSH « \(host) » injoignable (port \(String(port))) : vérifiez le réseau ou le VPN.", bundle: .module)
    }

    static func refused(host: String, port: Int) -> String {
        String(
            localized: "L’hôte « \(host) » refuse la connexion SSH (port \(String(port))) : vérifiez le port et que le serveur SSH est démarré.",
            bundle: .module
        )
    }

    /// Names the host when the TCP connection fails: a timeout, no route or an unknown name (typically a VPN that
    /// is not connected) is unreachable, a refused connection says so.
    private static func reaching<T>(_ host: String, _ port: Int, _ work: () async throws -> T) async throws -> T {
        do {
            return try await work()
        } catch ChannelError.connectTimeout(_) {
            throw SwiftEngineError.failure(unreachable(host: host, port: port))
        } catch let error as NIOConnectionError {
            let refused = !error.connectionErrors.isEmpty && error.connectionErrors.allSatisfy {
                ($0.error as? IOError)?.errnoCode == ECONNREFUSED
            }
            throw SwiftEngineError.failure(refused ? Self.refused(host: host, port: port) : unreachable(host: host, port: port))
        } catch let error as IOError where [ENETUNREACH, EHOSTUNREACH, ETIMEDOUT, EHOSTDOWN, ENETDOWN].contains(error.errnoCode) {
            throw SwiftEngineError.failure(unreachable(host: host, port: port))
        } catch let error as IOError where error.errnoCode == ECONNREFUSED {
            throw SwiftEngineError.failure(refused(host: host, port: port))
        }
    }

    private static func listen(through ssh: SSHClient, mongoHost: String, mongoPort: Int) async throws -> Channel {
        let originator = try SocketAddress(ipAddress: "127.0.0.1", port: 0)
        return try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelOption(ChannelOptions.autoRead, value: false)
            .childChannelInitializer { local in
                local.eventLoop.makeFutureWithTask {
                    var opened: Channel?
                    do {
                        let remote = try await ssh.createDirectTCPIPChannel(
                            using: .init(targetHost: mongoHost, targetPort: mongoPort, originatorAddress: originator)
                        ) { remote in
                            remote.pipeline.addHandler(Forward(to: local))
                        }
                        opened = remote
                        try await local.pipeline.addHandler(Forward(to: remote))
                        try await local.setOption(ChannelOptions.autoRead, value: true).get()
                    } catch {
                        opened?.close(promise: nil)
                        FileHandle.standardError.write(Data("tunnel: forward SSH refusé: \(error)\n".utf8))
                        throw error
                    }
                }
            }
            .bind(host: "127.0.0.1", port: 0)
            .get()
    }

    private static func sshMessage<T>(_ work: () async throws -> T) async throws -> T {
        do {
            return try await work()
        } catch let error as SwiftEngineError {
            throw error
        } catch SSHClientError.allAuthenticationOptionsFailed {
            throw SwiftEngineError.failure(String(localized: "authentification SSH refusée", bundle: .module))
        } catch is AuthenticationFailed {
            throw SwiftEngineError.failure(String(localized: "authentification SSH refusée", bundle: .module))
        } catch is NIOConnectionError, is SocketAddressError, is IOError {
            throw SwiftEngineError.failure(String(localized: "hôte SSH injoignable", bundle: .module))
        } catch ChannelError.connectTimeout(_) {
            throw SwiftEngineError.failure(String(localized: "hôte SSH injoignable", bundle: .module))
        } catch {
            let reason = String(describing: error)
            throw SwiftEngineError.failure(String(localized: "tunnel SSH : \(reason)", bundle: .module))
        }
    }
}

private extension SSHClientSettings {
    func with(_ validator: SSHHostKeyValidator) -> SSHClientSettings {
        var copy = self
        copy.hostKeyValidator = validator
        return copy
    }
}

private final class Forward: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer
    let peer: Channel

    init(to peer: Channel) {
        self.peer = peer
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        peer.writeAndFlush(unwrapInboundIn(data), promise: nil)
    }

    func channelInactive(context: ChannelHandlerContext) {
        peer.close(promise: nil)
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if case ChannelEvent.inputClosed = event { peer.close(promise: nil) }
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        context.close(promise: nil)
    }
}
