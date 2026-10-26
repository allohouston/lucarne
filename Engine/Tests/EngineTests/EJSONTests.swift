import BSON
import MongoClient
import MongoKitten
import XCTest
@testable import Engine

final class EJSONTests: XCTestCase {
    private let sampleOID = "507f1f77bcf86cd799439011"
    private let sampleISO = "2020-01-02T03:04:05.000Z"

    // MARK: - Conversion (Sidecar/ejson.test.ts find result checks)

    func testOid() throws {
        let doc = typesFixtureDocument(name: "apres")
        let object = EJSON.object(from: doc)
        assertJSONObjectEqual(
            object["_id"] as? [String: Any] ?? [:],
            ["$oid": sampleOID]
        )
    }

    func testDate() throws {
        let doc = typesFixtureDocument(name: "apres")
        let object = EJSON.object(from: doc)
        let whenJSON = jsonFragment(object["when"])
        XCTAssertTrue(whenJSON.contains("2020-01-02"), "date \(whenJSON)")
    }

    func testName() throws {
        let doc = typesFixtureDocument(name: "apres")
        let object = EJSON.object(from: doc)
        XCTAssertEqual(object["name"] as? String, "apres")
    }

    func testLong() throws {
        let doc = typesFixtureDocument(name: "apres")
        let object = EJSON.object(from: doc)
        let count = object["count"]
        if let wrapped = count as? [String: Any] {
            XCTAssertEqual(wrapped["$numberLong"] as? String, "42")
        } else {
            XCTAssertEqual(String(describing: count ?? "nil"), "42")
        }
    }

    func testDecimal() throws {
        let doc = typesFixtureDocument(name: "apres")
        let object = EJSON.object(from: doc)
        let priceJSON = jsonFragment(object["price"])
        XCTAssertTrue(priceJSON.contains("1.5"), "decimal \(priceJSON)")
    }

    func testNested() throws {
        let doc = typesFixtureDocument(name: "apres")
        let object = EJSON.object(from: doc)
        let nested = object["nested"] as? [String: Any]
        XCTAssertEqual(nested?["city"] as? String, "Lyon")
    }

    func testBinary() throws {
        let doc = typesFixtureDocument(name: "apres")
        let object = EJSON.object(from: doc)
        let blob = object["blob"] as? [String: Any]
        let binary = blob?["$binary"] as? [String: Any]
        XCTAssertFalse((binary?["base64"] as? String ?? "").isEmpty, "binary \(jsonFragment(object["blob"]))")
    }

    // MARK: - Conversion (replace result checks)

    func testReplaceOid() throws {
        let doc = replaceFixtureDocument()
        let object = EJSON.object(from: doc)
        assertJSONObjectEqual(
            object["_id"] as? [String: Any] ?? [:],
            ["$oid": sampleOID]
        )
    }

    func testReplaceName() throws {
        let doc = replaceFixtureDocument()
        let object = EJSON.object(from: doc)
        XCTAssertEqual(object["name"] as? String, "remplace")
    }

    func testReplaceExtra() throws {
        let doc = replaceFixtureDocument()
        let object = EJSON.object(from: doc)
        XCTAssertEqual(object["extra"] as? Int, 1)
    }

    func testReplaceDroppedDate() throws {
        let doc = replaceFixtureDocument()
        let object = EJSON.object(from: doc)
        XCTAssertNil(object["when"], "replace dropped date")
    }

    func testDocumentFromObjectIdFilter() throws {
        let oid: [String: Any] = ["$oid": sampleOID]
        let document = try EJSON.document(from: oid)
        let roundTrip = EJSON.object(from: document)
        assertJSONObjectEqual(roundTrip, oid)
    }

    // MARK: - Live Mongo (Sidecar/ejson.test.ts server flow)

    func testAggregate() async throws {
        try await withSeededCollection { engine, database in
            let oid: [String: Any] = ["$oid": sampleOID]
            _ = try await call(
                engine, "documents.replace",
                [
                    "connection": "t", "database": database, "collection": "types", "id": oid,
                    "document": ["name": "remplace", "extra": 1],
                ]
            )
            let result = try await call(
                engine, "aggregate.run",
                [
                    "connection": "t", "database": database, "collection": "types",
                    "pipeline": [["$match": ["name": "remplace"]]] as [Any],
                ]
            ) as? [String: Any]
            XCTAssertEqual((result?["documents"] as? [Any])?.count, 1)
        }
    }

