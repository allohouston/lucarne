import BSON
import Foundation

/// Turns documents into the text of an export file, one document at a time: a JSON array in relaxed or canonical
/// Extended JSON, or CSV with chosen fields, subdocuments flattened to `a.b` paths.
public struct DocumentExporter {
    public enum Format: Equatable {
        case json(canonical: Bool)
        case csv(fields: [String])
    }

    let format: Format
    private var written = 0

    public init(format: Format) {
        self.format = format
    }

    /// `format`: "json" (with `canonical`) or "csv" (with a non-empty `fields`).
    init(params: [String: Any]) throws {
        switch params["format"] as? String {
        case "json", nil:
            self.init(format: .json(canonical: params["canonical"] as? Bool == true))
        case "csv":
            let fields = (params["fields"] as? [Any])?.compactMap { $0 as? String }.filter { !$0.isEmpty } ?? []
            guard !fields.isEmpty else { throw SwiftEngineError.failure(String(localized: "aucun champ à exporter", bundle: .module)) }
            self.init(format: .csv(fields: fields))
        case let other?:
            throw SwiftEngineError.failure(String(localized: "format inconnu : \(other)", bundle: .module))
        }
    }

    public var header: String {
        switch format {
        case .json: return "["
        case .csv(let fields): return fields.map(Self.csvCell).joined(separator: ",") + "\r\n"
        }
    }

    public mutating func row(_ document: Document) -> String {
        defer { written += 1 }
        switch format {
        case .json(let canonical):
            return (written == 0 ? "\n" : ",\n") + EJSON.text(from: document, canonical: canonical)
        case .csv(let fields):
            return fields.map { Self.csvCell(Self.cellText(Self.value(at: $0, in: document))) }.joined(separator: ",") + "\r\n"
        }
    }

    public var footer: String {
        switch format {
        case .json: return written == 0 ? "]\n" : "\n]\n"
        case .csv: return ""
        }
    }

    /// The value at a dotted path; a numeric segment steps into an array.
    static func value(at path: String, in document: Document) -> Primitive? {
        var current: Primitive? = document
        for segment in path.split(separator: ".", omittingEmptySubsequences: false).map(String.init) {
            guard let container = current as? Document else { return nil }
            if container.isArray {
                guard let index = Int(segment), container.values.indices.contains(index) else { return nil }
                current = container.values[index]
            } else {
                current = container[segment]
            }
        }
        return current
    }

    /// What a spreadsheet reads best: plain text and numbers, ISO dates, ObjectId as hex,
    /// Extended JSON for what remains (arrays, subdocuments not flattened, binary…). Missing and null are empty.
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

    static func csvCell(_ text: String) -> String {
        guard text.contains(where: { $0 == "," || $0 == "\"" || $0 == "\n" || $0 == "\r" }) else { return text }
        return "\"" + text.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }
}
