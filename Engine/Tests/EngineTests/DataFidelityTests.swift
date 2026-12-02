import BSON
import XCTest
@testable import Engine

/// What a document keeps through an export or the shell syntax parser: nothing lost, nothing misread.
final class DataFidelityTests: XCTestCase {
    // MARK: - Export

    func testJSONLinesEscapesUnicodeLineSeparators() throws {
        var exporter = DocumentExporter(format: .jsonLines(canonical: false))
        let line = exporter.row(["s": "a\u{2028}b\u{2029}c\u{85}d"])
        XCTAssertEqual(line.filter { $0 == "\n" }.count, 1)
        XCTAssertTrue(line.hasSuffix("\n"))
        XCTAssertFalse(line.unicodeScalars.contains { [0x2028, 0x2029, 0x85].contains($0.value) }, line)
        XCTAssertTrue(line.contains("\\u2028") && line.contains("\\u2029") && line.contains("\\u0085"), line)
        let parsed = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
        XCTAssertEqual(parsed["s"] as? String, "a\u{2028}b\u{2029}c\u{85}d")
    }

    func testCSVReadsADottedKeyBeforeAPath() {
        let document: Document = [
            "a.b": Int32(1),
            "a": ["b": Int32(2), "c.d": Int32(3)] as Document,
            "x": ["y": Int32(4)] as Document,
        ]
        var exporter = DocumentExporter(format: .csv(fields: ["a.b", "a.c.d", "x.y", "a.missing"]))
        XCTAssertEqual(exporter.row(document), "1,3,4,\r\n")
        var sheet = DocumentExporter(format: .xlsx(fields: ["a.b"]))
        XCTAssertTrue(sheet.row(document).contains(">1<"))
    }

    // MARK: - Shell syntax

    func testRegexFlagsMongoDBKnows() throws {
        let object = try ShellSyntax.parse("{ a: /x/imsxu, b: RegExp(\"y\", \"i\"), c: RegExp(\"z\") }")
        XCTAssertEqual((object["a"] as? [String: Any])?["$regularExpression"] as? [String: String], ["pattern": "x", "options": "imsxu"])
        XCTAssertEqual((object["b"] as? [String: Any])?["$regularExpression"] as? [String: String], ["pattern": "y", "options": "i"])
        XCTAssertEqual((object["c"] as? [String: Any])?["$regularExpression"] as? [String: String], ["pattern": "z", "options": ""])
        for text in ["{ a: /x/g }", "{ a: /x/y }", "{ a: RegExp(\"x\", \"gi\") }"] {
            XCTAssertThrowsError(try ShellSyntax.parse(text)) { error in
                guard case ShellSyntax.Error.syntax(let message, _) = error else { return XCTFail("\(error)") }
                XCTAssertTrue(message.contains("non prise en charge par MongoDB"), message)
            }
        }
    }

    func testDatesWithoutArgumentWithASpaceAndImpossible() throws {
        let before = Date()
        let now = try EJSON.document(from: ShellSyntax.parse("{ a: ISODate(), b: new Date() }"))
        for key in ["a", "b"] {
            let date = try XCTUnwrap(now[key] as? Date)
            XCTAssertLessThan(abs(date.timeIntervalSince(before)), 5)
        }
        let spaced = try EJSON.document(from: ShellSyntax.parse("{ d: ISODate(\"2024-01-15 10:00:00\") }"))
        XCTAssertEqual((spaced["d"] as? Date)?.timeIntervalSince1970, 1_705_312_800)
        for text in ["{ d: ISODate(\"2024-02-30\") }", "{ d: ISODate(\"2023-02-29T00:00:00Z\") }", "{ d: ISODate(\"2024-04-31\") }"] {
            XCTAssertThrowsError(try ShellSyntax.parse(text), text)
        }
        XCTAssertNoThrow(try ShellSyntax.parse("{ d: ISODate(\"2024-02-29\") }"))
    }

    func testNumberLiteralsAndHelpers() throws {
        let text = """
        {
          // a comment, then values
          inf: Infinity, minus: -Infinity, nan: NaN, half: .5, negative: -.25, // trailing comment
          ts: Timestamp(1700000000, 3),
          bin: BinData(0, "AQID"),
          low: MinKey(), high: MaxKey(),
          url: "http://x//y"
        }
        """
        let document = try EJSON.document(from: ShellSyntax.parseOrdered(text))
        XCTAssertEqual(document.keys, ["inf", "minus", "nan", "half", "negative", "ts", "bin", "low", "high", "url"])
        XCTAssertEqual(document["inf"] as? Double, .infinity)
        XCTAssertEqual(document["minus"] as? Double, -.infinity)
        XCTAssertTrue((document["nan"] as? Double)?.isNaN == true)
        XCTAssertEqual(document["half"] as? Double, 0.5)
        XCTAssertEqual(document["negative"] as? Double, -0.25)
        let timestamp = try XCTUnwrap(document["ts"] as? Timestamp)
        XCTAssertEqual(timestamp.timestamp, 1_700_000_000)
        XCTAssertEqual(timestamp.increment, 3)
        let binary = try XCTUnwrap(document["bin"] as? Binary)
        XCTAssertEqual(binary.data, Data([1, 2, 3]))
        XCTAssertTrue(document["low"] is MinKey)
        XCTAssertTrue(document["high"] is MaxKey)
        XCTAssertEqual(document["url"] as? String, "http://x//y")
    }
}