    func testIndex() async throws {
        try await withSeededCollection { engine, database in
            guard let uri = ProcessInfo.processInfo.environment["MONGO_TEST_URI"] else {
                throw XCTSkip("MONGO_TEST_URI not set")
            }
            let cluster = try await MongoCluster(connectingTo: ConnectionSettings(uri))
            try await cluster[database]["types"].createIndex(named: "name_1", keys: ["name": 1])
            await cluster.disconnect()

            let result = try await call(
                engine, "indexes.list",
                ["connection": "t", "database": database, "collection": "types"]
            ) as? [String: Any]
            let json = String(data: try JSONSerialization.data(withJSONObject: result?["indexes"] as Any), encoding: .utf8) ?? ""
            XCTAssertTrue(json.contains("name_1"))
        }
    }

    func testExplain() async throws {
        try await withSeededCollection { engine, database in
            guard let uri = ProcessInfo.processInfo.environment["MONGO_TEST_URI"] else {
                throw XCTSkip("MONGO_TEST_URI not set")
            }
            let cluster = try await MongoCluster(connectingTo: ConnectionSettings(uri))
            try await cluster[database]["types"].createIndex(named: "name_1", keys: ["name": 1])
            await cluster.disconnect()

            let oid: [String: Any] = ["$oid": sampleOID]
            _ = try await call(
                engine, "documents.replace",
                [
                    "connection": "t", "database": database, "collection": "types", "id": oid,
                    "document": ["name": "remplace", "extra": 1],
                ]
            )
            let result = try await call(
                engine, "explain.find",
                [
                    "connection": "t", "database": database, "collection": "types",
                    "limit": 10, "filter": ["name": "remplace"] as [String: Any],
                ]
            ) as? [String: Any]
            let json = String(data: try JSONSerialization.data(withJSONObject: result?["explain"] as Any), encoding: .utf8) ?? ""
            XCTAssertTrue(json.contains("name_1"))
        }
    }

    func testSkip() async throws {
        try await withSeededCollection { engine, database in
            let result = try await self.call(engine, "documents.find", [
                "connection": "t", "database": database, "collection": "types",
                "limit": 1, "sort": ["name": 1], "skip": 1,
            ]) as? [String: Any]
            XCTAssertEqual((result?["documents"] as? [Any])?.count, 1)
        }
    }

    func testCount() async throws {
        try await withSeededCollection { engine, database in
            let result = try await self.call(engine, "documents.count", [
                "connection": "t", "database": database, "collection": "types", "filter": [:] as [String: Any],
            ]) as? [String: Any]
            XCTAssertEqual(result?["count"] as? Int, 3)
        }
    }

    func testReadonly() async throws {
        guard let uri = ProcessInfo.processInfo.environment["MONGO_TEST_URI"] else {
            throw XCTSkip("MONGO_TEST_URI not set")
        }
        let database = "mongoexplorer_test_\(UUID().uuidString.prefix(8))"
        let engine = SwiftEngine(journalURL: nil)
        _ = try await call(engine, "connections.connect", ["connection": "t", "uri": uri])
        _ = try await call(
            engine, "connections.connect",
            ["connection": "ro", "uri": uri, "readOnly": true]
        )
        do {
            _ = try await call(
                engine, "documents.insert",
                ["connection": "ro", "database": database, "collection": "types", "document": ["name": "nope"]]
            )
            XCTFail("insert should fail in read-only mode")
        } catch {
            XCTAssertEqual(error.localizedDescription, "lecture seule")
        }
        _ = try await call(engine, "connections.disconnect", ["connection": "ro"])
        _ = try await call(engine, "connections.disconnect", ["connection": "t"])
    }

    func testUpdateAndReplace() async throws {
        try await withSeededCollection { engine, database in
            let oid: [String: Any] = ["$oid": sampleOID]
            _ = try await call(
                engine, "documents.update",
                [
                    "connection": "t", "database": database, "collection": "types", "id": oid,
                    "set": ["name": "apres"],
                ]
            )
            let found = try await self.call(engine, "documents.find", [
                "connection": "t", "database": database, "collection": "types",
                "filter": ["name": "apres"], "limit": 10,
                "projection": ["name": 1, "when": 1, "count": 1, "price": 1, "blob": 1, "nested": 1] as [String: Any],
                "sort": ["name": 1],
            ]) as? [String: Any]
            let doc = (found?["documents"] as? [[String: Any]])?.first
            assertJSONObjectEqual(doc?["_id"] as? [String: Any] ?? [:], ["$oid": sampleOID])
            XCTAssertEqual(doc?["name"] as? String, "apres")

            _ = try await call(
                engine, "documents.replace",
                [
                    "connection": "t", "database": database, "collection": "types", "id": oid,
                    "document": ["name": "remplace", "extra": 1],
                ]
            )
            let replaced = try await self.call(engine, "documents.find", [
                "connection": "t", "database": database, "collection": "types",
                "filter": ["_id": oid], "limit": 10,
            ]) as? [String: Any]
            let after = (replaced?["documents"] as? [[String: Any]])?.first
            assertJSONObjectEqual(after?["_id"] as? [String: Any] ?? [:], ["$oid": sampleOID])
            XCTAssertEqual(after?["name"] as? String, "remplace")
            XCTAssertEqual(after?["extra"] as? Int, 1)
            XCTAssertNil(after?["when"], "replace dropped date")
        }
    }

