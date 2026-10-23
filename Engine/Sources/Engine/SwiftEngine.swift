import Foundation
import MongoClient
import MongoKitten

public final class SwiftEngine {
    private let lock = NSLock()
    private var sessions: [String: Session] = [:]

    public init() {}

    public func handles(_ method: String) -> Bool {
        switch method {
        case "ping", "connections.connect", "connections.disconnect", "databases.list", "collections.list",
            "documents.find", "documents.count":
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
        case "documents.find":
            run(completion) {
                let id = try Self.required(params, "connection")
                let database = try Self.required(params, "database")
                let collection = try Self.required(params, "collection")
                let cluster = try self.cluster(id)
                var query = cluster[database][collection].find(try Self.optionalDocument(params, "filter"))
                if params["projection"] != nil {
                    query = query.project(try Self.optionalDocument(params, "projection"))
                }
                if params["sort"] != nil {
                    query = query.sort(try Self.optionalDocument(params, "sort"))
                }
                let documents = try await query
                    .skip(Self.clampSkip(Self.number(params["skip"]) ?? 0))
                    .limit(Self.clampLimit(Self.number(params["limit"]) ?? Double(Self.pageLimit)))
                    .drain()
                return ["documents": documents.map(EJSON.object(from:))]
            }
        case "documents.count":
            run(completion) {
                let id = try Self.required(params, "connection")
                let database = try Self.required(params, "database")
                let collection = try Self.required(params, "collection")
                let cluster = try self.cluster(id)
                let filter = try Self.optionalDocument(params, "filter")
                return ["count": try await cluster[database][collection].count(filter)]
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

    private static let pageLimit = 50
    private static let maxLimit = 200

    private static func optionalDocument(_ params: [String: Any], _ key: String) throws -> Document {
        guard let value = params[key] else { return Document() }
        guard let object = value as? [String: Any] else {
            throw SwiftEngineError.failure("\(key) illisible")
        }
        return try EJSON.document(from: object)
    }

    private static func number(_ value: Any?) -> Double? {
        // Like JSON `typeof === "number"`: booleans are not numbers.
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        return number.doubleValue
    }

    private static func clampSkip(_ skip: Double) -> Int {
        guard skip.isFinite, skip >= 1 else { return 0 }
        return Int(min(skip.rounded(.down), 10_000_000))
    }

    private static func clampLimit(_ limit: Double) -> Int {
        guard limit.isFinite, limit >= 1 else { return pageLimit }
        return Int(min(limit.rounded(.down), Double(maxLimit)))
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
