import Citadel
import Crypto
import Foundation
import NIOCore
import NIOSSH

/// Where the app keeps the accepted host keys. The engine never reads the disk: the app implements this
/// (a `known_hosts.json` in its Application Support folder) and the engine only asks and records.
public protocol SSHHostKeyStore: AnyObject, Sendable {
    /// The accepted fingerprint for `host:port`, if any.
    func fingerprint(for id: String) throws -> String?
    /// Records `fingerprint` unless `id` already has one, which is never replaced, and returns the one now stored.
    func save(_ fingerprint: String, for id: String) throws -> String
    /// Whether the user's own `~/.ssh/known_hosts` already accepts this key, so that it is not asked again.
    func systemTrusts(host: String, port: Int, fingerprint: String) -> Bool
}

public extension SSHHostKeyStore {
    func systemTrusts(host: String, port: Int, fingerprint: String) -> Bool { false }
}

/// Reads an OpenSSH `known_hosts` file: plain names, `[host]:port`, wildcards, `!` negations,
/// hashed names (`|1|salt|hash`), and `@revoked` lines, which refuse the key. `@cert-authority` lines are skipped.
public enum OpenSSHKnownHosts {
    public static func trusts(_ contents: String, host: String, port: Int, fingerprint: String) -> Bool {
        let name = port == 22 ? host.lowercased() : "[\(host.lowercased())]:\(port)"
        var trusted = false
        for rawLine in contents.split(whereSeparator: \.isNewline) {
            var fields = rawLine.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            guard let first = fields.first, !first.hasPrefix("#") else { continue }
            var marker: String?
            if first.hasPrefix("@") {
                marker = first
                fields.removeFirst()
            }
            guard fields.count >= 3, matches(fields[0], name: name) else { continue }
            guard let presented = try? SSHHostKeyVerifier.fingerprint(openSSHPublicKey: fields[1] + " " + fields[2]),
                  presented == fingerprint else { continue }
            switch marker {
            case nil: trusted = true
            case "@revoked": return false
            default: continue
            }
        }
        return trusted
    }

    static func matches(_ field: String, name: String) -> Bool {
        if field.hasPrefix("|1|") { return hashedMatches(field, name: name) }
        var matched = false
        for pattern in field.lowercased().split(separator: ",") {
            if pattern.hasPrefix("!") {
                if wildcard(String(pattern.dropFirst()), name) { return false }
            } else if wildcard(String(pattern), name) {
                matched = true
            }
        }
        return matched
    }

    private static func hashedMatches(_ field: String, name: String) -> Bool {
        let parts = field.split(separator: "|", omittingEmptySubsequences: true)
        guard parts.count == 3, let salt = Data(base64Encoded: String(parts[1])),
              let expected = Data(base64Encoded: String(parts[2])) else { return false }
        let mac = HMAC<Insecure.SHA1>.authenticationCode(for: Data(name.utf8), using: SymmetricKey(data: salt))
        return Data(mac) == expected
    }

    /// `*` and `?` as in OpenSSH patterns.
    private static func wildcard(_ pattern: String, _ text: String) -> Bool {
        let p = Array(pattern), t = Array(text)
        var pi = 0, ti = 0, star = -1, mark = 0
        while ti < t.count {
            if pi < p.count, p[pi] == "?" || p[pi] == t[ti] {
                pi += 1; ti += 1
            } else if pi < p.count, p[pi] == "*" {
                star = pi; mark = ti; pi += 1
            } else if star >= 0 {
                pi = star + 1; mark += 1; ti = mark
            } else {
                return false
            }
        }
        while pi < p.count, p[pi] == "*" { pi += 1 }
        return pi == p.count
    }
}

public enum SSHHostKeyDecision: Equatable {
    case trust
    case ask
    case changed(old: String)
}

/// Checks the host key of each SSH server against the app's store, asking the user the first time.
public struct SSHHostKeyVerifier: Sendable {
    /// Shows the fingerprint and returns whether the user accepts it. Called off the main thread.
    public typealias Prompt = @Sendable (_ host: String, _ port: Int, _ fingerprint: String) async -> Bool