    // MARK: - Live helpers

    /// Connects an engine as "t", seeds `types` with three documents, runs `body`, then drops the database.
    private func withSeededCollection(_ body: (SwiftEngine, String) async throws -> Void) async throws {
        guard let uri = ProcessInfo.processInfo.environment["MONGO_TEST_URI"] else {
            throw XCTSkip("MONGO_TEST_URI not set")
        }
        let database = "mongoexplorer_test_\(UUID().uuidString.prefix(8))"
        let cluster = try await MongoCluster(connectingTo: ConnectionSettings(uri))
        let engine = SwiftEngine(journalURL: nil)
        do {
            _ = try await call(engine, "connections.connect", ["connection": "t", "uri": uri])
            let types = cluster[database]["types"]
            try await types.insert(typesFixtureDocument(name: "apres"))
            try await types.insert(["name": "page-a"])
            try await types.insert(["name": "page-b"])
            try await body(engine, database)
        } catch {
            try? await cluster[database].drop()
            await cluster.disconnect()
            _ = try? await call(engine, "connections.disconnect", ["connection": "t"])
            throw error
        }
        try await cluster[database].drop()
        await cluster.disconnect()
        _ = try await call(engine, "connections.disconnect", ["connection": "t"])
    }

    private func call(_ engine: SwiftEngine, _ method: String, _ params: [String: Any]) async throws -> Any {
        try await withCheckedThrowingContinuation { continuation in
            engine.request(method: method, params: params) { continuation.resume(with: $0) }
        }
    }

    // MARK: - Fixtures

    private func typesFixtureDocument(name: String) -> Document {
        guard name == "apres" else {
            var doc = typesFixtureDocument(name: "apres")
            doc["name"] = name
            return doc
        }
        guard let data = Data(hexString: Self.typesFixtureHex) else {
            fatalError("invalid types fixture hex")
        }
        return Document(data: data)
    }

    /// BSON for the `types` document after update (`Sidecar/ejson.test.ts`).
    private static let typesFixtureHex =
        "83000000075f696400507f1f77bcf86cd799439011026e616d650006000000617072657300097768656e0088cc35646f01000012636f756e74002a000000000000001370726963650096000000000000000000000000003c3005626c6f620002000000006869036e65737465640014000000026369747900050000004c796f6e000000"

    private func replaceFixtureDocument() -> Document {
        var doc = Document()
        doc["_id"] = try! ObjectId.make(from: sampleOID)
        doc["name"] = "remplace"
        doc["extra"] = 1
        return doc
    }
}

// MARK: - Helpers

private func assertJSONObjectEqual(
    _ actual: [String: Any],
    _ expected: [String: Any],
    file: StaticString = #filePath,
    line: UInt = #line
) {
    guard JSONSerialization.isValidJSONObject(actual),
          JSONSerialization.isValidJSONObject(expected) else {
        XCTFail("Value is not JSON-serializable", file: file, line: line)
        return
    }
    let options: JSONSerialization.WritingOptions = [.sortedKeys]
    guard let actualData = try? JSONSerialization.data(withJSONObject: actual, options: options),
          let expectedData = try? JSONSerialization.data(withJSONObject: expected, options: options),
          let actualText = String(data: actualData, encoding: .utf8),
          let expectedText = String(data: expectedData, encoding: .utf8) else {
        XCTFail("Failed to encode JSON for comparison", file: file, line: line)
        return
    }
    XCTAssertEqual(actualText, expectedText, file: file, line: line)
}

private extension Data {
    init?(hexString: String) {
        let chars = hexString.utf8
        guard chars.count.isMultiple(of: 2) else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(chars.count / 2)
        var index = chars.startIndex
        while index < chars.endIndex {
            let next = chars.index(index, offsetBy: 2)
            guard next <= chars.endIndex else { return nil }
            let byte = UInt8(hexString[index ..< next], radix: 16)
            guard let byte else { return nil }
            bytes.append(byte)
            index = next
        }
        self = Data(bytes)
    }
}

private func jsonFragment(_ value: Any?) -> String {
    guard let value else { return "null" }
    guard JSONSerialization.isValidJSONObject(value),
          let data = try? JSONSerialization.data(withJSONObject: value),
          let text = String(data: data, encoding: .utf8) else {
        return String(describing: value)
    }
    return text
}
