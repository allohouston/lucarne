import DNSClient
import Foundation
import MongoClient
import NIOCore
import NIOPosix

extension SwiftEngine {
    /// `connections.test`: the steps of a connection one by one, with the params of `connections.connect`
    /// (the form's values, nothing is read from the open sessions). `onStep` gets each change of a step as
    /// `{step, title, status, message?}` where status is `pending`, `running`, `ok`, `failed`, or `skipped`;
    /// the result is the list of steps as they ended. A failed step stops the test, the next ones stay `pending`.
    /// Nothing stays open afterwards. Params that cannot be read fail the call, before any step.
    public func testConnection(
        params: [String: Any]?,
        onStep: @escaping ([String: Any]) -> Void,
        completion: @escaping (Result<Any, Error>) -> Void
    ) {
        run(completion) { try await self.runConnectionTest(params ?? [:], onStep: onStep) }
    }

    private enum TestStep: String, CaseIterable {
        case dns, tcp, ssh, auth, ping

        var title: String {
            switch self {
            case .dns: return "DNS"
            case .tcp: return "TCP"
            case .ssh: return "SSH"
            case .auth: return String(localized: "Authentification", bundle: .module)
            case .ping: return "Ping"
            }
        }
    }

    private func runConnectionTest(
        _ params: [String: Any],
        onStep: @escaping ([String: Any]) -> Void
    ) async throws -> [[String: Any]] {
        let prepared = try await Self.prepare(params)
        var steps: [[String: Any]] = []
        func update(_ step: TestStep, _ status: String, _ message: String? = nil) {
            var entry: [String: Any] = ["step": step.rawValue, "title": step.title, "status": status]
            if let message { entry["message"] = message }
            if let index = steps.firstIndex(where: { $0["step"] as? String == step.rawValue }) {
                steps[index] = entry
            } else {
                steps.append(entry)
            }
            onStep(entry)
        }
        /// Runs `work` as `step`: its result, or nil once the step is marked failed with the short message.
        func attempt<T>(_ step: TestStep, okMessage: String? = nil, _ work: () async throws -> T) async -> T? {
            update(step, "running")
            do {
                let value = try await work()
                update(step, "ok", okMessage)
                return value
            } catch {
                update(step, "failed", ErrorMessages.shortMessage(for: error))
                return nil
            }
        }
        for step in TestStep.allCases { update(step, step == .ssh && prepared.ssh == nil ? "skipped" : "pending") }

        // The first server reached: the SSH host (the jump host first, when there is one), else the Mongo hosts.
        var hosts: [(host: String, port: Int)]
        if let ssh = prepared.ssh {
            var target = SSHConfig.resolve(ssh.config, host: ssh.host)
            if let jump = target.proxyJump, let resolved = try? SSHConfig.resolveJump(ssh.config, jump) {
                target = resolved
            }
            hosts = [(target.hostname, target.port)]
        } else {
            hosts = prepared.settings.hosts.map { ($0.hostname, $0.port) }
        }

        let resolvable = await attempt(.dns) { () -> [(host: String, port: Int)] in
            var candidates = hosts
            if prepared.settings.isSRV, let srv = hosts.first {
                candidates = try await Self.srvHosts(of: srv.host, dnsServer: prepared.settings.dnsServer)
            }
            var resolved: [(host: String, port: Int)] = []
            var failure: Error?
            for candidate in candidates {
                do {
                    try await Self.resolve(candidate.host, timeout: prepared.connectTimeout ?? 4)
                    resolved.append(candidate)
                } catch {
                    failure = failure ?? error
                }
            }
            if resolved.isEmpty { throw failure ?? SwiftEngineError.failure(String(localized: "Aucun hôte.", bundle: .module)) }
            return resolved
        }
        guard let resolvable else { return steps }

        let tcpTimeout = prepared.connectTimeout ?? (prepared.ssh == nil ? 4 : 15)
        let connected: Void? = await attempt(.tcp) {
            var failure: Error?
            for candidate in resolvable {
                do {
                    try await Self.tcpConnect(candidate.host, candidate.port, timeout: tcpTimeout)
                    return
                } catch {
                    let address = "\(candidate.host):\(candidate.port)"
                    let reason = ErrorMessages.shortMessage(for: error)
                    failure = failure ?? SwiftEngineError.failure(
                        String(localized: "\(address) : \(reason)", bundle: .module)
                    )
                }
            }
            throw failure ?? SwiftEngineError.failure(String(localized: "Aucun hôte.", bundle: .module))
        }
        guard connected != nil else { return steps }

        var tunnel: SSHTunnel?
        if let ssh = prepared.ssh {
            tunnel = await attempt(.ssh) {
                guard let verifier = self.hostKeyVerifier else {
                    throw SwiftEngineError.failure(String(localized: "vérification de la clé d’hôte SSH indisponible", bundle: .module))
                }
                return try await SSHTunnel.open(ssh, verifier: verifier)
            }
            guard tunnel != nil else { return steps }
        }

        // MongoKitten authenticates while it connects: this step is the connection itself, with or without credentials.
        let hasCredentials = (params["user"] as? String)?.isEmpty == false
        let session = await attempt(.auth, okMessage: hasCredentials ? nil : String(localized: "sans identifiants", bundle: .module)) { () -> Session in
            do {
                try prepared.requirePassword()
                if let tunnel {
                    return try await Self.tunneledSession(
                        tunnel, prepared.settings, readOnly: false, serverSelectionTimeout: prepared.serverSelectionTimeout
                    )
                }
                return try await Self.plainSession(prepared)
            } catch {
                throw prepared.explained(error)
            }
        }
        guard let session else { return steps }

        _ = await attempt(.ping) { try await session.cluster.next(for: .basic).ping() }
        await session.close()
        return steps
    }

