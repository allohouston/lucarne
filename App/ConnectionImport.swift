import Foundation

/// A connection read from an import file, before it becomes a favorite.
struct ImportedConnection {
    var name: String
    var folderPath: [String]
    var uri: String
    var user: String
    var password: String
    var readOnly: Bool
    var color: String?
    var ssh: SSHTunnel?
    var sshPasswordOnly = false

    /// Named like production: the word `prod` or `production` in its name or one of its folders, whatever the case
    /// (`Client Prod`, `api-prod`, `PROD/eu`). `preprod` and `product` are other words and do not count.
    var looksLikeProduction: Bool {
        ([name] + folderPath).contains { text in
            text.lowercased().split { !$0.isLetter && !$0.isNumber }.contains { $0 == "prod" || $0 == "production" }
        }
    }
}

/// The kinds of file the import recognizes, found from the content, whatever the file is called.
enum ConnectionImportFormat {
    case studio3T
    case compass
    case uriList

    var label: String {
        switch self {
        case .studio3T: return String(localized: "export Studio 3T")
        case .compass: return String(localized: "export MongoDB Compass")
        case .uriList: return String(localized: "liste d’URI")
        }
    }
}

enum ConnectionImportError: LocalizedError {
    case unknownFormat
    case empty(ConnectionImportFormat)

    var errorDescription: String? {
        switch self {
        case .unknownFormat:
            return String(localized: "Format non reconnu : le fichier ne contient ni URI MongoDB, ni export de connexions.")
        case .empty(let format):
            let label = format.label
            return String(localized: "Aucune connexion utilisable dans ce fichier (\(label)).")
        }
    }
}

enum ConnectionImport {
    struct Result {
        var format: ConnectionImportFormat
        var connections: [ImportedConnection]
        /// Compass exports encrypt passwords with a passphrase: those connections come without theirs.
        var encryptedSecrets = 0
        /// SSH servers on another port than 22: the port goes in `~/.ssh/config`, where the tunnel reads it.
        var sshPorts: [String] = []
    }

    /// Detects the format from the content, then reads every connection it can.
    static func parse(_ text: String) throws -> Result {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("{") || trimmed.hasPrefix("[") {
            guard let result = compass(trimmed) else { throw ConnectionImportError.unknownFormat }
            return try nonEmpty(result)
        }
        let lines = trimmed.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        if lines.contains(where: { $0.contains("3t.connection.name=") }) {
            return try nonEmpty(Result(format: .studio3T, connections: lines.compactMap(studio3T)))
        }
        guard lines.contains(where: { $0.contains("mongodb://") || $0.contains("mongodb+srv://") }) else {
            throw ConnectionImportError.unknownFormat
        }
        return try nonEmpty(Result(format: .uriList, connections: lines.compactMap(uriLine)))
    }

    private static func nonEmpty(_ result: Result) throws -> Result {
        guard !result.connections.isEmpty else { throw ConnectionImportError.empty(result.format) }
        return result
    }

    // MARK: - URI

    private static let keptKeys: Set<String> = [
        "retrywrites", "loadbalanced", "connecttimeoutms", "serverselectiontimeoutms",
        "authsource", "authmechanism", "replicaset", "readpreference", "ssl", "tls",
        "sslinvalidhostnameallowed", "appname", "directconnection",
    ]

    /// A MongoDB URI split into what a favorite stores: credentials apart, only the options the engine reads.
    private struct ParsedURI {
        var scheme: String
        var hosts: String
        var database: String
        var user: String
        var password: String
        var kept: [(String, String)]
        /// Studio 3T keeps its own settings as `3t.*` options.
        var meta: [String: String]

        var uri: String {
            var uri = "\(scheme)://\(hosts)"
            if !database.isEmpty { uri += "/\(database)" }
            if !kept.isEmpty { uri += "?" + kept.map { "\($0.0)=\($0.1)" }.joined(separator: "&") }
            return uri
        }

        var firstHost: (host: String, port: Int) {
            let first = hosts.split(separator: ",").first.map(String.init) ?? hosts
            guard let colon = first.lastIndex(of: ":"),
                  let port = Int(first[first.index(after: colon)...]),
                  (1...65535).contains(port)
            else { return (first, 27017) }
            return (String(first[..<colon]), port)
        }

        /// Anything but a local server opens read-only: writing stays a deliberate choice.
        var isLocal: Bool {
            scheme == "mongodb" && ["localhost", "127.0.0.1", "::1"].contains(firstHost.host.lowercased())
        }
    }

    private static func parseURI(_ text: String) -> ParsedURI? {
        guard let start = text.range(of: "mongodb+srv://") ?? text.range(of: "mongodb://") else { return nil }
        let scheme = text[start].hasPrefix("mongodb+srv") ? "mongodb+srv" : "mongodb"
        let rest = text[start.upperBound...].split(whereSeparator: \.isWhitespace).first.map(String.init) ?? ""
        let queryParts = rest.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        let beforeQuery = queryParts.isEmpty ? "" : String(queryParts[0])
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
        let hosts = slash.isEmpty ? "" : String(slash[0])
        guard !hosts.isEmpty else { return nil }
        let database = slash.count > 1 ? String(slash[1]) : ""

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
        return ParsedURI(scheme: scheme, hosts: hosts, database: database, user: user, password: password, kept: kept, meta: meta)
    }

    // MARK: - URI list

