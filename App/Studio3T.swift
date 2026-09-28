import Foundation

enum Studio3TImportError: LocalizedError {
    case missing
    case encrypted

    var errorDescription: String? {
        switch self {
        case .missing:
            return "Aucun dossier Studio 3T dans ~/.3T/studio-3t."
        case .encrypted:
            return "Studio 3T chiffre ses connexions dans settings.dat. MongoExplorer ne déchiffre pas ce coffre, donc l’arborescence et les mots de passe ne peuvent pas être repris automatiquement."
        }
    }
}

enum Studio3TImport {
    static func check() throws {
        let root = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".3T/studio-3t", isDirectory: true)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: root.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw Studio3TImportError.missing
        }
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else {
            throw Studio3TImportError.missing
        }
        var sawStore = false
        for case let url as URL in enumerator where url.lastPathComponent == "settings.dat" {
            sawStore = true
            let handle = try FileHandle(forReadingFrom: url)
            let magic = try handle.read(upToCount: 2) ?? Data()
            try handle.close()
            if magic != Data("PK".utf8) {
                throw Studio3TImportError.encrypted
            }
        }
        if !sawStore { throw Studio3TImportError.missing }
        throw Studio3TImportError.encrypted
    }
}
