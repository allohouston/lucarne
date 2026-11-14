import Foundation

/// A pasted connection string, split the way the form stores it: the credentials leave the URI
/// (the password goes to the Keychain), and `uri` keeps the scheme, hosts, database, and options.
public struct ConnectionURI: Equatable {
    public var uri: String
    /// Nil when the URI has no `user@` part.
    public var user: String?
    /// Nil when the URI has no `:password` part.
    public var password: String?

    public static func parse(_ text: String) throws -> ConnectionURI {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let scheme = ["mongodb+srv://", "mongodb://"].first(where: text.hasPrefix) else {
            throw SwiftEngineError.failure(String(localized: "L’URI doit commencer par mongodb:// ou mongodb+srv://.", bundle: .module))
        }
        let rest = text.dropFirst(scheme.count)
        let queryStart = rest.firstIndex(of: "?") ?? rest.endIndex
        let head = rest[..<queryStart]
        // The last "@" ends the user info: an "@" left unencoded in a password still parses.
        let at = head.lastIndex(of: "@")
        let hosts = at.map { head[head.index(after: $0)...] } ?? head
        if hosts.prefix(while: { $0 != "/" }).isEmpty {
            throw SwiftEngineError.failure(String(localized: "L’URI ne contient aucun hôte.", bundle: .module))
        }
        guard let at else { return ConnectionURI(uri: text, user: nil, password: nil) }

        let info = head[..<at]
        let colon = info.firstIndex(of: ":")
        let rawUser = String(colon.map { info[..<$0] } ?? info)
        let rawPassword = colon.map { String(info[info.index(after: $0)...]) }
        guard let user = rawUser.removingPercentEncoding,
              rawPassword == nil || rawPassword?.removingPercentEncoding != nil
        else {
            throw SwiftEngineError.failure(String(localized: "Identifiants illisibles : encode @ en %40 et : en %3A.", bundle: .module))
        }
        return ConnectionURI(
            uri: scheme + hosts + rest[queryStart...],
            user: user,
            password: rawPassword?.removingPercentEncoding
        )
    }
}
