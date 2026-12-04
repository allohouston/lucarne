import BSON
import MongoClient
import MongoKitten
import XCTest
@testable import Engine

/// The engine against a real server: what it writes, finds and copies stays exactly what the user has.
final class DataFidelityServerTests: XCTestCase {
    // MARK: - An `_id` that is a subdocument

    func testSubdocumentIdWithUnsortedKeysIsFound() async throws {
        try await withServer { engine, direct, uri in
            let c = direct["db"]["c"]
            _ = try await c.insertMany([
                ["_id": ["b": Int32(1), "a": Int32(2)] as Document, "v": Int32(1)],
                ["_id": ["b": Int32(1), "a": Int32(2), "c": Int32(3)] as Document, "v": Int32(1)],
                ["_id": ["z": ["y": Int32(1), "x": Int32(2)] as Document, "a": "k"] as Document, "v": Int32(1)],
                ["_id": Int32(9), "v": Int32(1)],
            ])
            let base: [String: Any] = ["connection": "c", "database": "db", "collection": "c"]
            // As the app sends it: a dictionary, keys sorted by the conversion.
            let compound: [String: Any] = ["b": 1, "a": 2]
            let nested: [String: Any] = ["z": ["y": 1, "x": 2], "a": "k"]

            let updated = try await call(engine, "documents.update", base.merging(["id": compound, "set": ["v": 2]]) { $1 }) as? [String: Any]
            XCTAssertEqual(updated?["matchedCount"] as? Int, 1)
            let stored = try await c.findOne(["_id": ["b": Int32(1), "a": Int32(2)] as Document])
            XCTAssertEqual(stored?["v"] as? Int32, 2)
            let wider = try await c.findOne(["_id": ["b": Int32(1), "a": Int32(2), "c": Int32(3)] as Document])
            XCTAssertEqual(wider?["v"] as? Int32, 1, "a wider _id is another document")

            let canonical = try await call(engine, "documents.canonical", base.merging(["ids": [compound, nested, 9]]) { $1 }) as? [String: Any]
            XCTAssertEqual(canonical?["count"] as? Int, 3)

            let export = try await exportAll(engine, base.merging(["filter": ["_id": ["$in": [compound, nested]]], "format": "jsonl"]) { $1 }) { _ in }
            XCTAssertEqual(export["exported"] as? Int, 2)

            let replaced = try await call(engine, "documents.replace", base.merging(["id": nested, "document": ["v": 5]]) { $1 }) as? [String: Any]
            XCTAssertEqual(replaced?["matchedCount"] as? Int, 1)

            let deleted = try await call(engine, "documents.deleteMany", base.merging(["filter": ["_id": ["$in": [compound, 9]]]]) { $1 }) as? [String: Any]
            XCTAssertEqual(deleted?["deletedCount"] as? Int, 2)
            let one = try await call(engine, "documents.delete", base.merging(["id": nested]) { $1 }) as? [String: Any]
            XCTAssertEqual(one?["deletedCount"] as? Int, 1)
            let left = try await c.count()
            XCTAssertEqual(left, 1)
            _ = uri
        }
    }

    // MARK: - Inserts under 16 MB

    func testLargeBatchesAreSplitUnder16MB() async throws {
        try await withServer { engine, direct, uri in
            // 500 documents of 40 kB: 20 MB in one import batch.
            let filler = String(repeating: "x", count: 40_000)
            let documents: [Document] = (0 ..< 500).map { ["_id": Int32($0), "s": filler] }
            let imported = try await call(engine, "documents.import", [
                "connection": "c", "database": "db", "collection": "big", "mode": "skip",
                "bson": documents.map { $0.makeData().base64EncodedString() },
            ]) as? [String: Any]
            XCTAssertEqual(imported?["inserted"] as? Int, 500)
            let count = try await direct["db"]["big"].count()
            XCTAssertEqual(count, 500)

            // A 7 MB and a 10 MB document: together over 16 MB, each alone under.
            _ = try await direct["db"]["huge"].insert(["_id": Int32(1), "s": String(repeating: "a", count: 7_000_000)])
            _ = try await direct["db"]["huge"].insert(["_id": Int32(2), "s": String(repeating: "b", count: 10_000_000)])
            _ = try await call(engine, "connections.connect", ["connection": "t", "uri": uri])
            let copied = try await copy(engine, [
                "connection": "c", "database": "db", "collection": "huge",
                "targetConnection": "t", "targetDatabase": "db", "targetCollection": "huge2", "mode": "skip",
            ])
            XCTAssertEqual(copied["inserted"] as? Int, 2)
            let copies = try await direct["db"]["huge2"].count()
            XCTAssertEqual(copies, 2)
        }
    }

    // MARK: - Indexes

