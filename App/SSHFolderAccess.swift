import AppKit
import Engine

/// Read access to the user's real `~/.ssh`, granted once through a folder panel and kept as an
/// app-scoped bookmark in the preferences.
enum SSHFolderAccess {
    private static let defaultsKey = "sshFolderBookmark"

    /// Set when the user cancels the panel: the connections stop asking until the next launch.
    static var declined = false

    static var grantedPath: String? { resolve()?.url.path }

    /// Whether the granted folder is ~/.ssh or one of its parents. A subfolder (such as `~/.ssh/agent`, easy to pick by
    /// mistake in the panel) gives no access to the keys and the config.
    static var coversSSHDirectory: Bool {
        grantedPath.map { SSHPaths.isInside(SSHPaths.directory(), directory: $0) } == true
    }

    /// Runs `body` with the granted folder open. Without a grant, `body` runs as is.
    static func withAccess<T>(_ body: () throws -> T) rethrows -> T {
        guard let (url, stale) = resolve() else { return try body() }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        if stale, let fresh = SSHIdentityAccess.bookmark(for: url) {
            UserDefaults.standard.set(fresh, forKey: defaultsKey)
        }
        return try body()
    }

    static func request(on window: NSWindow?, done: @escaping (Bool) -> Void) {
        let panel = NSOpenPanel()
        panel.directoryURL = URL(fileURLWithPath: SSHPaths.directory(), isDirectory: true)
        panel.showsHiddenFiles = true
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.message = String(localized: "\(About.name) a besoin de lire ~/.ssh pour utiliser vos clés et votre config SSH. Choisissez le dossier .ssh.")
        panel.prompt = String(localized: "Autoriser")
        let guide = SubfolderGuard()
        panel.delegate = guide
        let finish = { (response: NSApplication.ModalResponse) in
            withExtendedLifetime(guide) {}
            guard response == .OK, let url = panel.url, let bookmark = SSHIdentityAccess.bookmark(for: url) else {
                declined = true
                done(false)
                return
            }
            UserDefaults.standard.set(bookmark, forKey: defaultsKey)
            declined = false
            let entries = (try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []
            guard SSHPaths.looksLikeSSHFolder(url.path, entries: entries) else {
                warn(url, on: window) { done(true) }
                return
            }
            done(true)
        }
        if let window {
            panel.beginSheetModal(for: window, completionHandler: finish)
        } else {
            panel.begin(completionHandler: finish)
        }
    }

    /// Greys out the subfolders of ~/.ssh and refuses one if typed: the button must grant ~/.ssh itself.
    private final class SubfolderGuard: NSObject, NSOpenSavePanelDelegate {
        private let directory = SSHPaths.directory()

        private func isSubfolder(_ url: URL) -> Bool {
            let path = url.standardized.path
            return path != directory && SSHPaths.isInside(path, directory: directory)
        }

        func panel(_ sender: Any, shouldEnable url: URL) -> Bool {
            !isSubfolder(url)
        }

        func panel(_ sender: Any, validate url: URL) throws {
            guard isSubfolder(url) else { return }
            throw NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError + 1, userInfo: [
                NSLocalizedDescriptionKey: String(localized: "Choisissez le dossier .ssh lui-même, pas un de ses sous-dossiers."),
            ])
        }
    }

    private static func resolve() -> (url: URL, stale: Bool)? {
        guard let data = UserDefaults.standard.data(forKey: defaultsKey) else { return nil }
        var stale = false
        guard let url = try? URL(
            resolvingBookmarkData: data,
            options: .withSecurityScope,
            relativeTo: nil,
            bookmarkDataIsStale: &stale
        ) else { return nil }
        return (url, stale)
    }

    private static func warn(_ url: URL, on window: NSWindow?, done: @escaping () -> Void) {
        let alert = NSAlert()
        let folderName = url.lastPathComponent
        alert.messageText = String(localized: "Ce dossier ne ressemble pas à ~/.ssh")
        alert.informativeText = String(localized: "« \(folderName) » ne contient ni config ni clé. L’accès est enregistré quand même, mais votre config et vos clés ne seront lues que si elles sont dedans.")
        if let window {
            alert.beginSheetModal(for: window) { _ in done() }
        } else {
            alert.runModal()
            done()
        }
    }
}
