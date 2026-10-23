import XCTest
@testable import Engine

final class ShellSyntaxTests: XCTestCase {
    private let sampleOID = "507f1f77bcf86cd799439011"
    private let sampleISO = "2020-01-02T03:04:05.000Z"
    private let sampleUUID = "550e8400-e29b-41d4-a716-446655440000"

    // MARK: - Literals and shell helpers

    func testObjectIdInObject() throws {
        let result = try ShellSyntax.parse("{ id: ObjectId(\"\(sampleOID)\") }")
        assertJSONObjectEqual(
            result,
            ["id": ["$oid": sampleOID]]
        )
    }

    func testISODate() throws {
        let result = try ShellSyntax.parse("{ when: ISODate(\"\(sampleISO)\") }")
        assertJSONObjectEqual(
            result,
            ["when": ["$date": sampleISO]]
        )
    }

    func testNewDateFromISOString() throws {
        let result = try ShellSyntax.parse("{ when: new Date(\"\(sampleISO)\") }")
        assertJSONObjectEqual(
            result,
            ["when": ["$date": sampleISO]]
        )
    }

    func testNewDateFromMilliseconds() throws {
        let result = try ShellSyntax.parse("{ when: new Date(1577934245000) }")
        assertJSONObjectEqual(
            result,
            ["when": ["$date": sampleISO]]
        )
    }

    func testRegexLiteral() throws {
        let result = try ShellSyntax.parse("{ name: /re/i }")
        assertJSONObjectEqual(
            result,
            ["name": ["$regularExpression": ["pattern": "re", "options": "i"]]]
        )
    }

    func testUnquotedKeys() throws {
        let result = try ShellSyntax.parse("{ name: \"alice\", active: true }")
        assertJSONObjectEqual(
            result,
            ["name": "alice", "active": true]
        )
    }

    func testSingleQuotedStrings() throws {
        let result = try ShellSyntax.parse("{ name: 'bob' }")
        assertJSONObjectEqual(
            result,
            ["name": "bob"]
        )
    }

    func testNumberLong() throws {
        let result = try ShellSyntax.parse("{ count: NumberLong(\"42\") }")
        assertJSONObjectEqual(
            result,
            ["count": ["$numberLong": "42"]]
        )
    }

    func testUUID() throws {
        let result = try ShellSyntax.parse("{ id: UUID(\"\(sampleUUID)\") }")
        assertJSONObjectEqual(
            result,
            ["id": ["$uuid": sampleUUID]]
        )
    }

    func testBareObjectIdWrapsAsIdFilter() throws {
        let result = try ShellSyntax.parse("ObjectId(\"\(sampleOID)\")")
        assertJSONObjectEqual(
            result,
            ["_id": ["$oid": sampleOID]]
        )
    }

    func testCombinedShellDocument() throws {
        let input = """
        {
          _id: ObjectId("\(sampleOID)"),
          when: ISODate("\(sampleISO)"),
          tag: /foo/i,
          big: NumberLong("9223372036854775807")
        }
        """
        let result = try ShellSyntax.parse(input)
        assertJSONObjectEqual(
            result,
            [
                "_id": ["$oid": sampleOID],
                "when": ["$date": sampleISO],
                "tag": ["$regularExpression": ["pattern": "foo", "options": "i"]],
                "big": ["$numberLong": "9223372036854775807"],
            ]
        )
    }

    // MARK: - Invalid syntax

    func testRejectsUnclosedBrace() {
        XCTAssertThrowsError(try ShellSyntax.parse("{ name: \"x\" "))
    }

    func testRejectsTrailingGarbage() {
        XCTAssertThrowsError(try ShellSyntax.parse("{ name: \"x\" } extra"))
    }

    func testRejectsInvalidObjectIdHex() {
        XCTAssertThrowsError(try ShellSyntax.parse("ObjectId(\"not-hex\")"))
    }

    func testRejectsUnterminatedString() {
        XCTAssertThrowsError(try ShellSyntax.parse("{ name: \"open "))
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
