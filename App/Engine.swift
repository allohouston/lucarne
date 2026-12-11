import Engine
import Foundation

struct RpcFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// `SwiftEngine` with what it needs from the app: the journal, the known hosts, and the SSH key files.
final class AppEngine {
    private let swift = SwiftEngine(
        journalURL: ConnectionStore.defaultDirectory().appendingPathComponent("journal.sqlite")
    )

    init() {
        swift.hostKeyVerifier = SSHHostKeyVerifier(store: KnownHosts(), prompt: KnownHosts.ask)
        swift.journalLimit = AppSettings.journalLimit
    }

    /// The journal cap, from Settings.
    /// Closes every connection before the app quits, waiting `timeout` seconds at most: a tunnel that does not
    /// answer must not hold the quit. `done` runs once, on the main thread.
    func closeAll(timeout: TimeInterval, done: @escaping () -> Void) {
        var finished = false
        let finish = {
            guard !finished else { return }
            finished = true
            done()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout, execute: finish)
        swift.closeAll { DispatchQueue.main.async(execute: finish) }
    }

    /// The engine itself, for the MCP server: it only reaches it through `AgentGate`.
    var swiftEngine: SwiftEngine { swift }

    var journalLimit: Int {
        get { swift.journalLimit }
        set { swift.journalLimit = newValue }
    }

    func request(
        method: String,
        params: [String: Any]?,
        completion: @escaping (Result<Any, Error>) -> Void
    ) {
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

    /// `connections.test`, with each step reported to `onStep` (off the main thread) as it moves.
    func testConnection(
        params: [String: Any]?,
        onStep: @escaping ([String: Any]) -> Void,
        completion: @escaping (Result<Any, Error>) -> Void
    ) {
        do {
            swift.testConnection(params: try Self.withSSHFiles(params), onStep: onStep, completion: completion)
        } catch {
            completion(.failure(error))
        }
    }

    /// Streams a find to `write` without holding every document; cancelled with `queries.cancel` and the `requestId`.
    func export(
        params: [String: Any],
        write: @escaping (Data) throws -> Void,
        onProgress: @escaping (Int) -> Void,
        completion: @escaping (Result<Any, Error>) -> Void
    ) {
        swift.export(params: params, write: write, onProgress: onProgress, completion: completion)
    }

    /// Copies a collection, or what a filter matches, into another one; cancelled like an export.
    func copyCollection(
        params: [String: Any],
        onProgress: @escaping (Int) -> Void,
        completion: @escaping (Result<Any, Error>) -> Void
    ) {
        swift.copyCollection(params: params, onProgress: onProgress, completion: completion)
    }

    /// `SwiftEngine` never reads the disk: pass it the text of `~/.ssh/config` and the content of
    /// the key files, chosen like ssh does (the favorite's key, then the IdentityFile entries).
    /// Under the sandbox the real `~/.ssh` is only readable through the folder the user granted.
    private static func withSSHFiles(_ params: [String: Any]?) throws -> [String: Any]? {
        guard var params, var ssh = params["ssh"] as? [String: Any], let host = ssh["host"] as? String else {
            return params
        }
        return try SSHFolderAccess.withAccess {
            let configPath = SSHPaths.directory() + "/config"
            var config = ""
            let granted = SSHFolderAccess.grantedPath.map { SSHPaths.isInside(configPath, directory: $0) } == true
            if granted, FileManager.default.fileExists(atPath: configPath) {
                guard let text = try? String(contentsOfFile: configPath, encoding: .utf8) else {
                    throw RpcFailure(message: String(localized: "~/.ssh/config illisible"))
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
    }

    private static func readKey(_ paths: [String]) throws -> Data? {
        let expanded = paths.filter { !$0.isEmpty }.map { SSHPaths.expand($0) }
        guard let path = expanded.first(where: { FileManager.default.fileExists(atPath: $0) }) else { return nil }
        guard let key = FileManager.default.contents(atPath: path) else {
            // Under the sandbox, the usual cause: the key is outside the folder the user granted.
            throw RpcFailure(message: String(
                localized: "clé SSH illisible : \(About.name) n’a pas accès à \(path). Autorisez le dossier ~/.ssh dans la fenêtre de connexion, ou choisissez la clé."
            ))
        }
        return key
    }
}
