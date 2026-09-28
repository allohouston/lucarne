import Foundation

enum NodeError: LocalizedError {
    case nodeMissing
    case sidecarMissing
    case badResponse
    case closed(String)

    var errorDescription: String? {
        switch self {
        case .nodeMissing:
            return "node introuvable"
        case .sidecarMissing:
            return "sidecar introuvable"
        case .badResponse:
            return "réponse sidecar illisible"
        case .closed(let message):
            return message.isEmpty ? "sidecar fermé" : message
        }
    }
}

enum NodeBinary {
    static func resolve() throws -> String {
        if let override = ProcessInfo.processInfo.environment["MONGOEXPLORER_NODE"],
           FileManager.default.isExecutableFile(atPath: override) {
            return override
        }

        let nvm = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".nvm/versions/node")
        if let entries = try? FileManager.default.contentsOfDirectory(
            at: nvm,
            includingPropertiesForKeys: nil
        ) {
            let bins = entries.compactMap { directory -> (version: [Int], path: String)? in
                let path = directory.appendingPathComponent("bin/node").path
                guard FileManager.default.isExecutableFile(atPath: path) else { return nil }
                let name = directory.lastPathComponent.hasPrefix("v")
                    ? String(directory.lastPathComponent.dropFirst())
                    : directory.lastPathComponent
                let version = name.split(separator: ".").compactMap { Int($0) }
                return (version, path)
            }.sorted { lhs, rhs in
                for (left, right) in zip(lhs.version, rhs.version) where left != right {
                    return left > right
                }
                return lhs.version.count > rhs.version.count
            }
            if let best = bins.first {
                return best.path
            }
        }

        for path in ["/opt/homebrew/bin/node", "/usr/local/bin/node"]
            where FileManager.default.isExecutableFile(atPath: path) {
            return path
        }
        throw NodeError.nodeMissing
    }
}

enum SidecarLocation {
    static func directory() throws -> URL {
        var candidates: [String] = []
        if let env = ProcessInfo.processInfo.environment["MONGOEXPLORER_SIDECAR"], !env.isEmpty {
            candidates.append(env)
        }
        let cwd = FileManager.default.currentDirectoryPath
        candidates.append((cwd as NSString).appendingPathComponent("Sidecar"))
        candidates.append((cwd as NSString).appendingPathComponent("../Sidecar"))

        var walk = URL(fileURLWithPath: cwd, isDirectory: true)
        for _ in 0..<5 {
            candidates.append(walk.appendingPathComponent("Sidecar").path)
            walk.deleteLastPathComponent()
        }

        for candidate in candidates {
            let url = URL(fileURLWithPath: candidate, isDirectory: true).standardizedFileURL
            let index = url.appendingPathComponent("index.ts")
            if FileManager.default.fileExists(atPath: index.path) {
                return url
            }
        }
        throw NodeError.sidecarMissing
    }
}

final class NodeProcess {
    private let process = Process()
    private let stderr = Pipe()
    private let stderrLock = NSLock()
    private var stderrText = ""
    private(set) var rpc: RpcClient!

    func start() throws {
        let node = try NodeBinary.resolve()
        let sidecar = try SidecarLocation.directory()
        process.executableURL = URL(fileURLWithPath: node)
        process.arguments = [
            "--experimental-strip-types",
            sidecar.appendingPathComponent("index.ts").path,
        ]
        process.currentDirectoryURL = sidecar
        var environment = ProcessInfo.processInfo.environment
        environment["NODE_NO_WARNINGS"] = "1"
        process.environment = environment

        let input = Pipe()
        let output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = stderr
        stderr.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty, let text = String(data: data, encoding: .utf8) else { return }
            self?.appendStderr(text)
        }

        try process.run()
        rpc = RpcClient(
            stdin: input.fileHandleForWriting,
            stdout: output.fileHandleForReading
        ) { [weak self] in
            self?.currentStderr() ?? ""
        }
    }

    private func appendStderr(_ text: String) {
        stderrLock.lock()
        stderrText += text
        stderrLock.unlock()
    }

    private func currentStderr() -> String {
        stderrLock.lock()
        defer { stderrLock.unlock() }
        return stderrText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func stop() {
        rpc?.close()
        stderr.fileHandleForReading.readabilityHandler = nil
        if process.isRunning {
            process.terminate()
        }
    }
}
