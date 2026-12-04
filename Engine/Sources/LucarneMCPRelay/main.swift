import Foundation

// lucarne-mcp: relays the MCP stdio transport (one JSON-RPC message per line) to the MCP server Lucarne runs on
// 127.0.0.1, for clients that only launch a process, such as Claude Desktop. It holds no data and no secret but the
// token it is given; everything is decided by the Lucarne app.
//
//   LUCARNE_MCP_TOKEN=<token> [LUCARNE_MCP_PORT=47017] lucarne-mcp
//   lucarne-mcp --token <token> [--port 47017]

let environment = ProcessInfo.processInfo.environment
var arguments = Array(CommandLine.arguments.dropFirst())
func option(_ name: String) -> String? {
    guard let index = arguments.firstIndex(of: name), arguments.indices.contains(index + 1) else { return nil }
    return arguments[index + 1]
}
if arguments.contains("--help") || arguments.contains("-h") {
    print("usage: LUCARNE_MCP_TOKEN=<token> [LUCARNE_MCP_PORT=47017] lucarne-mcp   (token: Lucarne › Settings › Agents (MCP))")
    exit(0)
}
guard let token = option("--token") ?? environment["LUCARNE_MCP_TOKEN"], !token.isEmpty else {
    FileHandle.standardError.write(Data("lucarne-mcp: LUCARNE_MCP_TOKEN is missing (Lucarne › Settings › Agents (MCP))\n".utf8))
    exit(64)
}
let port = Int(option("--port") ?? environment["LUCARNE_MCP_PORT"] ?? "") ?? 47017
let endpoint = URL(string: "http://127.0.0.1:\(port)/mcp")!

/// Serializes what goes to stdout, and keeps the session the server gave at initialize.
actor Relay {
    private let token: String
    private let endpoint: URL
    private var sessionId: String?
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var initialized = false
    private let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 600
        configuration.timeoutIntervalForResource = 600
        return URLSession(configuration: configuration)
    }()

    init(token: String, endpoint: URL) {
        self.token = token
        self.endpoint = endpoint
    }

    func forward(_ line: String) async {
        let message = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any]
        let isInitialize = message?["method"] as? String == "initialize"
        if !isInitialize { await untilInitialized() }
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.httpBody = Data(line.utf8)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let sessionId { request.setValue(sessionId, forHTTPHeaderField: "Mcp-Session-Id") }
        do {
            let (data, response) = try await session.data(for: request)
            let http = response as? HTTPURLResponse
            if isInitialize {
                sessionId = http?.value(forHTTPHeaderField: "Mcp-Session-Id")
                markInitialized()
            }
            if !data.isEmpty, let text = String(data: data, encoding: .utf8) {
                write(text.replacingOccurrences(of: "\n", with: ""))
            } else if let status = http?.statusCode, status >= 400 {
                fail(message, "Lucarne answered HTTP \(status)")
            }
        } catch {
            if isInitialize { markInitialized() }
            fail(message, "Lucarne is not running, or its MCP server is off (Lucarne › Settings › Agents (MCP)): \(error.localizedDescription)")
        }
    }

    func close() async {
        guard let sessionId else { return }
        var request = URLRequest(url: endpoint)
        request.httpMethod = "DELETE"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue(sessionId, forHTTPHeaderField: "Mcp-Session-Id")
        _ = try? await session.data(for: request)
    }

    private func untilInitialized() async {
        if initialized { return }
        await withCheckedContinuation { waiting.append($0) }
    }

    private func markInitialized() {
        initialized = true
        waiting.forEach { $0.resume() }
        waiting.removeAll()
    }

    /// A request (it has an id) gets a JSON-RPC error; a notification gets nothing.
    private func fail(_ message: [String: Any]?, _ text: String) {
        guard let message, let id = message["id"] else { return }
        let error: [String: Any] = ["jsonrpc": "2.0", "id": id, "error": ["code": -32603, "message": text]]
        if let data = try? JSONSerialization.data(withJSONObject: error), let line = String(data: data, encoding: .utf8) {
            write(line)
        }
    }

    private func write(_ line: String) {
        FileHandle.standardOutput.write(Data((line + "\n").utf8))
    }
}

let relay = Relay(token: token, endpoint: endpoint)
let done = DispatchSemaphore(value: 0)
Task.detached {
    await withTaskGroup(of: Void.self) { group in
        while let line = readLine(strippingNewline: true) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            group.addTask { await relay.forward(trimmed) }
        }
        await group.waitForAll()
    }
    await relay.close()
    done.signal()
}
done.wait()
