import Foundation

/// Paths of the user's real `~/.ssh`. Under the App Sandbox `~` points into the container, so the
/// home comes from the password database.
public enum SSHPaths {
    public static let realHome = getpwuid(getuid()).map { String(cString: $0.pointee.pw_dir) } ?? NSHomeDirectory()

    public enum KeyAccess: Equatable {
        case bookmark
        case folder
        case none
    }

    public static func directory(home: String = realHome) -> String {
        home + "/.ssh"
    }

    public static func expand(_ path: String, home: String = realHome) -> String {
        if path == "~" { return home }
        return path.hasPrefix("~/") ? home + path.dropFirst(1) : path
    }

    public static func isInside(_ path: String, directory: String) -> Bool {
        let path = URL(fileURLWithPath: path).standardized.path
        let directory = URL(fileURLWithPath: directory).standardized.path
        return path == directory || path.hasPrefix(directory + "/")
    }

    /// How a key file gets read: its own bookmark first, then the granted folder when it contains the key.
    public static func keyAccess(_ path: String, hasKeyBookmark: Bool, grantedFolder: String?, home: String = realHome) -> KeyAccess {
        if hasKeyBookmark { return .bookmark }
        if let grantedFolder, isInside(expand(path, home: home), directory: grantedFolder) { return .folder }
        return .none
    }

    public static func looksLikeSSHFolder(_ path: String, entries: [String]) -> Bool {
        URL(fileURLWithPath: path).lastPathComponent == ".ssh"
            || entries.contains { $0 == "config" || $0.hasPrefix("id_") }
    }
}
