import Foundation
import Security

enum SecretKind: String {
    case password
    case passphrase
    case sshPassword
}

struct SSHTunnel: Codable, Equatable {
    var host: String
    var user: String
    var mongoHost: String
    var mongoPort: Int
    var identityFile: String? = nil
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
    var folderId: String?
    var color: String?
    var ssh: SSHTunnel?

    static func prefersReadOnly(uri: String) -> Bool {
        guard let host = URL(string: uri)?.host?.lowercased() else { return true }
        return host != "localhost" && host != "127.0.0.1" && host != "::1"
    }
}

struct ConnectSecrets {
    var password: String
    var passphrase: String
    var sshPassword: String
}

struct ConnectionStoreError: LocalizedError {
    let status: OSStatus
    var errorDescription: String? { "Trousseau refusé (\(status))" }
}

final class ConnectionStore {
    private let directory: URL
    private var file = FavoriteFile(lastId: nil, folders: [], favorites: [])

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
    }

    func markLast(_ id: String) throws {
        guard contains(id) else { return }
        file.lastId = id
        try persist()
    }

    func delete(_ id: String) throws {
        file.favorites.removeAll { $0.id == id }
        if file.lastId == id { file.lastId = nil }
        try persist()
        for kind in [SecretKind.password, .passphrase, .sshPassword] {
            try setSecret(id, kind: kind, value: nil)
        }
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

    func importConnections(_ items: [Studio3TConnection]) throws -> Int {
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
            favorite.folderId = parent
            favorite.color = item.color
            favorite.ssh = item.ssh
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
        let query = itemQuery(account: account(id, kind))
        var copy = query
        copy[kSecReturnData as String] = true
        copy[kSecReturnRef as String] = true
        copy[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(copy as CFDictionary, &item)
        guard status == errSecSuccess, let found = item as? NSDictionary else { return nil }
        guard let data = found[kSecValueData] as? Data else { return nil }
        if let ref = found[kSecValueRef] {
            widenAccess(ref as CFTypeRef)
        }
        return String(data: data, encoding: .utf8)
    }

    func setSecret(_ id: String, kind: SecretKind, value: String?) throws {
        let query = itemQuery(account: account(id, kind))
        SecItemDelete(query as CFDictionary)
        guard let value, !value.isEmpty else { return }
        var add = query
        add[kSecValueData as String] = Data(value.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlocked
        if let access = unrestrictedAccess() {
            add[kSecAttrAccess as String] = access
        }
        let status = SecItemAdd(add as CFDictionary, nil)
        guard status == errSecSuccess else { throw ConnectionStoreError(status: status) }
    }

    private func account(_ id: String, _ kind: SecretKind) -> String {
        "\(id).\(kind.rawValue)"
    }

    private func unrestrictedAccess() -> SecAccess? {
        var access: SecAccess?
        guard SecAccessCreate("MongoExplorer" as CFString, nil, &access) == errSecSuccess, let access else {
            return nil
        }
        var list: CFArray?
        guard SecAccessCopyACLList(access, &list) == errSecSuccess, let list else { return access }
        let prompt = SecKeychainPromptSelector(rawValue: 0x0020)
        for index in 0..<CFArrayGetCount(list) {
            guard let pointer = CFArrayGetValueAtIndex(list, index) else { continue }
            let acl = Unmanaged<SecACL>.fromOpaque(pointer).takeUnretainedValue()
            SecACLSetContents(acl, nil, "MongoExplorer" as CFString, prompt)
        }
        return access
    }

    private func widenAccess(_ ref: CFTypeRef) {
        guard CFGetTypeID(ref) == SecKeychainItemGetTypeID(), let access = unrestrictedAccess() else { return }
        SecKeychainItemSetAccess(ref as! SecKeychainItem, access)
    }

    private func itemQuery(account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "local.mongoexplorer",
            kSecAttrAccount as String: account,
        ]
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

    private static func defaultDirectory() -> URL {
        let base = (try? FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )) ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return base.appendingPathComponent("MongoExplorer", isDirectory: true)
    }
}

private struct FavoriteFile: Codable {
    var lastId: String?
    var folders: [FavoriteFolder]
    var favorites: [Favorite]

    private enum CodingKeys: String, CodingKey {
        case lastId, folders, favorites
    }

    init(lastId: String?, folders: [FavoriteFolder], favorites: [Favorite]) {
        self.lastId = lastId
        self.folders = folders
        self.favorites = favorites
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        lastId = try container.decodeIfPresent(String.self, forKey: .lastId)
        folders = try container.decodeIfPresent([FavoriteFolder].self, forKey: .folders) ?? []
        favorites = try container.decodeIfPresent([Favorite].self, forKey: .favorites) ?? []
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(lastId, forKey: .lastId)
        try container.encode(folders, forKey: .folders)
        try container.encode(favorites, forKey: .favorites)
    }
}
