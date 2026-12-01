import BSON
import Compression
import Foundation

/// The rows of a worksheet in SpreadsheetML, written one at a time so that a sheet is never held in memory.
public enum XLSXSheet {
    public enum Cell: Equatable {
        case empty
        case text(String)
        case number(Double)
        case bool(Bool)
        case date(Date)
    }

    /// Style indexes in `styles.xml`.
    static let dateStyle = 1
    static let headerStyle = 2

    /// Excel caps a cell at 32 767 characters.
    static let textLimit = 32_767

    static func cell(_ value: Primitive?) -> Cell {
        switch value {
        case nil, is Null: return .empty
        case let value as String: return .text(value)
        case let value as Bool: return .bool(value)
        case let value as Int32: return .number(Double(value))
        case let value as Int:
            // Beyond 2^53 a double loses digits: keep the exact number as text.
            return abs(value) < 1 << 53 ? .number(Double(value)) : .text(String(value))
        case let value as Double: return value.isFinite ? .number(value) : .text(DocumentExporter.cellText(value))
        case let value as Date: return .date(value)
        default: return .text(DocumentExporter.cellText(value))
        }
    }

    static func row(_ index: Int, _ cells: [Cell], style: Int? = nil) -> String {
        var xml = "<row r=\"\(index)\">"
        for (column, cell) in cells.enumerated() {
            let reference = columnName(column) + String(index)
            let styled = style.map { " s=\"\($0)\"" } ?? ""
            switch cell {
            case .empty:
                continue
            case .text(let text):
                let clipped = text.count > textLimit ? String(text.prefix(textLimit)) : text
                xml += "<c r=\"\(reference)\" t=\"inlineStr\"\(styled)><is><t xml:space=\"preserve\">\(escape(clipped))</t></is></c>"
            case .number(let number):
                xml += "<c r=\"\(reference)\"\(styled)><v>\(numberText(number))</v></c>"
            case .bool(let flag):
                xml += "<c r=\"\(reference)\" t=\"b\"\(styled)><v>\(flag ? 1 : 0)</v></c>"
            case .date(let date):
                // Days since 1899-12-30, in UTC like the dates in MongoDB.
                let serial = date.timeIntervalSince1970 / 86_400 + 25_569
                xml += "<c r=\"\(reference)\" s=\"\(dateStyle)\"><v>\(numberText(serial))</v></c>"
            }
        }
        return xml + "</row>"
    }

    /// A, B, … Z, AA, AB…
    static func columnName(_ index: Int) -> String {
        var name = ""
        var rest = index + 1
        while rest > 0 {
            let letter = (rest - 1) % 26
            name = String(UnicodeScalar(UInt8(65 + letter))) + name
            rest = (rest - 1) / 26
        }
        return name
    }

    private static func numberText(_ number: Double) -> String {
        number == number.rounded() && abs(number) < 1e15 ? String(Int64(number)) : String(number)
    }

    /// XML text: the five entities, and no control character XML 1.0 refuses.
    static func escape(_ text: String) -> String {
        var output = ""
        output.reserveCapacity(text.utf8.count)
        for scalar in text.unicodeScalars {
            switch scalar {
            case "&": output += "&amp;"
            case "<": output += "&lt;"
            case ">": output += "&gt;"
            case "\"": output += "&quot;"
            case "\t", "\n", "\r": output.unicodeScalars.append(scalar)
            default:
                if scalar.value < 0x20 || (0xFFFE...0xFFFF).contains(scalar.value) { continue }
                output.unicodeScalars.append(scalar)
            }
        }
        return output
    }

    static let prefix = """
    <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
    <worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetViews><sheetView workbookViewId="0">\
    <pane ySplit="1" topLeftCell="A2" activePane="bottomLeft" state="frozen"/></sheetView></sheetViews><sheetData>
    """
    static let suffix = "</sheetData></worksheet>"
}

/// A workbook (.xlsx) made of worksheets already written to files, one row per line of SpreadsheetML.
public enum XLSXPackage {
    public struct Sheet {
        public var name: String
        public var rows: URL
        public init(name: String, rows: URL) {
            self.name = name
            self.rows = rows
        }
    }

    public static func write(sheets: [Sheet], to url: URL) throws {
        let names = sheetNames(sheets.map(\.name))
        var zip = try ZipWriter(url: url)
        try zip.add("[Content_Types].xml", Data(contentTypes(count: sheets.count).utf8))
        try zip.add("_rels/.rels", Data(rootRelationships.utf8))
        try zip.add("xl/workbook.xml", Data(workbook(names).utf8))
        try zip.add("xl/_rels/workbook.xml.rels", Data(workbookRelationships(count: sheets.count).utf8))
        try zip.add("xl/styles.xml", Data(styles.utf8))
        for (index, sheet) in sheets.enumerated() {
            try zip.add(
                "xl/worksheets/sheet\(index + 1).xml", file: sheet.rows,
                prefix: Data(XLSXSheet.prefix.utf8), suffix: Data(XLSXSheet.suffix.utf8)
            )
        }
        try zip.finish()
    }

