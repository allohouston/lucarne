import BSON
import MongoClient
import MongoKitten
import XCTest
@testable import Engine

final class CopyCollectionTests: XCTestCase {
    func testCopyCollectionOnTemporaryMongod() async throws {
        let mongod = try await TemporaryMongod.start()
        var failure: Error?
        do {
            try await copyCollection(mongod: mongod)
        } catch {
            failure = error
        }
        mongod.stop()
        if let failure { throw failure }
    }

    private func copyCollection(mongod: TemporaryMongod) async throws {
        let uri = "mongodb://127.0.0.1:\(mongod.port)"
        let direct = try await MongoCluster(connectingTo: ConnectionSettings(uri))
        defer { Task { await direct.disconnect() } }
        // Small documents and some of 300 kB: the batches close on their size as well as on their count.
        let big = String(repeating: "x", count: 300_000)
        let originals: [Document] = (0..<2_600).map { index in
            index % 100 == 0 ? ["_id": index, "n": Int32(index), "blob": big] : ["_id": index, "n": Int32(index)]
        }
        _ = try await direct["source"]["c"].insertMany(originals)
        _ = try await direct["source"]["c"].createIndex(named: "by_n", keys: ["n": -1])
        let engine = SwiftEngine(journalURL: mongod.directory.appendingPathComponent("journal.sqlite"))
        _ = try await call(engine, "connections.connect", ["connection": "prod", "uri": uri])
        _ = try await call(engine, "connections.connect", ["connection": "local", "uri": uri])
        let base: [String: Any] = [
            "connection": "prod", "database": "source", "collection": "c",
            "targetConnection": "local", "targetDatabase": "target", "targetCollection": "c",
        ]

        // Into a new collection: every document, with its index.
        var progress: [Int] = []
        let first = try await copy(engine, base.merging(["mode": "skip", "indexes": true]) { $1 }) { progress.append($0) }
        XCTAssertEqual(first["copied"] as? Int, 2_600)
        XCTAssertEqual(first["inserted"] as? Int, 2_600)
        XCTAssertEqual(first["indexes"] as? Int, 1)
        XCTAssertEqual(progress.last, 2_600)
        XCTAssertEqual(progress, progress.sorted())
        let count = try await direct["target"]["c"].count()
        XCTAssertEqual(count, 2_600)
        let blob = try await direct["target"]["c"].findOne(["_id": 300])
        XCTAssertEqual((blob?["blob"] as? String)?.count, 300_000)
        let indexes = try await direct["target"]["c"].listIndexes().drain().map(\.name)
        XCTAssertTrue(indexes.contains("by_n"), "\(indexes)")

        // Again, keeping the target: nothing written, a changed document left alone.
        _ = try await direct["target"]["c"].updateOne(where: ["_id": 7], to: ["$set": ["n": Int32(-1)]])
        let again = try await copy(engine, base.merging(["mode": "skip"]) { $1 })
        XCTAssertEqual(again["inserted"] as? Int, 0)
        XCTAssertEqual(again["skipped"] as? Int, 2_600)
        let kept = try await direct["target"]["c"].findOne(["_id": 7])
        XCTAssertEqual(kept?["n"] as? Int32, -1)

        // Replacing, unjournaled: the source's version comes back, nothing in the journal.
        _ = try await direct["target"]["c"].deleteOne(where: ["_id": 8])
        let unjournaled = try await copy(engine, base.merging(["mode": "replace", "journal": false]) { $1 })
        XCTAssertEqual(unjournaled["inserted"] as? Int, 1)
        XCTAssertEqual(unjournaled["replaced"] as? Int, 2_599)
        let restored = try await direct["target"]["c"].findOne(["_id": 7])
        XCTAssertEqual(restored?["n"] as? Int32, 7)
        let none = try await call(engine, "journal.operations", ["connection": "local"]) as? [String: Any]
        XCTAssertEqual((none?["operations"] as? [[String: Any]])?.count, 0)

        // Replacing, journaled (production), more documents than the journal's cap: refused until overridden.
        engine.journalLimit = 1_000
        do {
            _ = try await copy(engine, base.merging(["mode": "replace", "journal": true]) { $1 })
            XCTFail("a journaled copy over the cap must ask first")
        } catch let SwiftEngineError.overJournalLimit(count, limit) {
            XCTAssertEqual(count, 2_600)
            XCTAssertEqual(limit, 1_000)
        }
        // Accepted: the replaced documents go to the journal first, all in ONE operation of kind « copy ».
        let journaled = try await copy(engine, base.merging(["mode": "replace", "journal": true, "overrideJournalLimit": true]) { $1 })
        XCTAssertEqual(journaled["replaced"] as? Int, 2_600)
        let operations = try await call(engine, "journal.operations", ["connection": "local"]) as? [String: Any]
        let copies = (operations?["operations"] as? [[String: Any]]) ?? []
        XCTAssertEqual(copies.count, 1)
        XCTAssertEqual(copies.first?["kind"] as? String, "copy")
        XCTAssertEqual(copies.first?["documentCount"] as? Int, 2_600)
        XCTAssertEqual(copies.first?["status"] as? String, "applied")
    }

