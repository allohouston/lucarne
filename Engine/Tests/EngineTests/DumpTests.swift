import BSON
import XCTest
@testable import Engine

/// A folder written like `mongodump`'s, read back by the real `mongorestore`.
final class DumpTests: XCTestCase {
    func testMongorestoreReloadsTheDumpWithItsIndexes() async throws {
        let restore = ["/opt/homebrew/bin/mongorestore", "/usr/local/bin/mongorestore"].first(where: FileManager.default.isExecutableFile(atPath:))
        guard let restore else { throw XCTSkip("mongorestore not installed") }
        let mongod = try await TemporaryMongod.start()
        var failure: Error?
        do {
            for gzip in [false, true] {
                try await roundTrip(mongod: mongod, restore: restore, gzip: gzip)
            }
        } catch {
            failure = error
        }
        mongod.stop()
        if let failure { throw failure }
    }

    private func roundTrip(mongod: TemporaryMongod, restore: String, gzip: Bool) async throws {
        let engine = SwiftEngine(journalURL: nil)
        _ = try await call(engine, "connections.connect", ["connection": "c", "uri": "mongodb://127.0.0.1:\(mongod.port)"])
        let source: [String: Any] = ["connection": "c", "database": "dump", "collection": "items"]
        for index in 0..<50 {
            _ = try await call(engine, "documents.insert", source.merging(["document": ["_id": index, "code": "c\(index)", "n": ["$numberLong": "\(index)"]]]) { $1 })
        }
        _ = try await call(engine, "indexes.create", source.merging(["keys": [["code", 1]], "unique": true]) { $1 })

        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("lucarne-dump-\(UUID().uuidString.prefix(8))")
        let databaseFolder = folder.appendingPathComponent("dump")
        try FileManager.default.createDirectory(at: databaseFolder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let suffix = gzip ? ".gz" : ""
        let bsonURL = databaseFolder.appendingPathComponent("items.bson" + suffix)
        var plain: FileHandle?
        var zipped: GzipFileWriter?
        if gzip {
            zipped = try GzipFileWriter(url: bsonURL)
        } else {
            FileManager.default.createFile(atPath: bsonURL.path, contents: nil)
            plain = try FileHandle(forWritingTo: bsonURL)
        }
        let exported: Any = try await withCheckedThrowingContinuation { continuation in
            engine.export(
                params: source.merging(["format": "bson"]) { $1 },
                write: { data in
                    if let zipped { try zipped.write(data) } else { try plain?.write(contentsOf: data) }
                },
                onProgress: { _ in },
                completion: { continuation.resume(with: $0) }
            )
        }
        try zipped?.close()
        try plain?.close()
        XCTAssertEqual((exported as? [String: Any])?["exported"] as? Int, 50)
        let metadata = try await call(engine, "export.metadata", source) as? [String: Any]
        let text = try XCTUnwrap(metadata?["text"] as? String)
        let metadataURL = databaseFolder.appendingPathComponent("items.metadata.json" + suffix)
        if gzip {
            let writer = try GzipFileWriter(url: metadataURL)
            try writer.write(Data(text.utf8))
            try writer.close()
        } else {
            try Data(text.utf8).write(to: metadataURL)
        }

        let target = gzip ? "restoredgz" : "restored"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: restore)
        process.arguments = ["--uri", "mongodb://127.0.0.1:\(mongod.port)", "--nsFrom", "dump.*", "--nsTo", "\(target).*", "--quiet"]
            + (gzip ? ["--gzip"] : []) + [folder.path]
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)

        let restored: [String: Any] = ["connection": "c", "database": target, "collection": "items"]
        let count = try await call(engine, "documents.count", restored) as? [String: Any]
        XCTAssertEqual(count?["count"] as? Int, 50)
        let indexes = try await call(engine, "indexes.list", restored) as? [String: Any]
        let names = (indexes?["indexes"] as? [[String: Any]])?.compactMap { $0["name"] as? String } ?? []
        XCTAssertTrue(names.contains("code_1"), "indexes: \(names)")
        let found = try await call(engine, "documents.find", restored.merging(["filter": ["_id": 3]]) { $1 }) as? [String: Any]
        let document = (found?["documents"] as? [[String: Any]])?.first
        XCTAssertEqual(document?["code"] as? String, "c3")
        _ = try await call(engine, "connections.disconnect", ["connection": "c"])
    }

    private func call(_ engine: SwiftEngine, _ method: String, _ params: [String: Any]) async throws -> Any {
        try await withCheckedThrowingContinuation { continuation in
            engine.request(method: method, params: params) { continuation.resume(with: $0) }
        }
    }
}
