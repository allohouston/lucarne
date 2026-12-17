import BSON
import MongoClient
import MongoKitten
import XCTest
@testable import Engine

final class ExportTests: XCTestCase {
    private let sample: Document = [
        "_id": ObjectId("64b7f0c2a1b2c3d4e5f60718")!,
        "small": Int32(7),
        "big": 5_000_000_000,
        "ratio": 2.0,
        "at": Date(timeIntervalSince1970: 1_700_000_000.5),
        "name": "Ann \"A\", Lee\nline",
        "address": ["city": "Lyon", "zip": "69001"] as Document,
        "tags": ["a", "b"] as Document,
    ]

    func testCanonicalJSONKeepsTypesAndKeyOrder() throws {
        var exporter = DocumentExporter(format: .json(canonical: true))
        let text = exporter.header + exporter.row(sample) + exporter.footer
        XCTAssertTrue(text.hasPrefix("[\n{\"_id\":{\"$oid\":\"64b7f0c2a1b2c3d4e5f60718\"},\"small\":{\"$numberInt\":\"7\"}"))
        XCTAssertTrue(text.contains("\"big\":{\"$numberLong\":\"5000000000\"},\"ratio\":{\"$numberDouble\":\"2.0\"}"))
        XCTAssertTrue(text.contains("\"at\":{\"$date\":{\"$numberLong\":\"1700000000500\"}}"))
        let parsed = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [[String: Any]])
        let document = try EJSON.document(from: parsed[0])
        XCTAssertEqual(document["small"] as? Int32, 7)
        XCTAssertEqual(document["big"] as? Int, 5_000_000_000)
        XCTAssertEqual(document["name"] as? String, "Ann \"A\", Lee\nline")
    }

    func testRelaxedJSONWritesPlainNumbersAndISODates() {
        var exporter = DocumentExporter(format: .json(canonical: false))
        let text = exporter.row(sample)
        XCTAssertTrue(text.contains("\"small\":7,\"big\":5000000000,\"ratio\":2.0,\"at\":{\"$date\":\"2023-11-14T22:13:20.500Z\"}"))
        let empty = DocumentExporter(format: .json(canonical: false))
        XCTAssertEqual(empty.header + empty.footer, "[]\n")
    }

    func testCSVFlattensPathsAndQuotes() {
        var exporter = DocumentExporter(format: .csv(fields: ["_id", "address.city", "tags", "tags.1", "name", "missing", "at"]))
        XCTAssertEqual(exporter.header, "_id,address.city,tags,tags.1,name,missing,at\r\n")
        XCTAssertEqual(
            exporter.row(sample),
            "64b7f0c2a1b2c3d4e5f60718,Lyon,\"[\"\"a\"\",\"\"b\"\"]\",b,\"Ann \"\"A\"\", Lee\nline\",,2023-11-14T22:13:20.500Z\r\n"
        )
    }

    func testExportParamsAreChecked() {
        XCTAssertThrowsError(try DocumentExporter(params: ["format": "csv"])) {
            XCTAssertEqual($0.localizedDescription, "aucun champ à exporter")
        }
        XCTAssertThrowsError(try DocumentExporter(params: ["format": "xml"])) {
            XCTAssertEqual($0.localizedDescription, "format inconnu : xml")
        }
    }

    // MARK: - Temporary mongod

    func testStreamsAHundredThousandDocumentsOnTemporaryMongod() async throws {
        let mongod = try await TemporaryMongod.start()
        var failure: Error?
        do {
            try await streams(mongod: mongod)
        } catch {
            failure = error
        }
        mongod.stop()
        if let failure { throw failure }
    }

    private func streams(mongod: TemporaryMongod) async throws {
        let uri = "mongodb://127.0.0.1:\(mongod.port)"
        let direct = try await MongoCluster(connectingTo: ConnectionSettings(uri))
        defer { Task { await direct.disconnect() } }
        let collection = direct["export"]["c"]
        // MongoKitten encodes a large insertMany in quadratic time: small batches.
        for start in stride(from: 0, to: 100_000, by: 500) {
            let batch: [Document] = (start ..< start + 500).map { (i: Int) -> Document in
                let n: Primitive = i % 7 == 0 ? Int32(i % 100) as Primitive : (i * 3_000_000_000) as Primitive
                let group: String = i % 2 == 0 ? "a" : "b"
                return ["_id": i, "n": n, "group": group]
            }
            _ = try await collection.insertMany(batch)
        }
        let engine = SwiftEngine(journalURL: nil)
        _ = try await call(engine, "connections.connect", ["connection": "c", "uri": uri])
        let target: [String: Any] = ["connection": "c", "database": "export", "collection": "c"]

        let file = mongod.directory.appendingPathComponent("all.json")
        FileManager.default.createFile(atPath: file.path, contents: nil)
        let handle = try FileHandle(forWritingTo: file)
        let chunks = Counter()
        let reply = try await export(engine, target.merging(["filter": [:], "canonical": true, "sort": ["_id": 1]]) { $1 }) { data in
            chunks.add()
            try handle.write(contentsOf: data)
        }
        try handle.close()
        XCTAssertEqual(reply["exported"] as? Int, 100_000)
        XCTAssertGreaterThan(chunks.value, 3, "written in chunks, not at once")
        let parsed = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [[String: Any]])
        XCTAssertEqual(parsed.count, 100_000)
        XCTAssertEqual((parsed[7]["n"] as? [String: Any])?["$numberInt"] as? String, "7")
        XCTAssertEqual((parsed[1]["n"] as? [String: Any])?["$numberLong"] as? String, "3000000000")

        var csv = Data()
        let filtered = try await export(engine, target.merging([
            "filter": ["group": "a"], "format": "csv", "fields": ["_id", "group"], "sort": ["_id": -1],
        ]) { $1 }) { csv.append($0) }
        XCTAssertEqual(filtered["exported"] as? Int, 50_000)
        let lines = String(decoding: csv, as: UTF8.self).components(separatedBy: "\r\n")
        XCTAssertEqual(lines.prefix(2), ["_id,group", "99998,a"])
    }

    func testCancelStopsTheExport() async throws {
        let mongod = try await TemporaryMongod.start()
        var failure: Error?
        do {
            let uri = "mongodb://127.0.0.1:\(mongod.port)"
            let direct = try await MongoCluster(connectingTo: ConnectionSettings(uri))
            for start in stride(from: 0, to: 20_000, by: 500) {
                _ = try await direct["export"]["big"].insertMany((start ..< start + 500).map { ["_id": $0, "pad": String(repeating: "x", count: 200)] })
            }
            await direct.disconnect()
            let engine = SwiftEngine(journalURL: nil)
            _ = try await call(engine, "connections.connect", ["connection": "c", "uri": uri])
            let params: [String: Any] = ["connection": "c", "database": "export", "collection": "big", "requestId": "e1"]
            do {
                _ = try await export(engine, params, onProgress: { _ in
                    engine.request(method: "queries.cancel", params: ["requestId": "e1"]) { _ in }
                }) { _ in }
                XCTFail("the export should be cancelled")
            } catch {
                XCTAssertEqual(error.localizedDescription, "Requête annulée")
            }
        } catch {
            failure = error
        }
        mongod.stop()
        if let failure { throw failure }
    }

    // MARK: - Helpers

    private final class Counter: @unchecked Sendable {
        private(set) var value = 0
        func add() { value += 1 }
    }

    private func export(
        _ engine: SwiftEngine,
        _ params: [String: Any],
        onProgress: @escaping (Int) -> Void = { _ in },
        write: @escaping (Data) throws -> Void
    ) async throws -> [String: Any] {
        try await withCheckedThrowingContinuation { continuation in
            engine.export(params: params, write: write, onProgress: onProgress) { result in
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

final class ExportFormatTests: XCTestCase {
    private let sample: Document = [
        "_id": ObjectId("64b7f0c2a1b2c3d4e5f60718")!,
        "n": Int32(7),
        "big": 9_007_199_254_740_993,
        "at": Date(timeIntervalSince1970: 1_700_000_000),
        "ok": true,
        "name": "A & <B>\u{1}",
        "address": ["city": "Lyon"] as Document,
    ]

    func testJSONLinesWritesOneDocumentPerLine() {
        var exporter = DocumentExporter(format: .jsonLines(canonical: false))
        let text = exporter.header + exporter.row(sample) + exporter.row(sample) + exporter.footer
        XCTAssertEqual(text.split(separator: "\n").count, 2)
        XCTAssertTrue(text.hasPrefix("{\"_id\":{\"$oid\":\"64b7f0c2a1b2c3d4e5f60718\"}"))
    }

    func testCSVSemicolonQuotesOnlyWhatItMust() {
        var exporter = DocumentExporter(format: .csv(fields: ["n", "address.city", "name"], separator: ";"))
        XCTAssertEqual(exporter.header, "n;address.city;name\r\n")
        XCTAssertEqual(DocumentExporter.csvCell("a;b", ";"), "\"a;b\"")
        XCTAssertEqual(DocumentExporter.csvCell("a,b", ";"), "a,b")
        XCTAssertEqual(DocumentExporter.csvCell("a\r\nb"), "\"a\r\nb\"")
        XCTAssertTrue(exporter.row(sample).hasPrefix("7;Lyon;"))
    }

    func testFieldPathsFollowTheDocumentsAndFlattenSubdocuments() {
        let other: Document = ["extra": 1, "_id": 2]
        XCTAssertEqual(DocumentExporter.fieldPaths([sample, other]), ["_id", "n", "big", "at", "ok", "name", "address.city", "extra"])
    }

    func testXLSXCellsKeepTheirTypes() {
        var exporter = DocumentExporter(format: .xlsx(fields: ["n", "big", "at", "ok", "name"]))
        XCTAssertTrue(exporter.header.contains("<c r=\"A1\" t=\"inlineStr\" s=\"2\">"))
        let row = exporter.row(sample)
        XCTAssertTrue(row.hasPrefix("<row r=\"2\"><c r=\"A2\"><v>7</v></c>"))
        XCTAssertTrue(row.contains("<c r=\"B2\" t=\"inlineStr\"><is><t xml:space=\"preserve\">9007199254740993</t>"))
        XCTAssertTrue(row.contains("<c r=\"C2\" s=\"1\"><v>45244.92592592592</v></c>") || row.contains("<c r=\"C2\" s=\"1\"><v>45244.9259259259"))
        XCTAssertTrue(row.contains("<c r=\"D2\" t=\"b\"><v>1</v></c>"))
        XCTAssertTrue(row.contains("A &amp; &lt;B&gt;</t>"))
        XCTAssertEqual(XLSXSheet.columnName(0), "A")
        XCTAssertEqual(XLSXSheet.columnName(25), "Z")
        XCTAssertEqual(XLSXSheet.columnName(26), "AA")
        XCTAssertEqual(XLSXSheet.columnName(701), "ZZ")
        XCTAssertEqual(XLSXPackage.sheetNames(["a/b", "A:B", "x".padding(toLength: 40, withPad: "x", startingAt: 0)]), ["ab", "AB (2)", String(repeating: "x", count: 31)])
    }

    func testXLSXPackageIsAValidZip() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        var exporter = DocumentExporter(format: .xlsx(fields: ["_id", "n", "at", "name"]))
        let rows = directory.appendingPathComponent("rows.xml")
        try Data((exporter.header + exporter.row(sample) + exporter.row(sample)).utf8).write(to: rows)
        let book = directory.appendingPathComponent("book.xlsx")
        try XLSXPackage.write(sheets: [.init(name: "export", rows: rows)], to: book)
        if let keep = ProcessInfo.processInfo.environment["LUCARNE_XLSX_OUT"] {
            try? FileManager.default.removeItem(atPath: keep)
            try FileManager.default.copyItem(at: book, to: URL(fileURLWithPath: keep))
        }
        let unzip = Process()
        unzip.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        unzip.arguments = ["-tq", book.path]
        unzip.standardOutput = FileHandle.nullDevice
        try unzip.run()
        unzip.waitForExit()
        XCTAssertEqual(unzip.terminationStatus, 0)
    }

    func testGzipFileWriterRoundTrips() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".gz")
        defer { try? FileManager.default.removeItem(at: url) }
        let text = String(repeating: "lucarne ", count: 50_000)
        let writer = try GzipFileWriter(url: url)
        try writer.write(Data(text.utf8))
        try writer.close()
        let gunzip = Process()
        gunzip.executableURL = URL(fileURLWithPath: "/usr/bin/gunzip")
        gunzip.arguments = ["-c", url.path]
        let pipe = Pipe()
        gunzip.standardOutput = pipe
        try gunzip.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        gunzip.waitForExit()
        XCTAssertEqual(gunzip.terminationStatus, 0)
        XCTAssertEqual(String(data: output, encoding: .utf8), text)
    }
}

final class SchemaTests: XCTestCase {
    func testPresenceTypesAndExamplesPerField() {
        let documents: [Document] = [
            ["_id": 1, "name": "Ann", "address": ["city": "Lyon"] as Document, "items": [["sku": "a"] as Document, ["sku": "b"] as Document] as Document],
            ["_id": 2, "name": Null(), "items": [] as Document],
            ["_id": 3, "name": "Bob", "rare": true],
        ]
        let fields = SchemaAnalysis.analyze(documents)
        XCTAssertEqual(fields.map(\.path), ["_id", "name", "address", "address.city", "items", "items.sku", "rare"])
        let name = fields[1]
        XCTAssertEqual(name.count, 3)
        XCTAssertEqual(name.types, ["string": 2, "null": 1])
        XCTAssertEqual(name.examples, ["Ann", "Bob"])
        let sku = fields[5]
        XCTAssertEqual(sku.count, 1)
        XCTAssertEqual(sku.examples, ["a", "b"])
        XCTAssertEqual(fields[4].types, ["array": 2])
        XCTAssertEqual(fields[6].count, 1)
    }
}
