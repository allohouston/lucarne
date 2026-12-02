import AppKit
import Engine

/// `known_hosts.json`, next to favorites.json: `{"host:port": "SHA256:…"}`. To forget a server, delete its entry.
/// `~/.ssh/known_hosts` is only read (when the .ssh folder is granted) to skip the prompt for a key it already lists.
final class KnownHosts: SSHHostKeyStore {
    private let url: URL
    private let lock = NSLock()

    init(directory: URL? = nil) {
        url = (directory ?? ConnectionStore.defaultDirectory()).appendingPathComponent("known_hosts.json")
    }

    func fingerprint(for id: String) throws -> String? {
        try lock.withLock { try load()[id] }
    }

    func save(_ fingerprint: String, for id: String) throws -> String {
        try lock.withLock {
            var entries = try load()
            if let existing = entries[id] { return existing }
            entries[id] = fingerprint
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(entries).write(to: url, options: .atomic)
            return fingerprint
        }
    }

    /// Reads `~/.ssh/known_hosts` through the granted .ssh folder; without that grant, nothing is trusted here.
    func systemTrusts(host: String, port: Int, fingerprint: String) -> Bool {
        SSHFolderAccess.withAccess {
            let path = SSHPaths.directory() + "/known_hosts"
            guard let contents = try? String(contentsOfFile: path, encoding: .utf8) else { return false }
            return OpenSSHKnownHosts.trusts(contents, host: host, port: port, fingerprint: fingerprint)
        }
    }

    /// A missing file is an empty list; an unreadable one is an error, so that a damaged file never
    /// makes every server look unknown.
    private func load() throws -> [String: String] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [:] }
        return try JSONDecoder().decode([String: String].self, from: Data(contentsOf: url))
    }

    /// An unanswered alert is refused after this, so that a lost sheet never holds the connection forever.
    static let promptTimeout: TimeInterval = 120

    /// The engine awaits this away from the main thread, which stays free while the alert is up.
    static func ask(host: String, port: Int, fingerprint: String) async -> Bool {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async {
                var answered = false
                func answer(_ accepted: Bool) {
                    guard !answered else { return }
                    answered = true
                    continuation.resume(returning: accepted)
                }
                let alert = NSAlert()
                DispatchQueue.main.asyncAfter(deadline: .now() + promptTimeout) {
                    guard !answered else { return }
                    answer(false)
                    if let parent = alert.window.sheetParent {
                        parent.endSheet(alert.window, returnCode: .abort)
                    } else if NSApp.modalWindow === alert.window {
                        NSApp.abortModal()
                    }
                }
                alert.messageText = String(localized: "Faire confiance à ce serveur SSH ?")
                alert.informativeText = String(localized: """
                    Première connexion à \(host):\(port).

                    Empreinte de la clé d’hôte (SHA256) :
                    \(fingerprint)

                    Comparez-la à celle de votre serveur avant d’accepter. Elle sera enregistrée dans known_hosts.json.
                    """)
                alert.addButton(withTitle: String(localized: "Accepter"))
                alert.addButton(withTitle: String(localized: "Annuler"))
                let main = NSApp.windows.first { $0.windowController is MainWindowController && $0.isVisible }
                guard var window = main else {
                    answer(alert.runModal() == .alertFirstButtonReturn)
                    return
                }
                while let sheet = window.attachedSheet { window = sheet }
                alert.beginSheetModal(for: window) { response in
                    answer(response == .alertFirstButtonReturn)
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
        alert.addButton(withTitle: String(localized: "OK"))
        if let window {
            alert.beginSheetModal(for: window)
        } else {
            alert.runModal()
        }
    }
}
