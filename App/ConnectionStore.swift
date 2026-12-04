import Engine
import Foundation
import Security

enum SecretKind: String {
    case password
    /// No longer stored: 0.3.1 could keep the SSH key passphrase in the keychain; only removed now.
    case passphrase
}

struct SSHTunnel: Codable, Equatable {
    var host: String
    var user: String
    var mongoHost: String
    var mongoPort: Int
    var identityFile: String? = nil
    var identityBookmark: Data? = nil
}

/// Opens the file the user picked (an SSH key, a CA certificate) through its security-scoped bookmark.
/// Call `stop()` once the file has been read.
final class SSHIdentityAccess {
    let url: URL
    let refreshedBookmark: Data?
    private let scoped: Bool

    convenience init?(_ ssh: SSHTunnel) {
        guard let data = ssh.identityBookmark else { return nil }
        self.init(bookmark: data)
    }

    init?(bookmark data: Data) {
        var stale = false
        guard let url = try? URL(
            resolvingBookmarkData: data,
            options: .withSecurityScope,
            relativeTo: nil,
            bookmarkDataIsStale: &stale
        ) else { return nil }
        self.url = url
        scoped = url.startAccessingSecurityScopedResource()
        refreshedBookmark = stale ? Self.bookmark(for: url) : nil
    }

    func stop() {
        if scoped { url.stopAccessingSecurityScopedResource() }
    }

    static func bookmark(for url: URL) -> Data? {
        try? url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
    }

    static func hasWorkingBookmark(_ ssh: SSHTunnel) -> Bool {
        guard let access = SSHIdentityAccess(ssh) else { return false }
        access.stop()
        return true
    }

    static func isPermissionDenied(path: String) -> Bool {
        let expanded = SSHPaths.expand(path)
        do {
            let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: expanded))
            try handle.close()
            return false
        } catch let error as NSError {
            return error.code == NSFileReadNoPermissionError
                || (error.domain == NSPOSIXErrorDomain && [EPERM, EACCES].contains(Int32(error.code)))
        }
    }
}

struct FavoriteFolder: Codable, Equatable {
    var id: String
    var name: String
    var parentId: String?
}

struct Favorite: Codable, Equatable {
    var id: String
    var name: String
    var uri: String
    var user: String
    var readOnly: Bool
    var production: Bool = false
    var folderId: String?
    var color: String?
    var ssh: SSHTunnel?
    var hasPassword: Bool = false
    var connectTimeout: Double?
    var serverSelectionTimeout: Double?
    var socketTimeout: Double?
    var caFile: String?
    var caBookmark: Data?

    static func prefersReadOnly(uri: String) -> Bool {
        guard let host = URL(string: uri)?.host?.lowercased() else { return true }
        return host != "localhost" && host != "127.0.0.1" && host != "::1"
    }
}

struct ConnectSecrets {
    var password: String
    var passphrase: String
}

struct ConnectionStoreError: LocalizedError {
    let status: OSStatus
    var errorDescription: String? { String(localized: "Trousseau refusé (\(status))") }
}