    func testIndexModifyKeepsItsNameAndRollsBack() async throws {
        try await withServer { engine, direct, _ in
            let c = direct["db"]["c"]
            _ = try await c.insertMany([["_id": Int32(1), "k": Int32(1)], ["_id": Int32(2), "k": Int32(1)]])
            _ = try await c.createIndex(named: "by_k", keys: ["k": Int32(1)])
            let base: [String: Any] = ["connection": "c", "database": "db", "collection": "c", "name": "by_k"]

            // Unique on duplicated values: refused, and the index is still there as it was.
            do {
                _ = try await call(engine, "indexes.modify", base.merging(["keys": [["k", 1]], "unique": true]) { $1 })
                XCTFail("a unique index on duplicates must fail")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("l’index d’origine a été rétabli"), error.localizedDescription)
                XCTAssertTrue(error.localizedDescription.lowercased().contains("duplicate"), error.localizedDescription)
            }
            var indexes = try await listIndexes(direct)
            XCTAssertNotNil(indexes["by_k"])
            XCTAssertNil(indexes["by_k"]?["unique"])

            // Other keys, same name: the name stays, no `_new`.
            let replaced = try await call(engine, "indexes.modify", base.merging(["keys": [["k", -1]]]) { $1 }) as? [String: Any]
            XCTAssertEqual(replaced?["name"] as? String, "by_k")
            indexes = try await listIndexes(direct)
            XCTAssertEqual(Set(indexes.keys), ["_id_", "by_k"])
            XCTAssertEqual((indexes["by_k"]?["key"] as? Document)?["k"] as? Int32, -1)

            // A TTL index on { d: 1.0 }: changing its TTL is a collMod, the keys being the same numbers.
            _ = try await command(direct, "db", [
                "createIndexes": "c",
                "indexes": [["key": ["d": 1.0] as Document, "name": "ttl", "expireAfterSeconds": Int32(100)] as Document] as Document,
            ])
            let ttl = try await call(engine, "indexes.modify", [
                "connection": "c", "database": "db", "collection": "c", "name": "ttl",
                "keys": [["d", 1]], "expireAfterSeconds": 200,
            ]) as? [String: Any]
            XCTAssertEqual(ttl?["mode"] as? String, "collMod")
            indexes = try await listIndexes(direct)
            XCTAssertEqual((indexes["ttl"]?["expireAfterSeconds"]).flatMap { ($0 as? Int32).map(Int.init) ?? ($0 as? Int) }, 200)
        }
    }

    // MARK: - Copy

    func testCopyCreatesTheTargetWithTheSourceOptions() async throws {
        try await withServer { engine, direct, uri in
            _ = try await command(direct, "db", [
                "create": "capped", "capped": true, "size": Int32(1_000_000), "max": Int32(100),
                "validator": ["n": ["$exists": true] as Document] as Document, "validationAction": "error",
            ])
            _ = try await direct["db"]["capped"].insertMany((0 ..< 10).map { ["_id": Int32($0), "n": Int32($0)] })
            _ = try await call(engine, "connections.connect", ["connection": "t", "uri": uri])
            let copied = try await copy(engine, [
                "connection": "c", "database": "db", "collection": "capped",
                "targetConnection": "t", "targetDatabase": "other", "targetCollection": "capped", "mode": "skip",
            ])
            XCTAssertEqual(copied["inserted"] as? Int, 10)
            let listed = try await command(direct, "other", ["listCollections": 1, "filter": ["name": "capped"] as Document])
            let info = try XCTUnwrap(((listed["cursor"] as? Document)?["firstBatch"] as? Document)?.values.first as? Document)
            let options = try XCTUnwrap(info["options"] as? Document)
            XCTAssertEqual(options["capped"] as? Bool, true)
            XCTAssertNotNil(options["validator"])
            XCTAssertEqual(options["validationAction"] as? String, "error")
        }
    }

    // MARK: - Skip mode and numeric `_id`s

    func testSkipModeTakesAnInt32AndAnInt64IdForTheSame() async throws {
        try await withServer { engine, direct, uri in
            _ = try await direct["db"]["c"].insert(["_id": 1, "v": "kept"])  // Int64
            let pasted = try await call(engine, "documents.paste", [
                "connection": "c", "database": "db", "collection": "c", "mode": "skip",
                "text": "[{ _id: 1, v: \"new\" }, { _id: 2.0, v: \"new\" }]",
            ]) as? [String: Any]
            XCTAssertEqual(pasted?["inserted"] as? Int, 1)
            XCTAssertEqual(pasted?["skipped"] as? Int, 1)
            let kept = try await direct["db"]["c"].findOne(["_id": 1])
            XCTAssertEqual(kept?["v"] as? String, "kept")

            _ = try await direct["db"]["source"].insertMany([["_id": Int32(1)], ["_id": 3.0]])
            _ = try await call(engine, "connections.connect", ["connection": "t", "uri": uri])
            let copied = try await copy(engine, [
                "connection": "c", "database": "db", "collection": "source",
                "targetConnection": "t", "targetDatabase": "db", "targetCollection": "c", "mode": "skip",
            ])
            XCTAssertEqual(copied["skipped"] as? Int, 1)
            XCTAssertEqual(copied["inserted"] as? Int, 1)
        }
    }

    // MARK: - Numeric types kept on a cell edit

    func testUpdateKeepsTheNumericTypeOfTheField() async throws {
        try await withServer { engine, direct, _ in
            let c = direct["db"]["c"]
            _ = try await c.insert([
                "_id": Int32(1), "long": 5, "double": 3.0, "int": Int32(1),
                "decimal": try EJSON.document(from: ["v": ["$numberDecimal": "1.5"]])["v"]!,
                "sub": ["long": 7] as Document,
            ])
            _ = try await call(engine, "documents.update", [
                "connection": "c", "database": "db", "collection": "c", "id": 1, "keepNumericTypes": true,
                "set": ["long": 6, "double": 4, "int": 2, "decimal": 2, "sub.long": 8, "added": 9],
            ])
            let found = try await c.findOne(["_id": Int32(1)])
            let stored = try XCTUnwrap(found)
            XCTAssertEqual(stored["long"] as? Int, 6)
            XCTAssertEqual(stored["double"] as? Double, 4.0)
            XCTAssertEqual(stored["int"] as? Int32, 2)
            XCTAssertTrue(stored["decimal"] is Decimal128)
            XCTAssertEqual((stored["sub"] as? Document)?["long"] as? Int, 8)
            XCTAssertEqual(stored["added"] as? Int32, 9)
            // A value the type cannot hold stays as given.
            _ = try await call(engine, "documents.update", [
                "connection": "c", "database": "db", "collection": "c", "id": 1, "keepNumericTypes": true,
                "set": ["int": 2.5],
            ])
            let after = try await c.findOne(["_id": Int32(1)])
            XCTAssertEqual(after?["int"] as? Double, 2.5)
        }
    }

    // MARK: - Shell text round trip

    func testShellTextRoundTripsTypesAndOrder() async throws {
        try await withServer { engine, direct, _ in
            let c = direct["db"]["c"]
            let id = ObjectId()
            let original: Document = [
                "_id": id,
                "long": 5,
                "double": 3.0,
                "int": Int32(7),
                "nested": ["z": Int32(1), "a": ["q": Int.max, "b": -0.5] as Document] as Document,
                "decimal": try EJSON.document(from: ["v": ["$numberDecimal": "12.340"]])["v"]!,
                "date": Date(timeIntervalSince1970: 1_700_000_000.123),
                "ref": ObjectId(),
                "array": [Int32(1), "two", 3.5, ["k": true] as Document, [] as Document] as Document,
                "empty": Document(),
                "none": Null(),
                "regex": RegularExpression(pattern: "a/b", options: "i"),
                "simple": RegularExpression(pattern: "^x", options: "im"),
                "uuid": try EJSON.document(from: ["v": ["$uuid": "1c3b0b1e-6c2a-4f4e-9b1a-2f0f8d7c6b5a"]])["v"]!,
                "bin": try EJSON.document(from: ["v": ["$binary": ["base64": "AAEC", "subType": "80"]]])["v"]!,
                "ts": Timestamp(increment: 4, timestamp: 1_700_000_000),
                "min": MinKey(),
                "max": MaxKey(),
                "text": "line\nbreak \"quoted\" \u{2028}",
                "inf": Double.infinity,
                "big": 1e300,
                "a.b": "dotted key",
            ]
            _ = try await c.insert(original)
            let base: [String: Any] = ["connection": "c", "database": "db", "collection": "c", "id": ["$oid": id.hexString]]
            let shown = try await call(engine, "documents.shellText", base) as? [String: Any]
            let text = try XCTUnwrap(shown?["text"] as? String)
            XCTAssertTrue(text.hasPrefix("{\n  _id: ObjectId(\"\(id.hexString)\"),\n  long: NumberLong(\"5\"),\n  double: 3.0,\n  int: 7,\n  nested: {\n    z: 1,"), text)
            XCTAssertTrue(text.contains("NumberDecimal(\"12.340\")"), text)
            XCTAssertTrue(text.contains("ISODate(\"2023-11-14T22:13:20.123Z\")"), text)
            XCTAssertTrue(text.contains("Timestamp(1700000000, 4)"), text)

            let replaced = try await call(engine, "documents.replace", base.merging(["text": text]) { $1 }) as? [String: Any]
            XCTAssertEqual(replaced?["matchedCount"] as? Int, 1)
            let found = try await c.findOne(["_id": id])
            let stored = try XCTUnwrap(found)
            XCTAssertEqual(stored.makeData(), original.makeData(), EJSON.text(from: stored, canonical: true))

            // Without its `_id`, inserted as a new document: an ObjectId comes first, the rest as written.
            let copyReply = try await call(engine, "documents.shellText", base.merging(["omitId": true]) { $1 }) as? [String: Any]
            let copyText = copyReply?["text"] as? String
            XCTAssertFalse(copyText?.contains("_id") ?? true)
            let inserted = try await call(engine, "documents.insert", [
                "connection": "c", "database": "db", "collection": "c", "text": copyText ?? "",
            ]) as? [String: Any]
            let newId = try XCTUnwrap((inserted?["insertedId"] as? [String: Any])?["$oid"] as? String)
            let foundCopy = try await c.findOne(["_id": ObjectId(newId)!])
            let duplicate = try XCTUnwrap(foundCopy)
            XCTAssertEqual(duplicate.keys, original.keys)
            var withoutId = duplicate
            withoutId["_id"] = nil
            var originalWithoutId = original
            originalWithoutId["_id"] = nil
            XCTAssertEqual(withoutId.makeData(), originalWithoutId.makeData())

            // Text the parser cannot read: said so, nothing written.
            do {
                _ = try await call(engine, "documents.replace", base.merging(["text": "{ a: "]) { $1 })
                XCTFail("unreadable text must be refused")
            } catch {
                XCTAssertTrue(error.localizedDescription.hasPrefix("document illisible"), error.localizedDescription)
            }
        }
    }

    // MARK: - Explain

    func testExplainAppliesSkip() async throws {
        try await withServer { engine, direct, _ in
            _ = try await direct["db"]["c"].insertMany((0 ..< 10).map { ["_id": Int32($0)] })
            let reply = try await call(engine, "explain.find", [
                "connection": "c", "database": "db", "collection": "c", "filter": [:] as [String: Any], "skip": 3,
            ]) as? [String: Any]
            let explain = try XCTUnwrap(reply?["explain"] as? [String: Any])
            XCTAssertEqual((explain["executionStats"] as? [String: Any])?["nReturned"] as? Int, 7)
        }
    }

    // MARK: - Helpers

    private func withServer(_ body: (SwiftEngine, MongoCluster, String) async throws -> Void) async throws {
        let mongod = try await TemporaryMongod.start()
        var failure: Error?
        do {
            let uri = "mongodb://127.0.0.1:\(mongod.port)"
            let direct = try await MongoCluster(connectingTo: ConnectionSettings(uri))
            let engine = SwiftEngine(journalURL: mongod.directory.appendingPathComponent("journal.sqlite"))
            _ = try await call(engine, "connections.connect", ["connection": "c", "uri": uri])
            do {
                try await body(engine, direct, uri)
            } catch {
                failure = error
            }
            await direct.disconnect()
        } catch {
            failure = error
        }
        mongod.stop()
        if let failure { throw failure }
    }

    private func command(_ direct: MongoCluster, _ database: String, _ command: Document) async throws -> Document {
        let connection = try await direct.next(for: .writable)
        let reply = try await connection.execute(command, namespace: direct[database].commandNamespace).getDocument()
        guard (reply["ok"] as? Double) == 1 || (reply["ok"] as? Int32) == 1 else {
            throw SwiftEngineError.failure(reply["errmsg"] as? String ?? "command failed")
        }
        return reply
    }

    private func listIndexes(_ direct: MongoCluster) async throws -> [String: Document] {
        let reply = try await command(direct, "db", ["listIndexes": "c"])
        let batch = ((reply["cursor"] as? Document)?["firstBatch"] as? Document)?.values.compactMap { $0 as? Document } ?? []
        return Dictionary(batch.map { ($0["name"] as? String ?? "", $0) }, uniquingKeysWith: { first, _ in first })
    }

    private func copy(_ engine: SwiftEngine, _ params: [String: Any]) async throws -> [String: Any] {
        let result = try await withCheckedThrowingContinuation { continuation in
            engine.copyCollection(params: params, onProgress: { _ in }) { continuation.resume(with: $0) }
        }
        return try XCTUnwrap(result as? [String: Any])
    }

    private func exportAll(_ engine: SwiftEngine, _ params: [String: Any], write: @escaping (Data) throws -> Void) async throws -> [String: Any] {
        try await withCheckedThrowingContinuation { continuation in
            engine.export(params: params, write: write, onProgress: { _ in }) { result in
                continuation.resume(with: result.map { $0 as? [String: Any] ?? [:] })
            }
        }
    }

    private func call(_ engine: SwiftEngine, _ method: String, _ params: [String: Any]) async throws -> Any {
        try await withCheckedThrowingContinuation { continuation in
            engine.request(method: method, params: params) { continuation.resume(with: $0) }
        }
    }
}
