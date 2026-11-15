import Foundation

/// Brings over what the app kept when it was called MongoExplorer (bundle id `local.mongoexplorer`): favorites,
/// query history, journal and known hosts, then the settings. It runs once, before anything reads them, and only
/// copies: the old files stay where they were.
///
/// The sandbox gave the old app its own container. macOS asks the user once before letting Lucarne read it.
/// Saved passwords move on first use (`ConnectionStore.secret`). Security-scoped bookmarks belong to the app that
/// made them: the SSH keys and the `~/.ssh` folder are asked again once.
enum Migration {
    private static let doneKey = "migration.fromMongoExplorer"
    private static let previousBundleId = "local.mongoexplorer"
    private static let files = ["favorites.json", "queries.json", "known_hosts.json", "journal.sqlite", "journal.sqlite-journal"]
    /// App-scoped bookmarks of the old app do not resolve here.
    private static let skippedDefaults: Set<String> = ["sshFolderBookmark"]

    static func run() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: doneKey) else { return }
        defer { defaults.set(true, forKey: doneKey) }
        let target = ConnectionStore.defaultDirectory()
        guard !FileManager.default.fileExists(atPath: target.appendingPathComponent("favorites.json").path) else { return }
        guard let home = realHome() else { return }
        let container = home.appendingPathComponent("Library/Containers/\(previousBundleId)/Data/Library", isDirectory: true)
        let sources = [
            container.appendingPathComponent("Application Support/MongoExplorer", isDirectory: true),
            // Before the sandbox, the app wrote to the real Application Support.
            home.appendingPathComponent("Library/Application Support/MongoExplorer", isDirectory: true),
        ]
        guard let source = sources.first(where: {
            FileManager.default.fileExists(atPath: $0.appendingPathComponent("favorites.json").path)
        }) else { return }
        try? FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        for name in files {
            let from = source.appendingPathComponent(name)
            let to = target.appendingPathComponent(name)
            guard FileManager.default.fileExists(atPath: from.path), !FileManager.default.fileExists(atPath: to.path) else { continue }
            try? FileManager.default.copyItem(at: from, to: to)
        }
        let preferences = container.appendingPathComponent("Preferences/\(previousBundleId).plist")
        if let previous = NSDictionary(contentsOf: preferences) as? [String: Any] {
            for (key, value) in previous where !skippedDefaults.contains(key) && defaults.object(forKey: key) == nil {
                defaults.set(value, forKey: key)
            }
        }
    }

    /// The user's home, not the sandbox container that `NSHomeDirectory()` returns.
    private static func realHome() -> URL? {
        guard let entry = getpwuid(getuid()), let directory = entry.pointee.pw_dir else { return nil }
        return URL(fileURLWithPath: String(cString: directory), isDirectory: true)
    }
}