extension Favorite {
    private enum ExtraKeys: String, CodingKey {
        case id, name, uri, user, readOnly, production, folderId, color, ssh, hasPassword
        case connectTimeout, serverSelectionTimeout, socketTimeout, caFile, caBookmark
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: ExtraKeys.self)
        id = try container.decode(String.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        uri = try container.decode(String.self, forKey: .uri)
        user = try container.decodeIfPresent(String.self, forKey: .user) ?? ""
        readOnly = try container.decodeIfPresent(Bool.self, forKey: .readOnly) ?? false
        production = try container.decodeIfPresent(Bool.self, forKey: .production) ?? false
        folderId = try container.decodeIfPresent(String.self, forKey: .folderId)
        color = try container.decodeIfPresent(String.self, forKey: .color)
        ssh = try container.decodeIfPresent(SSHTunnel.self, forKey: .ssh)
        hasPassword = try container.decodeIfPresent(Bool.self, forKey: .hasPassword) ?? false
        connectTimeout = try container.decodeIfPresent(Double.self, forKey: .connectTimeout)
        serverSelectionTimeout = try container.decodeIfPresent(Double.self, forKey: .serverSelectionTimeout)
        socketTimeout = try container.decodeIfPresent(Double.self, forKey: .socketTimeout)
        caFile = try container.decodeIfPresent(String.self, forKey: .caFile)
        caBookmark = try container.decodeIfPresent(Data.self, forKey: .caBookmark)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: ExtraKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(uri, forKey: .uri)
        try container.encode(user, forKey: .user)
        try container.encode(readOnly, forKey: .readOnly)
        try container.encode(production, forKey: .production)
        try container.encodeIfPresent(folderId, forKey: .folderId)
        try container.encodeIfPresent(color, forKey: .color)
        try container.encodeIfPresent(ssh, forKey: .ssh)
        try container.encode(hasPassword, forKey: .hasPassword)
        try container.encodeIfPresent(connectTimeout, forKey: .connectTimeout)
        try container.encodeIfPresent(serverSelectionTimeout, forKey: .serverSelectionTimeout)
        try container.encodeIfPresent(socketTimeout, forKey: .socketTimeout)
        try container.encodeIfPresent(caFile, forKey: .caFile)
        try container.encodeIfPresent(caBookmark, forKey: .caBookmark)
    }
}

final class ConnectionStore {
    private let directory: URL
    private var file = FavoriteFile(lastId: nil, folders: [], favorites: [])
    private var memory: [String: String] = [:]

    init(directory: URL? = nil) {
        self.directory = directory ?? Self.defaultDirectory()
        if let loaded = Self.load(from: self.directory) {
            file = loaded
        }
    }

    var favorites: [Favorite] { file.favorites }
    var folders: [FavoriteFolder] { file.folders }

    func lastFavorite() -> Favorite? {
        guard let id = file.lastId else { return nil }
        return file.favorites.first { $0.id == id }
    }

    func contains(_ id: String) -> Bool {
        file.favorites.contains { $0.id == id }
    }

    func upsert(_ favorite: Favorite, makeLast: Bool = true) throws {
        if let index = file.favorites.firstIndex(where: { $0.id == favorite.id }) {
            file.favorites[index] = favorite
        } else {
            file.favorites.append(favorite)
        }
        if makeLast { file.lastId = favorite.id }
        try persist()
        deleteLegacySshPassword(favorite.id)
    }

    /// Called on each successful connection: the favorite becomes the last one and moves to the top of the recent ones.
    func markLast(_ id: String) throws {
        guard contains(id) else { return }
        file.lastId = id
        file.recentIds.removeAll { $0 == id }
        file.recentIds.insert(id, at: 0)
        file.recentIds = Array(file.recentIds.prefix(Self.recentLimit))
        try persist()
    }

    static let recentLimit = 10

    /// The favorites last connected to, most recent first. A file from before the list starts from `lastId`.
    func recentFavorites() -> [Favorite] {
        let ids = file.recentIds.isEmpty ? [file.lastId].compactMap { $0 } : file.recentIds
        return ids.compactMap { id in file.favorites.first { $0.id == id } }
    }

    func delete(_ id: String) throws {
        file.favorites.removeAll { $0.id == id }
        if file.lastId == id { file.lastId = nil }
        file.recentIds.removeAll { $0 == id }
        try persist()
        for kind in [SecretKind.password, .passphrase] {
            try setSecret(id, kind: kind, value: nil)
        }
        deleteLegacySshPassword(id)
    }

    /// 0.3.1 could keep an SSH key passphrase in the keychain: the passphrase is now asked each time, and the item an
    /// earlier build stored is removed, once per connection.
    func forgetStoredPassphrase(_ id: String) {
        let key = "forgotPassphrase.\(id)"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        try? setSecret(id, kind: .passphrase, value: nil)
        UserDefaults.standard.set(true, forKey: key)
    }

