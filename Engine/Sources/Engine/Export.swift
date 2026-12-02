import BSON
import Foundation

public struct DocumentExporter {
    public enum Format: Equatable {
        case json(canonical: Bool)
        /// One document per line, as `mongoexport` writes them.
        case jsonLines(canonical: Bool)
        case csv(fields: [String], separator: String = ",")
        /// The rows of one worksheet, as SpreadsheetML; `XLSXPackage` wraps them into a workbook.
        case xlsx(fields: [String])
        /// Each document's BSON, one after the other: the `.bson` file of `mongodump`.
        case bson
    }

    let format: Format
    private var written = 0

    public init(format: Format) {
        self.format = format
    }

    init(params: [String: Any]) throws {
        let canonical = params["canonical"] as? Bool == true
        let fields = (params["fields"] as? [Any])?.compactMap { $0 as? String }.filter { !$0.isEmpty } ?? []
        switch params["format"] as? String {
        case "json", nil:
            self.init(format: .json(canonical: canonical))
        case "jsonl":
            self.init(format: .jsonLines(canonical: canonical))
        case "csv":
            guard !fields.isEmpty else { throw SwiftEngineError.failure(String(localized: "aucun champ à exporter", bundle: .module)) }
            let separator = params["separator"] as? String ?? ","
            guard [",", ";", "\t"].contains(separator) else {
                throw SwiftEngineError.failure(String(localized: "séparateur inconnu", bundle: .module))
            }
            self.init(format: .csv(fields: fields, separator: separator))
        case "xlsx":
            guard !fields.isEmpty else { throw SwiftEngineError.failure(String(localized: "aucun champ à exporter", bundle: .module)) }
            self.init(format: .xlsx(fields: fields))
        case "bson":
            self.init(format: .bson)
        case let other?:
            throw SwiftEngineError.failure(String(localized: "format inconnu : \(other)", bundle: .module))
        }
    }

    /// Whether the format needs a list of fields, found in the first documents when none is given.
    static func needsFields(_ params: [String: Any]) -> Bool {
        ["csv", "xlsx"].contains(params["format"] as? String ?? "")
    }

    /// Excel stops at 1 048 576 rows, the header included.
    public static let xlsxRowLimit = 1_048_575

    public var isFull: Bool {
        if case .xlsx = format { return written >= Self.xlsxRowLimit }
        return false
    }

    public var header: String {
        switch format {
        case .json: return "["
        case .jsonLines, .bson: return ""
        case .csv(let fields, let separator): return fields.map { Self.csvCell($0, separator) }.joined(separator: separator) + "\r\n"
        case .xlsx(let fields): return XLSXSheet.row(1, fields.map { .text($0) }, style: XLSXSheet.headerStyle)
        }
    }

    public mutating func row(_ document: Document) -> String {
        defer { written += 1 }
        switch format {
        case .json(let canonical):
            return (written == 0 ? "\n" : ",\n") + EJSON.text(from: document, canonical: canonical)
        case .jsonLines(let canonical):
            return EJSON.text(from: document, canonical: canonical) + "\n"
        case .csv(let fields, let separator):
            return fields.map { Self.csvCell(Self.cellText(Self.value(at: $0, in: document)), separator) }.joined(separator: separator) + "\r\n"
        case .xlsx(let fields):
            return XLSXSheet.row(written + 2, fields.map { XLSXSheet.cell(Self.value(at: $0, in: document)) })
        case .bson:
            return ""
        }
    }

    /// The bytes of one document in the file: its text, or its BSON.
    public mutating func rowData(_ document: Document) -> Data {
        if case .bson = format {
            written += 1
            return document.makeData()
        }
        return Data(row(document).utf8)
    }

    public var footer: String {
        switch format {
        case .json: return written == 0 ? "]\n" : "\n]\n"
        case .jsonLines, .csv, .xlsx, .bson: return ""
        }
    }

    /// The paths of `documents`, subdocuments flattened (`address.city`), arrays kept whole, in the order the
    /// fields first appear: the columns of a CSV or a worksheet when none were chosen.
    public static func fieldPaths(_ documents: [Document]) -> [String] {
        var seen = Set<String>()
        var paths: [String] = []
        func visit(_ document: Document, prefix: String) {
            for pair in document.pairs {
                let path = prefix.isEmpty ? pair.key : "\(prefix).\(pair.key)"
                if let child = pair.value as? Document, !child.isArray, !child.keys.isEmpty {
                    visit(child, prefix: path)
                } else if seen.insert(path).inserted {
                    paths.append(path)
                }
            }
        }
        documents.forEach { visit($0, prefix: "") }
        if let index = paths.firstIndex(of: "_id"), index > 0 {
            paths.remove(at: index)
            paths.insert("_id", at: 0)
        }
        return paths
    }

    /// The value at a path: `a.b` is first the key "a.b" itself (a key may hold a dot), then `b` inside `a`;
    /// the same at each level.
    static func value(at path: String, in document: Document) -> Primitive? {
        value(at: path[...], in: document as Primitive)
    }

    private static func value(at path: Substring, in current: Primitive) -> Primitive? {
        guard let container = current as? Document else { return nil }
        func child(_ key: Substring) -> Primitive? {
            if container.isArray {
                guard let index = Int(key), container.values.indices.contains(index) else { return nil }
                return container.values[index]
            }
            return container[String(key)]
        }
        if let whole = child(path) { return whole }
        var dot = path.firstIndex(of: ".")
        while let found = dot {
            if let head = child(path[..<found]), let value = value(at: path[path.index(after: found)...], in: head) {
                return value
            }
            dot = path[path.index(after: found)...].firstIndex(of: ".")
        }
        return nil
    }

    static func cellText(_ value: Primitive?) -> String {
        switch value {
        case nil, is Null: return ""
        case let value as String: return value
        case let value as Bool: return value ? "true" : "false"
        case let value as Int32: return String(value)
        case let value as Int: return String(value)
        case let value as Double: return value.isFinite ? "\(value)" : (value.isNaN ? "NaN" : (value < 0 ? "-Infinity" : "Infinity"))
        case let value as ObjectId: return value.hexString
        case let value as Date:
            let object = EJSON.object(from: ["d": value])["d"] as? [String: Any]
            return object?["$date"] as? String ?? EJSON.text(fromValue: value, canonical: false)
        case let value as Decimal128:
            let object = EJSON.object(from: ["d": value])["d"] as? [String: Any]
            return object?["$numberDecimal"] as? String ?? ""
        case let value?: return EJSON.text(fromValue: value, canonical: false)
        }
    }

    static func csvCell(_ text: String, _ separator: String = ",") -> String {
        // Scalars, not Characters: "\r\n" is one Character, equal to neither "\r" nor "\n".
        let special = Set((separator + "\"\r\n").unicodeScalars)
        guard text.unicodeScalars.contains(where: special.contains) else { return text }
        return "\"" + text.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }
}