    // MARK: - Benchmark

    /// The speed of a copy on a real collection, only when `LUCARNE_COPY_BENCH` names one:
    /// `LUCARNE_COPY_BENCH=mongodb://127.0.0.1:27999/bench.big swift test --filter CopyCollectionTests/testCopySpeed`.
    /// The copy goes to `<collection>_copy`, dropped first.
    func testCopySpeed() async throws {
        guard let spec = ProcessInfo.processInfo.environment["LUCARNE_COPY_BENCH"],
              let slash = spec.lastIndex(of: "/") else { throw XCTSkip("LUCARNE_COPY_BENCH not set") }
        let uri = String(spec[..<slash])
        let parts = spec[spec.index(after: slash)...].split(separator: ".", maxSplits: 1).map(String.init)
        let (database, collection) = (parts[0], parts[1])
        let direct = try await MongoCluster(connectingTo: ConnectionSettings(uri))
        defer { Task { await direct.disconnect() } }
        try? await direct[database][collection + "_copy"].drop()
        let engine = SwiftEngine(journalURL: FileManager.default.temporaryDirectory.appendingPathComponent("bench-journal.sqlite"))
        _ = try await call(engine, "connections.connect", ["connection": "a", "uri": uri])
        _ = try await call(engine, "connections.connect", ["connection": "b", "uri": uri])
        let started = Date()
        let result = try await copy(engine, [
            "connection": "a", "database": database, "collection": collection,
            "targetConnection": "b", "targetDatabase": database, "targetCollection": collection + "_copy",
            "mode": "skip", "indexes": true,
        ])
        let seconds = Date().timeIntervalSince(started)
        let copied = result["copied"] as? Int ?? 0
        print(String(format: "COPY BENCH %d documents in %.1f s: %.0f documents/s", copied, seconds, Double(copied) / seconds))
        try? await direct[database][collection + "_copy"].drop()
    }

    // MARK: - Helpers

    private func copy(_ engine: SwiftEngine, _ params: [String: Any], onProgress: @escaping (Int) -> Void = { _ in }) async throws -> [String: Any] {
        let lock = NSLock()
        let result = try await withCheckedThrowingContinuation { continuation in
            engine.copyCollection(params: params, onProgress: { read in lock.withLock { onProgress(read) } }) {
                continuation.resume(with: $0)
            }
        }
        return try XCTUnwrap(result as? [String: Any])
    }

    private func call(_ engine: SwiftEngine, _ method: String, _ params: [String: Any]) async throws -> Any {
        try await withCheckedThrowingContinuation { continuation in
            engine.request(method: method, params: params) { continuation.resume(with: $0) }
        }
    }
}