    /// The error message of a refused key starts with this title, so that the app can show it in full.
    public static let changedTitle = String(localized: "Clé d’hôte SSH modifiée", bundle: .module)

    let store: SSHHostKeyStore
    let prompt: Prompt

    public init(store: SSHHostKeyStore, prompt: @escaping Prompt) {
        self.store = store
        self.prompt = prompt
    }

    /// `host:port` as resolved after `~/.ssh/config`.
    public static func identifier(host: String, port: Int) -> String {
        "\(host.lowercased()):\(port)"
    }

    public static func decide(stored: String?, presented: String) -> SSHHostKeyDecision {
        guard let stored else { return .ask }
        return stored == presented ? .trust : .changed(old: stored)
    }

    public static func changedMessage(id: String, old: String, new: String) -> String {
        let title = changedTitle
        return String(
            localized: """
            \(title) pour \(id). Connexion refusée. Ancienne empreinte : \(old). Nouvelle empreinte : \(new). \
            Si le changement est légitime, supprime l’entrée « \(id) » dans known_hosts.json \
            (dossier Application Support/Lucarne), puis reconnecte-toi.
            """,
            bundle: .module
        )
    }

    static func changed(id: String, old: String, new: String) -> SwiftEngineError {
        .hostKeyChanged(changedMessage(id: id, old: old, new: new))
    }

    /// OpenSSH format: `SHA256:` and the base64 of the SHA-256 of the key blob, without padding.
    static func fingerprint(of key: NIOSSHPublicKey) throws -> String {
        try fingerprint(openSSHPublicKey: String(openSSHPublicKey: key))
    }

    /// A line without a key blob is an error: every such key would otherwise share one fingerprint.
    static func fingerprint(openSSHPublicKey line: String) throws -> String {
        let fields = line.split(separator: " ")
        guard fields.count >= 2, let blob = Data(base64Encoded: String(fields[1])), !blob.isEmpty else {
            throw SwiftEngineError.failure(String(localized: "clé d’hôte SSH illisible", bundle: .module))
        }
        return fingerprint(blob: blob)
    }

    static func fingerprint(blob: Data) -> String {
        let digest = Data(SHA256.hash(data: blob)).base64EncodedString()
        return "SHA256:" + digest.replacingOccurrences(of: "=", with: "")
    }
}

/// What a handshake saw, read back once it failed: Citadel hides the reason of a refused host key.
final class SSHHostKeyRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _unknown: String?
    private var _failure: SwiftEngineError?

    var unknown: String? { lock.withLock { _unknown } }
    var failure: SwiftEngineError? { lock.withLock { _failure } }

    func recordUnknown(_ fingerprint: String) { lock.withLock { _unknown = fingerprint } }
    func record(_ failure: SwiftEngineError) { lock.withLock { _failure = failure } }
}

/// Answers on the event loop without waiting: an unknown key ends the handshake so that the user is asked
/// outside of it (Citadel gives a handshake 10 seconds), then the connection is opened again with that key.
struct SSHHostKeyDelegate: NIOSSHClientServerAuthenticationDelegate {
    struct Unknown: Error {}

    let id: String
    let known: String?
    let recorder: SSHHostKeyRecorder

    func validateHostKey(hostKey: NIOSSHPublicKey, validationCompletePromise: EventLoopPromise<Void>) {
        let presented: String
        do {
            presented = try SSHHostKeyVerifier.fingerprint(of: hostKey)
        } catch {
            let failure = SwiftEngineError.failure(String(localized: "clé d’hôte SSH illisible", bundle: .module))
            recorder.record(failure)
            validationCompletePromise.fail(failure)
            return
        }
        switch SSHHostKeyVerifier.decide(stored: known, presented: presented) {
        case .trust:
            validationCompletePromise.succeed(())
        case .ask:
            recorder.recordUnknown(presented)
            validationCompletePromise.fail(Unknown())
        case .changed(let old):
            let failure = SSHHostKeyVerifier.changed(id: id, old: old, new: presented)
            recorder.record(failure)
            validationCompletePromise.fail(failure)
        }
    }
}
