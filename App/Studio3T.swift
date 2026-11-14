import Foundation

struct Studio3TConnection {
    var name: String
    var folderPath: [String]
    var uri: String
    var user: String
    var password: String
    var readOnly: Bool
    var color: String?
    var ssh: SSHTunnel?
    var sshPasswordOnly = false
}

enum Studio3TImportError: LocalizedError {
    case empty

    var errorDescription: String? {
        String(localized: "Ce fichier ne contient aucune connexion Studio 3T.")
    }
}

enum Studio3TImport {
    private static let keptKeys: Set<String> = [
        "retrywrites", "loadbalanced", "connecttimeoutms", "serverselectiontimeoutms",
        "authsource", "authmechanism", "replicaset", "readpreference", "ssl", "tls",
        "sslinvalidhostnameallowed", "appname",
    ]

    static func parse(_ text: String) -> [Studio3TConnection] {
        text.split(whereSeparator: \.isNewline).compactMap { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("mongodb://") || trimmed.hasPrefix("mongodb+srv://") else { return nil }
            return parseLine(trimmed)
        }
    }

    private static func parseLine(_ line: String) -> Studio3TConnection? {
        let scheme = line.hasPrefix("mongodb+srv://") ? "mongodb+srv" : "mongodb"
        let rest = line.dropFirst(scheme.count + 3)
        let queryParts = rest.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        let beforeQuery = String(queryParts[0])
        let query = queryParts.count > 1 ? String(queryParts[1]) : ""

        var user = ""
        var password = ""
        var hostAndPath = beforeQuery
        if let at = beforeQuery.lastIndex(of: "@") {
            let info = String(beforeQuery[..<at])
            hostAndPath = String(beforeQuery[beforeQuery.index(after: at)...])
            if let colon = info.firstIndex(of: ":") {
                user = decode(String(info[..<colon]))
                password = decode(String(info[info.index(after: colon)...]))
            } else {
                user = decode(info)
            }
        }

        let slash = hostAndPath.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        let hosts = String(slash[0])
        let database = slash.count > 1 ? String(slash[1]) : ""
        guard !hosts.isEmpty else { return nil }

        var kept: [(String, String)] = []
        var meta: [String: String] = [:]
        for pair in query.split(separator: "&") where !pair.isEmpty {
            let bits = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let key = String(bits[0])
            let value = bits.count > 1 ? String(bits[1]) : ""
            if key.hasPrefix("3t.") {
                meta[key] = decode(value)
            } else if keptKeys.contains(key.lowercased()) {
                kept.append((key, value))
            }
        }

        let name = meta["3t.connection.name"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !name.isEmpty else { return nil }
        let address = meta["3t.sshAddress"] ?? ""
        let useSSH = meta["3t.ssh"] == "true" && !address.isEmpty
        if useSSH && hosts.contains(",") {
            kept.removeAll { $0.0.lowercased() == "replicaset" }
        }

        var uri = "\(scheme)://\(hosts)"
        if !database.isEmpty { uri += "/\(database)" }
        if !kept.isEmpty {
            uri += "?" + kept.map { "\($0.0)=\($0.1)" }.joined(separator: "&")
        }

        let endpoint = hostPort(hosts)
        let keyPath = meta["3t.sshPKPath"] ?? ""
        let sshMode = (meta["3t.sshAuthMode"] ?? "").lowercased()
        let ssh = useSSH
            ? SSHTunnel(
                host: address,
                user: meta["3t.sshUser"] ?? "",
                mongoHost: endpoint.host,
                mongoPort: endpoint.port,
                identityFile: keyPath.isEmpty ? nil : keyPath
            )
            : nil
        let local = ["localhost", "127.0.0.1", "::1"].contains(endpoint.host.lowercased())
        let folderPath = (meta["3t.group"] ?? "")
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        return Studio3TConnection(
            name: name,
            folderPath: folderPath,
            uri: uri,
            user: user,
            password: password,
            readOnly: ssh != nil || scheme == "mongodb+srv" || !local,
            color: rgbHex(meta["3t.defaultColor"] ?? ""),
            ssh: ssh,
            sshPasswordOnly: ssh != nil && !sshMode.isEmpty && sshMode != "privatekey"
        )
    }

    private static func hostPort(_ hosts: String) -> (host: String, port: Int) {
        let first = hosts.split(separator: ",").first.map(String.init) ?? hosts
        guard let colon = first.lastIndex(of: ":"),
              let port = Int(first[first.index(after: colon)...]),
              (1...65535).contains(port)
        else { return (first, 27017) }
        return (String(first[..<colon]), port)
    }

    private static func rgbHex(_ value: String) -> String? {
        let numbers = value.split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
        guard numbers.count == 3, numbers.allSatisfy({ (0...255).contains($0) }) else { return nil }
        return String(format: "%02X%02X%02X", numbers[0], numbers[1], numbers[2])
    }

    private static func decode(_ value: String) -> String {
        let spaced = value.replacingOccurrences(of: "+", with: " ")
        return spaced.removingPercentEncoding ?? spaced
    }
}
