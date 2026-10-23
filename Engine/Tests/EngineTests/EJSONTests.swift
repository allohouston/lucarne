import BSON
import XCTest
@testable import Engine

final class EJSONTests: XCTestCase {
    private let sampleOID = "507f1f77bcf86cd799439011"
    private let sampleISO = "2020-01-02T03:04:05.000Z"

    // MARK: - Conversion (Sidecar/ejson.test.ts find result checks)

    func testOid() throws {
        try XCTSkipIf(true, "EJSON not implemented yet (P1-04b)")
        let doc = typesFixtureDocument(name: "apres")
        let object = EJSON.object(from: doc)
        assertJSONObjectEqual(
            object["_id"] as? [String: Any] ?? [:],
            ["$oid": sampleOID]
        )
    }

    func testDate() throws {
        try XCTSkipIf(true, "EJSON not implemented yet (P1-04b)")
        let doc = typesFixtureDocument(name: "apres")
        let object = EJSON.object(from: doc)
        let whenJSON = jsonFragment(object["when"])
        XCTAssertTrue(whenJSON.contains("2020-01-02"), "date \(whenJSON)")
    }

    func testName() throws {
        try XCTSkipIf(true, "EJSON not implemented yet (P1-04b)")
        let doc = typesFixtureDocument(name: "apres")
        let object = EJSON.object(from: doc)
        XCTAssertEqual(object["name"] as? String, "apres")
    }

    func testLong() throws {
        try XCTSkipIf(true, "EJSON not implemented yet (P1-04b)")
        let doc = typesFixtureDocument(name: "apres")
        let object = EJSON.object(from: doc)
        let count = object["count"]
        if let wrapped = count as? [String: Any] {
            XCTAssertEqual(wrapped["$numberLong"] as? String, "42")
        } else {
            XCTAssertEqual(String(describing: count), "42")
        }
    }

    func testDecimal() throws {
        try XCTSkipIf(true, "EJSON not implemented yet (P1-04b)")
        let doc = typesFixtureDocument(name: "apres")
        let object = EJSON.object(from: doc)
        let priceJSON = jsonFragment(object["price"])
        XCTAssertTrue(priceJSON.contains("1.5"), "decimal \(priceJSON)")
    }

    func testNested() throws {
        try XCTSkipIf(true, "EJSON not implemented yet (P1-04b)")
        let doc = typesFixtureDocument(name: "apres")
        let object = EJSON.object(from: doc)
        let nested = object["nested"] as? [String: Any]
        XCTAssertEqual(nested?["city"] as? String, "Lyon")
    }

    func testBinary() throws {
        try XCTSkipIf(true, "EJSON not implemented yet (P1-04b)")
        let doc = typesFixtureDocument(name: "apres")
        let object = EJSON.object(from: doc)
        let blob = object["blob"] as? [String: Any]
        let binary = blob?["$binary"] as? [String: Any]
        XCTAssertFalse((binary?["base64"] as? String ?? "").isEmpty, "binary \(jsonFragment(object["blob"]))")
    }

    // MARK: - Conversion (replace result checks)

    func testReplaceOid() throws {
        try XCTSkipIf(true, "EJSON not implemented yet (P1-04b)")
        let doc = replaceFixtureDocument()
        let object = EJSON.object(from: doc)
        assertJSONObjectEqual(
            object["_id"] as? [String: Any] ?? [:],
            ["$oid": sampleOID]
        )
    }

    func testReplaceName() throws {
        try XCTSkipIf(true, "EJSON not implemented yet (P1-04b)")
        let doc = replaceFixtureDocument()
        let object = EJSON.object(from: doc)
        XCTAssertEqual(object["name"] as? String, "remplace")
    }

    func testReplaceExtra() throws {
        try XCTSkipIf(true, "EJSON not implemented yet (P1-04b)")
        let doc = replaceFixtureDocument()
        let object = EJSON.object(from: doc)
        XCTAssertEqual(object["extra"] as? Int, 1)
    }

    func testReplaceDroppedDate() throws {
        try XCTSkipIf(true, "EJSON not implemented yet (P1-04b)")
        let doc = replaceFixtureDocument()
        let object = EJSON.object(from: doc)
        XCTAssertNil(object["when"], "replace dropped date")
    }

    func testDocumentFromObjectIdFilter() throws {
        try XCTSkipIf(true, "EJSON not implemented yet (P1-04b)")
        let oid: [String: Any] = ["$oid": sampleOID]
        let document = try EJSON.document(from: oid)
        let roundTrip = EJSON.object(from: document)
        assertJSONObjectEqual(roundTrip, oid)
    }

    // MARK: - Live Mongo (Sidecar/ejson.test.ts server flow)

    func testAggregate() throws {
        try XCTSkipIf(true, "EJSON not implemented yet (P1-04b)")
        try XCTSkipIf(
            ProcessInfo.processInfo.environment["MONGO_TEST_URI"] == nil,
            "MONGO_TEST_URI not set"
        )
    }

    func testIndex() throws {
        try XCTSkipIf(true, "EJSON not implemented yet (P1-04b)")
        try XCTSkipIf(
            ProcessInfo.processInfo.environment["MONGO_TEST_URI"] == nil,
            "MONGO_TEST_URI not set"
        )
    }

    func testExplain() throws {
        try XCTSkipIf(true, "EJSON not implemented yet (P1-04b)")
        try XCTSkipIf(
            ProcessInfo.processInfo.environment["MONGO_TEST_URI"] == nil,
            "MONGO_TEST_URI not set"
        )
    }

    func testSkip() throws {
        try XCTSkipIf(true, "EJSON not implemented yet (P1-04b)")
        try XCTSkipIf(
            ProcessInfo.processInfo.environment["MONGO_TEST_URI"] == nil,
            "MONGO_TEST_URI not set"
        )
    }

    func testCount() throws {
        try XCTSkipIf(true, "EJSON not implemented yet (P1-04b)")
        try XCTSkipIf(
            ProcessInfo.processInfo.environment["MONGO_TEST_URI"] == nil,
            "MONGO_TEST_URI not set"
        )
    }

    func testReadonly() throws {
        try XCTSkipIf(true, "EJSON not implemented yet (P1-04b)")
        try XCTSkipIf(
            ProcessInfo.processInfo.environment["MONGO_TEST_URI"] == nil,
            "MONGO_TEST_URI not set"
        )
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
