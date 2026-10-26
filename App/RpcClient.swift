import Engine
import Foundation

struct RpcFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

protocol Engine: AnyObject {
    func request(
        method: String,
        params: [String: Any]?,
        completion: @escaping (Result<Any, Error>) -> Void
    )
}

/// Sends the methods ported to Swift to `SwiftEngine` and relays the rest to the sidecar.
/// Only used when MONGOEXPLORER_ENGINE=swift; see `EngineRouter.make`.
final class EngineRouter: Engine {
    private let swift = SwiftEngine(
        journalURL: ConnectionStore.defaultDirectory().appendingPathComponent("journal.sqlite")
    )
    private let sidecar: Engine

    init(sidecar: Engine) {
        self.sidecar = sidecar
        swift.hostKeyVerifier = SSHHostKeyVerifier(store: KnownHosts(), prompt: KnownHosts.ask)
    }

    static var isEnabled: Bool {
        ProcessInfo.processInfo.environment["MONGOEXPLORER_ENGINE"] == "swift"
    }

    static func make(sidecar: Engine) -> Engine {
        if isEnabled {
            return EngineRouter(sidecar: sidecar)
        }
        return sidecar
    }

    func request(
        method: String,
        params: [String: Any]?,
        completion: @escaping (Result<Any, Error>) -> Void
    ) {
        guard swift.handles(method) else {
            sidecar.request(method: method, params: params, completion: completion)
            return
        }
        var params = params
        if method == "connections.connect" {
            do {
                params = try Self.withSSHFiles(params)
            } catch {
                completion(.failure(error))
                return
            }
        }
        swift.request(method: method, params: params, completion: completion)
    }

    /// `SwiftEngine` never reads the disk: pass it the text of `~/.ssh/config` and the content of
    /// the key files, chosen like the sidecar (the favorite's key, then the IdentityFile entries).
    private static func withSSHFiles(_ params: [String: Any]?) throws -> [String: Any]? {
        guard var params, var ssh = params["ssh"] as? [String: Any], let host = ssh["host"] as? String else {
            return params
        }
        let configPath = ("~/.ssh/config" as NSString).expandingTildeInPath
        var config = ""
        if FileManager.default.fileExists(atPath: configPath) {
            guard let text = try? String(contentsOfFile: configPath, encoding: .utf8) else {
                throw RpcFailure(message: "~/.ssh/config illisible")
            }
            config = text
        }
        ssh["config"] = config
        let requested = (ssh["identityFile"] as? String).map { [$0] } ?? []
        let target = SSHConfig.resolve(config, host: host)
        ssh["privateKey"] = try readKey(requested + target.identityFiles)
        if let proxyJump = target.proxyJump, let jump = try? SSHConfig.resolveJump(config, proxyJump) {
            ssh["jumpPrivateKey"] = try readKey(requested + jump.identityFiles)
        }
        params["ssh"] = ssh
        return params
    }

    private static func readKey(_ paths: [String]) throws -> Data? {
        let expanded = paths.filter { !$0.isEmpty }.map { ($0 as NSString).expandingTildeInPath }
        guard let path = expanded.first(where: { FileManager.default.fileExists(atPath: $0) }) else { return nil }
        guard let key = FileManager.default.contents(atPath: path) else {
            throw RpcFailure(message: "clé SSH illisible")
        }
        return key
    }

    /// The key the tunnel would use, the favorite's or one from `~/.ssh/config`, is an RSA key the Swift engine refuses.
    static func hasRSAKey(_ ssh: SSHTunnel?) -> Bool {
        guard isEnabled, let ssh else { return false }
        var tunnel: [String: Any] = ["host": ssh.host]
        let access = SSHIdentityAccess(ssh)
        defer { access?.stop() }
        if let file = access?.url.path ?? ssh.identityFile, !file.isEmpty { tunnel["identityFile"] = file }
        guard let files = (try? withSSHFiles(["ssh": tunnel]))?["ssh"] as? [String: Any] else { return false }
        return [files["privateKey"], files["jumpPrivateKey"]].contains { ($0 as? Data).map(SSHPrivateKey.isRSA) == true }
    }
}

final class RpcClient: Engine {
    private let stdin: FileHandle
    private let stdout: FileHandle
    private let queue = DispatchQueue(label: "mongoexplorer.rpc")
    private var buffer = Data()
    private var nextID = 0
    private var waiters: [String: (Result<Any, Error>) -> Void] = [:]
    private var closed = false
    private let stderrText: () -> String

    init(stdin: FileHandle, stdout: FileHandle, stderrText: @escaping () -> String) {
        self.stdin = stdin
        self.stdout = stdout
        self.stderrText = stderrText
        stdout.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            self?.queue.async {
                self?.consume(data)
            }
        }
    }

    func ping(_ completion: @escaping (Result<String, Error>) -> Void) {
        request(method: "ping") { result in
            switch result {
            case .success(let value):
                if let text = value as? String {
                    completion(.success(text))
                } else {
                    completion(.failure(NodeError.badResponse))
                }
            case .failure(let error):
                completion(.failure(error))
            }
        }
    }

    func request(
        method: String,
        params: [String: Any]? = nil,
        completion: @escaping (Result<Any, Error>) -> Void
    ) {
        queue.async {
            if self.closed {
                completion(.failure(NodeError.closed(self.stderrText())))
                return
            }
            self.nextID += 1
            let id = String(self.nextID)
            self.waiters[id] = completion
            var body: [String: Any] = ["id": id, "method": method]
            if let params {
                body["params"] = params
            }
            guard let data = try? JSONSerialization.data(withJSONObject: body) else {
                self.waiters.removeValue(forKey: id)
                completion(.failure(NodeError.badResponse))
                return
            }
            var line = data
            line.append(0x0A)
            do {
                try self.stdin.write(contentsOf: line)
            } catch {
                self.waiters.removeValue(forKey: id)
                completion(.failure(error))
            }
        }
    }

    func close() {
        stdout.readabilityHandler = nil
        queue.async {
            self.finish(NodeError.closed(self.stderrText()))
        }
        try? stdin.close()
    }

    private func consume(_ data: Data) {
        if data.isEmpty {
            finish(NodeError.closed(stderrText()))
            return
        }
        buffer.append(data)
        while let newline = buffer.firstIndex(of: 0x0A) {
            let line = buffer.subdata(in: buffer.startIndex..<newline)
            buffer.removeSubrange(buffer.startIndex...newline)
            handle(line)
        }
    }

    private func handle(_ line: Data) {
        guard !line.isEmpty,
              let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let id = object["id"] as? String,
              let waiter = waiters.removeValue(forKey: id) else {
            return
        }
        if let error = object["error"] as? [String: Any], let message = error["message"] as? String {
            waiter(.failure(RpcFailure(message: message)))
            return
        }
        if let result = object["result"] {
            waiter(.success(result))
            return
        }
        waiter(.failure(NodeError.badResponse))
    }

    private func finish(_ error: Error) {
        closed = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending.values {
            waiter(.failure(error))
        }
    }
}
