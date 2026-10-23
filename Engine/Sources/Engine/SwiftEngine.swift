import Foundation
import MongoClient
import MongoKitten

public final class SwiftEngine {
    private let lock = NSLock()
    private var sessions: [String: Session] = [:]

    public init() {}

    public func handles(_ method: String) -> Bool {
        switch method {
        case "ping", "connections.connect", "connections.disconnect", "databases.list", "collections.list":
            return true
        default:
            return false
        }
    }

    public func request(
        method: String,
        params: [String: Any]?,
        completion: @escaping (Result<Any, Error>) -> Void
    ) {
        let params = params ?? [:]
        switch method {
        case "ping":
            completion(.success("pong"))
        case "connections.connect":
            run(completion) {
                try await self.connect(params)
                return ["ok": true]
            }
        case "connections.disconnect":
            run(completion) {
                let id = try Self.required(params, "connection")
                await self.disconnect(id)
                return ["ok": true]
            }
        case "databases.list":
            run(completion) {
                let cluster = try self.cluster(try Self.required(params, "connection"))
                return try await cluster.listDatabases().map(\.name).sorted()
            }
        case "collections.list":
            run(completion) {
                let id = try Self.required(params, "connection")
                let database = try Self.required(params, "database")
                let cluster = try self.cluster(id)
                return try await cluster[database].listCollections().map(\.name).sorted()
            }
        default:
            completion(.failure(SwiftEngineError.unknownMethod(method)))
        }
    }

    private struct Session {
        let cluster: MongoCluster
        let readOnly: Bool
    }

    private func run(
        _ completion: @escaping (Result<Any, Error>) -> Void,
        _ work: @escaping () async throws -> Any
    ) {
        Task {
            do {
                completion(.success(try await work()))
            } catch {
                completion(.failure(SwiftEngineError.failure(Self.message(for: error))))
            }
        }
    }

    private func connect(_ params: [String: Any]) async throws {
        let id = try Self.required(params, "connection")
        let uri = try Self.required(params, "uri")
        if params["ssh"] != nil {
            throw SwiftEngineError.failure("SSH pas encore géré par le moteur Swift")
        }
        var settings = try ConnectionSettings(uri)
        if let user = params["user"] as? String, !user.isEmpty {
            settings.authentication = .auto(username: user, password: params["password"] as? String ?? "")
        }
        // Same defaults as the Node sidecar: authSource is the database of the URI, and a
        // host that does not answer fails after 4 seconds instead of MongoKitten's 300.
        if settings.authenticationSource == nil {
            settings.authenticationSource = settings.targetDatabase
        }
        if settings.queryParameters["connectTimeoutMS"] == nil {
            settings.connectTimeout = 4
        }
        await disconnect(id)
        let cluster = try await MongoCluster(connectingTo: settings)
        let session = Session(cluster: cluster, readOnly: params["readOnly"] as? Bool == true)
        let previous = lock.withLock { sessions.updateValue(session, forKey: id) }
        await previous?.cluster.disconnect()
    }

    private func disconnect(_ id: String) async {
        let session = lock.withLock { sessions.removeValue(forKey: id) }
        await session?.cluster.disconnect()
    }

    private func cluster(_ id: String) throws -> MongoCluster {
        guard let session = lock.withLock({ sessions[id] }) else {
            throw SwiftEngineError.failure("aucune connexion")
        }
        return session.cluster
    }

    private static func required(_ params: [String: Any], _ key: String) throws -> String {
        guard let value = params[key] as? String, !value.isEmpty else {
            throw SwiftEngineError.failure("\(key) manquant")
        }
        return value
    }

    private static func message(for error: Error) -> String {
        if let error = error as? LocalizedError, let description = error.errorDescription {
            return description
        }
        return String(describing: error)
    }
}

public enum SwiftEngineError: LocalizedError {
    case unknownMethod(String)
    case failure(String)

    public var errorDescription: String? {
        switch self {
        case .unknownMethod(let method):
            return "Unknown method: \(method)"
        case .failure(let message):
            return message
        }
    }
}