    /// At most 31 characters, none of `[]:*?/\`, and each one different, ignoring case.
    static func sheetNames(_ names: [String]) -> [String] {
        var used = Set<String>()
        return names.map { raw in
            var base = String(raw.filter { !"[]:*?/\\".contains($0) }.prefix(31))
            if base.isEmpty { base = "Feuille" }
            var name = base
            var counter = 2
            while used.contains(name.lowercased()) {
                let tail = " (\(counter))"
                name = String(base.prefix(31 - tail.count)) + tail
                counter += 1
            }
            used.insert(name.lowercased())
            return name
        }
    }

    private static func contentTypes(count: Int) -> String {
        let sheets = (1...max(count, 1)).map {
            "<Override PartName=\"/xl/worksheets/sheet\($0).xml\" ContentType=\"application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml\"/>"
        }.joined()
        return """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">\
        <Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>\
        <Default Extension="xml" ContentType="application/xml"/>\
        <Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>\
        <Override PartName="/xl/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.styles+xml"/>\
        \(sheets)</Types>
        """
    }

    private static let rootRelationships = """
    <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
    <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">\
    <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/>\
    </Relationships>
    """

    private static func workbook(_ names: [String]) -> String {
        let sheets = names.enumerated().map {
            "<sheet name=\"\(XLSXSheet.escape($1))\" sheetId=\"\($0 + 1)\" r:id=\"rId\($0 + 1)\"/>"
        }.joined()
        return """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" \
        xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><sheets>\(sheets)</sheets></workbook>
        """
    }

    private static func workbookRelationships(count: Int) -> String {
        let sheets = (1...max(count, 1)).map {
            "<Relationship Id=\"rId\($0)\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet\" Target=\"worksheets/sheet\($0).xml\"/>"
        }.joined()
        let styles = "<Relationship Id=\"rId\(count + 1)\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles\" Target=\"styles.xml\"/>"
        return """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">\(sheets)\(styles)</Relationships>
        """
    }

    /// 0: default; 1: date and time; 2: bold header.
    private static let styles = """
    <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
    <styleSheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">\
    <numFmts count="1"><numFmt numFmtId="164" formatCode="yyyy\\-mm\\-dd hh:mm:ss"/></numFmts>\
    <fonts count="2"><font><sz val="11"/><name val="Calibri"/></font><font><b/><sz val="11"/><name val="Calibri"/></font></fonts>\
    <fills count="2"><fill><patternFill patternType="none"/></fill><fill><patternFill patternType="gray125"/></fill></fills>\
    <borders count="1"><border><left/><right/><top/><bottom/><diagonal/></border></borders>\
    <cellStyleXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0"/></cellStyleXfs>\
    <cellXfs count="3"><xf numFmtId="0" fontId="0" fillId="0" borderId="0" xfId="0"/>\
    <xf numFmtId="164" fontId="0" fillId="0" borderId="0" xfId="0" applyNumberFormat="1"/>\
    <xf numFmtId="0" fontId="1" fillId="0" borderId="0" xfId="0" applyFont="1"/></cellXfs>\
    <cellStyles count="1"><cellStyle name="Normal" xfId="0" builtinId="0"/></cellStyles>\
    </styleSheet>
    """
}

/// A zip archive written entry by entry, each deflated, with a central directory at the end. Sizes stay under
/// 4 GiB (no Zip64): enough for a worksheet, which Excel caps at about a million rows.
struct ZipWriter {
    private struct Entry {
        var name: Data
        var crc: UInt32
        var size: UInt32
        var compressedSize: UInt32
        var offset: UInt32
    }

    private let handle: FileHandle
    private var entries: [Entry] = []
    private var offset: UInt64 = 0

