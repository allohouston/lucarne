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
    private let swift = SwiftEngine()
    private let sidecar: Engine
    /// Connections opened by the sidecar (SSH tunnel, not handled by `SwiftEngine` yet):
    /// every later request on them goes to the sidecar too.
    private var sidecarConnections = Set<String>()
    private let lock = NSLock()

    init(sidecar: Engine) {
        self.sidecar = sidecar
    }

    private func isSidecarConnection(_ id: String) -> Bool {
        lock.withLock { sidecarConnections.contains(id) }
    }

    private func setSidecarConnection(_ id: String, _ owned: Bool) {
        lock.withLock {
            if owned {
                sidecarConnections.insert(id)
            } else {
                sidecarConnections.remove(id)
            }
        }
    }

    static func make(sidecar: Engine) -> Engine {
        if ProcessInfo.processInfo.environment["MONGOEXPLORER_ENGINE"] == "swift" {
            return EngineRouter(sidecar: sidecar)
        }
        return sidecar
    }

    func request(
        method: String,
        params: [String: Any]?,
        completion: @escaping (Result<Any, Error>) -> Void
    ) {
        let id = params?["connection"] as? String
        if method == "connections.connect", let id {
            let tunneled = params?["ssh"] != nil
            if !tunneled && isSidecarConnection(id) {
                // Reconnecting without SSH: close the old tunnel held by the sidecar.
                sidecar.request(method: "connections.disconnect", params: ["connection": id]) { _ in }
            }
            if tunneled {
                sidecar.request(method: method, params: params) { [weak self] result in
                    if case .success = result { self?.setSidecarConnection(id, true) }
                    completion(result)
                }
                return
            }
            setSidecarConnection(id, false)
        }
        if let id, isSidecarConnection(id) {
            if method == "connections.disconnect" { setSidecarConnection(id, false) }
            sidecar.request(method: method, params: params, completion: completion)
        } else if swift.handles(method) {
            swift.request(method: method, params: params, completion: completion)
        } else {
            sidecar.request(method: method, params: params, completion: completion)
        }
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