    /// SSH password authentication was removed: drop the item an older version stored.
    private func deleteLegacySshPassword(_ id: String) {
        SecItemDelete(itemQuery(account: "\(id).sshPassword", modern: false) as CFDictionary)
    }

    @discardableResult
    func addFolder(name: String, parentId: String?) throws -> FavoriteFolder {
        let folder = FavoriteFolder(id: UUID().uuidString, name: name, parentId: parentId)
        file.folders.append(folder)
        try persist()
        return folder
    }

    func renameFolder(_ id: String, name: String) throws {
        guard let index = file.folders.firstIndex(where: { $0.id == id }) else { return }
        file.folders[index].name = name
        try persist()
    }

    func deleteFolder(_ id: String) throws {
        let parent = file.folders.first { $0.id == id }?.parentId
        for index in file.folders.indices where file.folders[index].parentId == id {
            file.folders[index].parentId = parent
        }
        for index in file.favorites.indices where file.favorites[index].folderId == id {
            file.favorites[index].folderId = parent
        }
        file.folders.removeAll { $0.id == id }
        try persist()
    }

    func importConnections(_ items: [ImportedConnection]) throws -> Int {
        var byPath: [String: String] = [:]
        for folder in file.folders {
            byPath[folderPath(folder.id)] = folder.id
        }
        for item in items {
            var parent: String?
            var built = ""
            for name in item.folderPath {
                built = built.isEmpty ? name : built + "\u{1e}" + name
                if let existing = byPath[built] {
                    parent = existing
                    continue
                }
                let folder = try addFolder(name: name, parentId: parent)
                byPath[built] = folder.id
                parent = folder.id
            }
            var favorite = file.favorites.first { $0.name == item.name && $0.folderId == parent }
                ?? Favorite(
                    id: UUID().uuidString,
                    name: item.name,
                    uri: item.uri,
                    user: item.user,
                    readOnly: item.readOnly
                )
            favorite.name = item.name
            favorite.uri = item.uri
            favorite.user = item.user
            favorite.readOnly = item.readOnly
            // Marked production when named so; one already marked by hand stays marked.
            favorite.production = favorite.production || item.looksLikeProduction
            favorite.folderId = parent
            favorite.color = item.color
            let chosenKey = favorite.ssh?.identityBookmark == nil ? nil : favorite.ssh
            favorite.ssh = item.ssh
            if let chosenKey, favorite.ssh != nil {
                favorite.ssh?.identityFile = chosenKey.identityFile
                favorite.ssh?.identityBookmark = chosenKey.identityBookmark
            }
            try upsert(favorite, makeLast: false)
            if !item.password.isEmpty {
                try setSecret(favorite.id, kind: .password, value: item.password)
            }
        }
        return items.count
    }

    private func folderPath(_ id: String) -> String {
        var names: [String] = []
        var current: String? = id
        var guardCount = 0
        while let folderId = current, guardCount < 20, let folder = file.folders.first(where: { $0.id == folderId }) {
            names.insert(folder.name, at: 0)
            current = folder.parentId
            guardCount += 1
        }
        return names.joined(separator: "\u{1e}")
    }

    func secret(_ id: String, kind: SecretKind) -> String? {
        let key = account(id, kind)
        if let cached = memory[key] { return cached }
        guard let text = readItem(itemQuery(account: key, modern: Self.modernKeychain)) ?? migratedLegacyItem(account: key) else {
            return nil
        }
        memory[key] = text
        if markPresent(id, kind) { try? persist() }
        return text
    }

