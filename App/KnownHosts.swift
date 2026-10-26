import AppKit
import Engine

/// `known_hosts.json`, next to favorites.json: `{"host:port": "SHA256:…"}`. Not `~/.ssh/known_hosts`,
/// which the sandbox forbids. To forget a server, delete its entry.
final class KnownHosts: SSHHostKeyStore {
    private let url: URL
    private let lock = NSLock()

    init(directory: URL? = nil) {
        url = (directory ?? ConnectionStore.defaultDirectory()).appendingPathComponent("known_hosts.json")
    }

    func fingerprint(for id: String) throws -> String? {
        try lock.withLock { try load()[id] }
    }

    func save(_ fingerprint: String, for id: String) throws {
        try lock.withLock {
            var entries = try load()
            entries[id] = fingerprint
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(entries).write(to: url, options: .atomic)
        }
    }

    /// A missing file is an empty list; an unreadable one is an error, so that a damaged file never
    /// makes every server look unknown.
    private func load() throws -> [String: String] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [:] }
        return try JSONDecoder().decode([String: String].self, from: Data(contentsOf: url))
    }

    /// The engine awaits this away from the main thread, which stays free while the alert is up.
    static func ask(host: String, port: Int, fingerprint: String) async -> Bool {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async {
                let alert = NSAlert()
                alert.messageText = "Faire confiance à ce serveur SSH ?"
                alert.informativeText = "Première connexion à \(host):\(port).\n\n"
                    + "Empreinte de la clé d’hôte (SHA256) :\n\(fingerprint)\n\n"
                    + "Compare-la à celle de ton serveur avant d’accepter. "
                    + "Elle sera enregistrée dans known_hosts.json."
                alert.addButton(withTitle: "Accepter")
                alert.addButton(withTitle: "Annuler")
                guard var window = NSApp.keyWindow ?? NSApp.mainWindow else {
                    continuation.resume(returning: alert.runModal() == .alertFirstButtonReturn)
                    return
                }
                while let sheet = window.attachedSheet { window = sheet }
                alert.beginSheetModal(for: window) { response in
                    continuation.resume(returning: response == .alertFirstButtonReturn)
                }
            }
        }
    }

    /// Shows a refused (changed) key in full: the status line would cut it.
    static func showRefusal(_ message: String, on window: NSWindow?) {
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = SSHHostKeyVerifier.changedTitle
        alert.informativeText = message
        alert.addButton(withTitle: "OK")
        if let window {
            alert.beginSheetModal(for: window)
        } else {
            alert.runModal()
        }
    }
}