    /// One URI per line, optionally preceded by a name: `Prod = mongodb://…`, `Prod: mongodb://…`, `Prod<TAB>mongodb://…`.
    /// Without a name, the host (and database) names the connection.
    private static func uriLine(_ line: String) -> ImportedConnection? {
        guard !line.hasPrefix("#"), let parsed = parseURI(line),
              let start = line.range(of: "mongodb+srv://") ?? line.range(of: "mongodb://") else { return nil }
        let prefix = line[..<start.lowerBound].trimmingCharacters(in: CharacterSet(charactersIn: " \t=:,;\"'"))
        let host = parsed.firstHost.host
        let name = prefix.isEmpty ? (parsed.database.isEmpty ? host : "\(host)/\(parsed.database)") : prefix
        return ImportedConnection(
            name: name, folderPath: [], uri: parsed.uri, user: parsed.user, password: parsed.password,
            readOnly: false, color: nil, ssh: nil
        )
    }

    // MARK: - Studio 3T

    /// A line of a Studio 3T "URI" export: a MongoDB URI whose `3t.*` options carry the name, folder, color and SSH.
    private static func studio3T(_ line: String) -> ImportedConnection? {
        guard var parsed = parseURI(line) else { return nil }
        let meta = parsed.meta
        let name = meta["3t.connection.name"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !name.isEmpty else { return nil }
        let address = meta["3t.sshAddress"] ?? ""
        let useSSH = meta["3t.ssh"] == "true" && !address.isEmpty
        if useSSH && parsed.hosts.contains(",") {
            parsed.kept.removeAll { $0.0.lowercased() == "replicaset" }
        }
        let endpoint = parsed.firstHost
        let keyPath = meta["3t.sshPKPath"] ?? ""
        let sshMode = (meta["3t.sshAuthMode"] ?? "").lowercased()
        let ssh = useSSH
            ? SSHTunnel(
                host: address, user: meta["3t.sshUser"] ?? "", mongoHost: endpoint.host, mongoPort: endpoint.port,
                identityFile: keyPath.isEmpty ? nil : keyPath
            )
            : nil
        let folderPath = (meta["3t.group"] ?? "")
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return ImportedConnection(
            name: name, folderPath: folderPath, uri: parsed.uri, user: parsed.user, password: parsed.password,
            readOnly: false, color: rgbHex(meta["3t.defaultColor"] ?? ""), ssh: ssh,
            sshPasswordOnly: ssh != nil && !sshMode.isEmpty && sshMode != "privatekey"
        )
    }

    private static func rgbHex(_ value: String) -> String? {
        let numbers = value.split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
        guard numbers.count == 3, numbers.allSatisfy({ (0...255).contains($0) }) else { return nil }
        return String(format: "%02X%02X%02X", numbers[0], numbers[1], numbers[2])
    }

    // MARK: - MongoDB Compass

    /// The JSON of Compass "Export saved connections": `{ "connections": [ { "favorite": { "name" },
    /// "connectionOptions": { "connectionString", "sshTunnel" } } ] }`, or the bare array.
    private static func compass(_ text: String) -> Result? {
        guard let data = text.data(using: .utf8), let root = try? JSONSerialization.jsonObject(with: data) else { return nil }
        let entries = (root as? [String: Any])?["connections"] as? [[String: Any]] ?? root as? [[String: Any]]
        guard let entries, entries.contains(where: { $0["connectionOptions"] is [String: Any] }) else { return nil }
        var result = Result(format: .compass, connections: [])
        for entry in entries {
            guard let options = entry["connectionOptions"] as? [String: Any],
                  let string = options["connectionString"] as? String,
                  let parsed = parseURI(string) else { continue }
            if entry["connectionSecrets"] is String { result.encryptedSecrets += 1 }
            let favorite = entry["favorite"] as? [String: Any]
            let fallback = parsed.database.isEmpty ? parsed.firstHost.host : "\(parsed.firstHost.host)/\(parsed.database)"
            let name = (favorite?["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? fallback
            var ssh: SSHTunnel?
            var passwordOnly = false
            if let tunnel = options["sshTunnel"] as? [String: Any], let host = tunnel["host"] as? String, !host.isEmpty {
                let port = intValue(tunnel["port"]) ?? 22
                let key = tunnel["identityKeyFile"] as? String
                if port != 22 { result.sshPorts.append("\(host):\(port)") }
                ssh = SSHTunnel(
                    host: host, user: tunnel["username"] as? String ?? "",
                    mongoHost: parsed.firstHost.host, mongoPort: parsed.firstHost.port,
                    identityFile: key?.isEmpty == false ? key : nil
                )
                passwordOnly = key?.isEmpty != false
            }
            result.connections.append(ImportedConnection(
                name: name, folderPath: [], uri: parsed.uri, user: parsed.user, password: parsed.password,
                readOnly: false, color: nil, ssh: ssh, sshPasswordOnly: passwordOnly
            ))
        }
        return result
    }

    /// Compass writes numbers as plain JSON or as Extended JSON (`{ "$numberInt": "22" }`).
    private static func intValue(_ value: Any?) -> Int? {
        if let number = value as? NSNumber { return number.intValue }
        if let object = value as? [String: Any] {
            return ((object["$numberInt"] ?? object["$numberLong"]) as? String).flatMap { Int($0) }
        }
        return nil
    }

    private static func decode(_ value: String) -> String {
        let spaced = value.replacingOccurrences(of: "+", with: " ")
        return spaced.removingPercentEncoding ?? spaced
    }
}
