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

    func upsert(_ favorite: Favorite) throws {
        if let index = file.favorites.firstIndex(where: { $0.id == favorite.id }) {
            file.favorites[index] = favorite
        } else {
            file.favorites.append(favorite)
        }
        file.lastId = favorite.id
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

    func secret(_ id: String, kind: SecretKind) -> String? {
        let query = itemQuery(account: account(id, kind))
        var copy = query
        copy[kSecReturnData as String] = true
        copy[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(copy as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func setSecret(_ id: String, kind: SecretKind, value: String?) throws {
        let query = itemQuery(account: account(id, kind))
        SecItemDelete(query as CFDictionary)
        guard let value, !value.isEmpty else { return }
        var add = query
        add[kSecValueData as String] = Data(value.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlocked
        let status = SecItemAdd(add as CFDictionary, nil)
        guard status == errSecSuccess else { throw ConnectionStoreError(status: status) }
    }

    private func account(_ id: String, _ kind: SecretKind) -> String {
        "\(id).\(kind.rawValue)"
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
