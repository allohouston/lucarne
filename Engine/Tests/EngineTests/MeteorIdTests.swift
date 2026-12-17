import BSON
import MongoClient
import MongoKitten
import XCTest
@testable import Engine

final class MeteorIdTests: XCTestCase {
    func testMeteorIdShape() {
        for _ in 0..<200 {
            let id = MeteorId.make()
            XCTAssertEqual(id.count, 17)
            XCTAssertTrue(MeteorId.isValid(id), id)
        }
        XCTAssertTrue(MeteorId.isValid("Xk3fGh7Lm2Np9Qr4T"))
        XCTAssertFalse(MeteorId.isValid("Xk3fGh7Lm2Np9Qr4"), "16 characters")
        XCTAssertFalse(MeteorId.isValid("Xk3fGh7Lm2Np9Qr40"), "0 is not in Meteor's alphabet")
        XCTAssertFalse(MeteorId.isValid("Xk3fGh7Lm2Np9Qr4l"), "l is not in Meteor's alphabet")
        XCTAssertFalse(MeteorId.isValid("Yz8wVu6Ts4Rq2Po9N"), "V is not in Meteor's alphabet")
        XCTAssertFalse(MeteorId.isValid("507f1f77bcf86cd799439011"))
    }

    func testPastedDocumentsTakeTheGivenId() throws {
        let documents = try SwiftEngine.pastedDocuments("[{ a: 1 }, { _id: 7, b: 2 }]", newId: { "fixedFixedFixed22" })
        XCTAssertEqual(documents[0]["_id"] as? String, "fixedFixedFixed22")
        XCTAssertEqual(documents[0].keys, ["_id", "a"])
        XCTAssertEqual(documents[1]["_id"] as? Int32, 7)
        XCTAssertTrue(try SwiftEngine.pastedDocuments("{ a: 1 }")[0]["_id"] is ObjectId)
    }

    func testNewIdsFollowTheCollectionOnTemporaryMongod() async throws {
        let mongod = try await TemporaryMongod.start()
        var failure: Error?
        do {
            try await newIdsFollowTheCollection(mongod: mongod)
        } catch {
            failure = error
        }
        mongod.stop()
        if let failure { throw failure }
    }

    private func newIdsFollowTheCollection(mongod: TemporaryMongod) async throws {
        let uri = "mongodb://127.0.0.1:\(mongod.port)"
        let direct = try await MongoCluster(connectingTo: ConnectionSettings(uri))
        defer { Task { await direct.disconnect() } }
        _ = try await direct["app"]["links"].insertMany([["_id": "Xk3fGh7Lm2Np9Qr4T", "title": "a"], ["_id": "Yz8wWu6Ts4Rq2Pp9N", "title": "b"]])
        _ = try await direct["app"]["plain"].insertMany([["_id": ObjectId(), "title": "a"]])
        let engine = SwiftEngine(journalURL: mongod.directory.appendingPathComponent("journal.sqlite"))
        _ = try await call(engine, "connections.connect", ["connection": "local", "uri": uri])
        func target(_ collection: String) -> [String: Any] { ["connection": "local", "database": "app", "collection": collection] }

        // Insert, as « Insérer » and « Dupliquer » send it.
        let inserted = try await call(engine, "documents.insert", target("links").merging(["text": "{ title: \"c\" }"]) { $1 }) as? [String: Any]
        let insertedId = try XCTUnwrap(inserted?["insertedId"] as? String)
        XCTAssertTrue(MeteorId.isValid(insertedId), insertedId)
        let stored = try await direct["app"]["links"].findOne(["title": "c"])
        XCTAssertEqual(stored?["_id"] as? String, insertedId)

        // Paste and import.
        _ = try await call(engine, "documents.paste", target("links").merging(["text": "[{ title: \"d\" }]", "mode": "skip"]) { $1 })
        _ = try await call(engine, "documents.import", target("links").merging(["text": "[{ title: \"e\" }]", "mode": "skip"]) { $1 })
        for title in ["d", "e"] {
            let document = try await direct["app"]["links"].findOne(["title": title])
            XCTAssertTrue(MeteorId.isValid(document?["_id"] as? String ?? ""), "\(title): \(String(describing: document?["_id"]))")
        }

        // The console asks for its ids.
        let ids = try await call(engine, "documents.newIds", target("links").merging(["count": 3]) { $1 }) as? [String: Any]
        let made = try XCTUnwrap(ids?["ids"] as? [Any])
        XCTAssertEqual(made.count, 3)
        XCTAssertTrue(made.allSatisfy { MeteorId.isValid($0 as? String ?? "") }, "\(made)")

        // Elsewhere, MongoDB's default: an ObjectId.
        for collection in ["plain", "empty"] {
            let other = try await call(engine, "documents.insert", target(collection).merging(["text": "{ title: \"x\" }"]) { $1 }) as? [String: Any]
            let id = other?["insertedId"] as? [String: Any]
            XCTAssertNotNil(id?["$oid"], "\(collection): \(String(describing: other))")
        }
    }

    private func call(_ engine: SwiftEngine, _ method: String, _ params: [String: Any]) async throws -> Any {
        try await withCheckedThrowingContinuation { continuation in
            engine.request(method: method, params: params) { continuation.resume(with: $0) }
        }
    }
}