    func setSecret(_ id: String, kind: SecretKind, value: String?) throws {
        let query = itemQuery(account: account(id, kind), modern: Self.modernKeychain)
        SecItemDelete(query as CFDictionary)
        if Self.modernKeychain { SecItemDelete(itemQuery(account: account(id, kind), modern: false) as CFDictionary) }
        let key = account(id, kind)
        guard let value, !value.isEmpty else {
            memory.removeValue(forKey: key)
            if markPresent(id, kind, present: false) { try? persist() }
            return
        }
        memory[key] = value
        var add = query
        add[kSecValueData as String] = Data(value.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlocked
        let status = SecItemAdd(add as CFDictionary, nil)
        guard status == errSecSuccess else { throw ConnectionStoreError(status: status) }
        if markPresent(id, kind, present: true) { try? persist() }
    }

    private func markPresent(_ id: String, _ kind: SecretKind, present: Bool = true) -> Bool {
        guard let index = file.favorites.firstIndex(where: { $0.id == id }) else { return false }
        switch kind {
        case .password:
            guard file.favorites[index].hasPassword != present else { return false }
            file.favorites[index].hasPassword = present
        case .passphrase:
            return false
        }
        return true
    }

    private func account(_ id: String, _ kind: SecretKind) -> String {
        "\(id).\(kind.rawValue)"
    }

    /// The data protection keychain (the one of App Store apps): items belong to the app's identifier, so no
    /// « Autoriser l’accès au trousseau » question, whatever build reads them. It needs the application identifier a
    /// provisioning profile gives (App Store, TestFlight); a build signed without one keeps the legacy keychain.
    static let modernKeychain: Bool = {
        // A real write, removed at once: a read of a missing item says « not found » even without the entitlement.
        let probe: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "app.lucarne.probe",
            kSecAttrAccount as String: "probe",
            kSecUseDataProtectionKeychain as String: true,
        ]
        var add = probe
        add[kSecValueData as String] = Data("probe".utf8)
        let status = SecItemAdd(add as CFDictionary, nil)
        SecItemDelete(probe as CFDictionary)
        return status == errSecSuccess || status == errSecDuplicateItem
    }()

    private func itemQuery(account: String, modern: Bool = ConnectionStore.modernKeychain) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "app.lucarne",
            kSecAttrAccount as String: account,
        ]
        if modern { query[kSecUseDataProtectionKeychain as String] = true }
        return query
    }

    /// A secret saved by an earlier version in the legacy keychain: read once (macOS may ask one last time), moved to
    /// the data protection keychain, and removed from the old one.
    private func migratedLegacyItem(account: String) -> String? {
        guard Self.modernKeychain, let text = readItem(itemQuery(account: account, modern: false)) else { return nil }
        var add = itemQuery(account: account, modern: true)
        add[kSecValueData as String] = Data(text.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlocked
        if SecItemAdd(add as CFDictionary, nil) == errSecSuccess {
            SecItemDelete(itemQuery(account: account, modern: false) as CFDictionary)
        }
        return text
    }

    private func readItem(_ query: [String: Any]) -> String? {
        var copy = query
        copy[kSecReturnData as String] = true
        copy[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(copy as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private func persist() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(file)
        try data.write(to: directory.appendingPathComponent("favorites.json"), options: .atomic)
    }

    private static func load(from directory: URL) -> FavoriteFile? {
        let url = directory.appendingPathComponent("favorites.json")
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(FavoriteFile.self, from: data)
    }

    static func defaultDirectory() -> URL {
        let base = (try? FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )) ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return base.appendingPathComponent("Lucarne", isDirectory: true)
    }
}

private struct FavoriteFile: Codable {
    var lastId: String?
    var recentIds: [String] = []
    var folders: [FavoriteFolder]
    var favorites: [Favorite]

    private enum CodingKeys: String, CodingKey {
        case lastId, recentIds, folders, favorites
    }

    init(lastId: String?, folders: [FavoriteFolder], favorites: [Favorite]) {
        self.lastId = lastId
        self.folders = folders
        self.favorites = favorites
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        lastId = try container.decodeIfPresent(String.self, forKey: .lastId)
        recentIds = try container.decodeIfPresent([String].self, forKey: .recentIds) ?? []
        folders = try container.decodeIfPresent([FavoriteFolder].self, forKey: .folders) ?? []
        favorites = try container.decodeIfPresent([Favorite].self, forKey: .favorites) ?? []
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(lastId, forKey: .lastId)
        try container.encode(recentIds, forKey: .recentIds)
        try container.encode(folders, forKey: .folders)
        try container.encode(favorites, forKey: .favorites)
    }
}