    /// The hosts of the `_mongodb._tcp` SRV records of `host`.
    private static func srvHosts(of host: String, dnsServer: String?) async throws -> [(host: String, port: Int)] {
        let missing = SwiftEngineError.failure(String(localized: "Enregistrement SRV introuvable pour \(host).", bundle: .module))
        let group = MultiThreadedEventLoopGroup.singleton
        let reply: Message
        do {
            let client = try await (dnsServer.map { DNSClient.connect(on: group, host: $0) } ?? DNSClient.connect(on: group)).get()
            defer { _ = client.close() }
            reply = try await client.sendQuery(forHost: "_mongodb._tcp." + host, type: .srv, timeout: .seconds(5)).get()
        } catch {
            throw missing
        }
        let records = reply.answers.compactMap { answer -> (host: String, port: Int)? in
            guard case .srv(let record) = answer else { return nil }
            return (record.resource.domainName.string, Int(record.resource.port))
        }
        if records.isEmpty { throw missing }
        return records
    }

    /// `getaddrinfo` cannot be cancelled: after `timeout` the answer is dropped, not the thread.
    private static func resolve(_ host: String, timeout: TimeInterval) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let gate = NSLock()
            var finished = false
            func finish(_ result: Result<Void, Error>) {
                gate.lock()
                defer { gate.unlock() }
                guard !finished else { return }
                finished = true
                continuation.resume(with: result)
            }
            DispatchQueue.global().async {
                do {
                    _ = try SocketAddress.makeAddressResolvingHost(host, port: 0)
                    finish(.success(()))
                } catch {
                    finish(.failure(SwiftEngineError.failure(String(localized: "Hôte introuvable : \(host).", bundle: .module))))
                }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                finish(.failure(SwiftEngineError.failure(String(localized: "Résolution DNS trop longue : \(host).", bundle: .module))))
            }
        }
    }

    private static func tcpConnect(_ host: String, _ port: Int, timeout: TimeInterval) async throws {
        let channel = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .connectTimeout(.milliseconds(Int64(timeout * 1000)))
            .connect(host: host, port: port)
            .get()
        try? await channel.close()
    }
}