    init(url: URL) throws {
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
            throw SwiftEngineError.failure(String(localized: "impossible d’écrire \(url.lastPathComponent)", bundle: .module))
        }
        handle = try FileHandle(forWritingTo: url)
    }

    mutating func add(_ name: String, _ data: Data) throws {
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try data.write(to: temporary)
        defer { try? FileManager.default.removeItem(at: temporary) }
        try add(name, file: temporary, prefix: Data(), suffix: Data())
    }

    /// `prefix`, then the file, then `suffix`, as one entry.
    mutating func add(_ name: String, file: URL, prefix: Data, suffix: Data) throws {
        let compressedURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: compressedURL) }
        let (crc, size) = try Deflate.file(file, prefix: prefix, suffix: suffix, to: compressedURL)
        let compressedSize = (try FileManager.default.attributesOfItem(atPath: compressedURL.path)[.size] as? NSNumber)?.uint64Value ?? 0
        guard size < UInt64(UInt32.max), compressedSize < UInt64(UInt32.max), offset < UInt64(UInt32.max) else {
            throw SwiftEngineError.failure(String(localized: "fichier trop gros pour un classeur Excel", bundle: .module))
        }
        let nameData = Data(name.utf8)
        let entry = Entry(name: nameData, crc: crc, size: UInt32(size), compressedSize: UInt32(compressedSize), offset: UInt32(offset))
        var header = Data()
        header.append(le32: 0x0403_4B50)
        header.append(le16: 20)
        header.append(le16: 0x0800) // names in UTF-8
        header.append(le16: 8) // deflate
        header.append(le16: 0)
        header.append(le16: 0x21) // 1980-01-01
        header.append(le32: entry.crc)
        header.append(le32: entry.compressedSize)
        header.append(le32: entry.size)
        header.append(le16: UInt16(nameData.count))
        header.append(le16: 0)
        header.append(nameData)
        try handle.write(contentsOf: header)
        let reader = try FileHandle(forReadingFrom: compressedURL)
        defer { try? reader.close() }
        while let chunk = try reader.read(upToCount: 1 << 20), !chunk.isEmpty {
            try handle.write(contentsOf: chunk)
        }
        offset += UInt64(header.count) + compressedSize
        entries.append(entry)
    }

    mutating func finish() throws {
        var directory = Data()
        for entry in entries {
            directory.append(le32: 0x0201_4B50)
            directory.append(le16: 20)
            directory.append(le16: 20)
            directory.append(le16: 0x0800)
            directory.append(le16: 8)
            directory.append(le16: 0)
            directory.append(le16: 0x21)
            directory.append(le32: entry.crc)
            directory.append(le32: entry.compressedSize)
            directory.append(le32: entry.size)
            directory.append(le16: UInt16(entry.name.count))
            directory.append(le16: 0)
            directory.append(le16: 0)
            directory.append(le16: 0)
            directory.append(le16: 0)
            directory.append(le32: 0)
            directory.append(le32: entry.offset)
            directory.append(entry.name)
        }
        var end = Data()
        end.append(le32: 0x0605_4B50)
        end.append(le16: 0)
        end.append(le16: 0)
        end.append(le16: UInt16(entries.count))
        end.append(le16: UInt16(entries.count))
        end.append(le32: UInt32(directory.count))
        end.append(le32: UInt32(offset))
        end.append(le16: 0)
        try handle.write(contentsOf: directory + end)
        try handle.close()
    }
}

/// Raw DEFLATE (RFC 1951) through the Compression framework, with the CRC-32 of what went in.
enum Deflate {
    static func file(_ url: URL, prefix: Data, suffix: Data, to output: URL) throws -> (crc: UInt32, size: UInt64) {
        guard FileManager.default.createFile(atPath: output.path, contents: nil) else {
            throw SwiftEngineError.failure(String(localized: "impossible d’écrire un fichier temporaire", bundle: .module))
        }
        let writer = try FileHandle(forWritingTo: output)
        defer { try? writer.close() }
        let filter = try OutputFilter(.compress, using: .zlib) { data in
            if let data { try writer.write(contentsOf: data) }
        }
        var crc = CRC32()
        var size: UInt64 = 0
        func feed(_ data: Data) throws {
            guard !data.isEmpty else { return }
            crc.update(data)
            size += UInt64(data.count)
            try filter.write(data)
        }
        try feed(prefix)
        let reader = try FileHandle(forReadingFrom: url)
        defer { try? reader.close() }
        while let chunk = try reader.read(upToCount: 1 << 20), !chunk.isEmpty {
            try feed(chunk)
        }
        try feed(suffix)
        try filter.finalize()
        return (crc.value, size)
    }
}

/// A `.gz` file written as data comes, for `mongodump --gzip` folders.
public final class GzipFileWriter {
    private let handle: FileHandle
    private var filter: OutputFilter!
    private var crc = CRC32()
    private var size: UInt32 = 0

    public init(url: URL) throws {
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
            throw SwiftEngineError.failure(String(localized: "impossible d’écrire \(url.lastPathComponent)", bundle: .module))
        }
        handle = try FileHandle(forWritingTo: url)
        // Magic, deflate, no flags, no time, no extra flags, unknown OS.
        try handle.write(contentsOf: Data([0x1F, 0x8B, 8, 0, 0, 0, 0, 0, 0, 255]))
        let handle = handle
        filter = try OutputFilter(.compress, using: .zlib) { data in
            if let data { try handle.write(contentsOf: data) }
        }
    }

    public func write(_ data: Data) throws {
        crc.update(data)
        size = size &+ UInt32(truncatingIfNeeded: data.count)
        try filter.write(data)
    }

    public func close() throws {
        try filter.finalize()
        var trailer = Data()
        trailer.append(le32: crc.value)
        trailer.append(le32: size)
        try handle.write(contentsOf: trailer)
        try handle.close()
    }
}

struct CRC32 {
    private static let table: [UInt32] = (0..<256).map { index in
        var value = UInt32(index)
        for _ in 0..<8 { value = value & 1 == 1 ? 0xEDB8_8320 ^ (value >> 1) : value >> 1 }
        return value
    }

    private var state: UInt32 = 0xFFFF_FFFF

    var value: UInt32 { state ^ 0xFFFF_FFFF }

    mutating func update(_ data: Data) {
        var state = self.state
        data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            for byte in bytes {
                state = Self.table[Int((state ^ UInt32(byte)) & 0xFF)] ^ (state >> 8)
            }
        }
        self.state = state
    }
}

private extension Data {
    mutating func append(le16 value: UInt16) {
        Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
    }

    mutating func append(le32 value: UInt32) {
        Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
    }
}
