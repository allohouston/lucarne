import Foundation

public final class SwiftEngine {
    public init() {}

    public func handles(_ method: String) -> Bool {
        switch method {
        case "ping":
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
        switch method {
        case "ping":
            completion(.success("pong"))
        default:
            completion(.failure(SwiftEngineError.unknownMethod(method)))
        }
    }
}

public enum SwiftEngineError: LocalizedError {
    case unknownMethod(String)

    public var errorDescription: String? {
        switch self {
        case .unknownMethod(let method):
            return "Unknown method: \(method)"
        }
    }
}
