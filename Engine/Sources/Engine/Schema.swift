import BSON
import Foundation

/// The fields of a sample of documents: how often each is there, with which types, and a few values.
public enum SchemaAnalysis {
    public struct Field: Equatable {
        public var path: String
        /// Documents of the sample that have the field.
        public var count: Int
        /// Type name to number of documents.
        public var types: [String: Int]
        /// A few distinct values, short, as text.
        public var examples: [String]
    }

    static let exampleLimit = 3
    static let exampleLength = 60

    /// Paths in dot notation, as a query writes them: `address.city`, and `items.sku` for the documents of an
    /// array. A field is counted once per document, whatever the number of array elements that hold it.
    public static func analyze(_ documents: [Document]) -> [Field] {
        var order: [String] = []
        var fields: [String: Field] = [:]
        for document in documents {
            var seen: [String: Set<String>] = [:]
            var values: [String: [Primitive]] = [:]
            func visit(_ document: Document, prefix: String) {
                for pair in document.pairs {
                    let path = prefix.isEmpty ? pair.key : "\(prefix).\(pair.key)"
                    record(path, pair.value)
                    if let child = pair.value as? Document {
                        if child.isArray {
                            for case let element as Document in child.values where !element.isArray {
                                visit(element, prefix: path)
                            }
                        } else {
                            visit(child, prefix: path)
                        }
                    }
                }
            }
            func record(_ path: String, _ value: Primitive) {
                if fields[path] == nil {
                    order.append(path)
                    fields[path] = Field(path: path, count: 0, types: [:], examples: [])
                }
                seen[path, default: []].insert(typeName(value))
                values[path, default: []].append(value)
            }
            visit(document, prefix: "")
            for (path, types) in seen {
                fields[path]?.count += 1
                for type in types { fields[path]?.types[type, default: 0] += 1 }
                guard var field = fields[path], field.examples.count < exampleLimit else { continue }
                for value in values[path] ?? [] where !(value is Document) {
                    let text = example(value)
                    if !text.isEmpty, !field.examples.contains(text), field.examples.count < exampleLimit {
                        field.examples.append(text)
                    }
                }
                fields[path] = field
            }
        }
        return order.compactMap { fields[$0] }
    }

    /// The type most documents have, `null` only when there is no other.
    public static func dominantType(_ types: [String: Int]) -> String? {
        let ranked = types.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
        return ranked.first { $0.key != "null" }?.key ?? ranked.first?.key
    }

    public static func typeName(_ value: Primitive) -> String {
        switch value {
        case is String: return "string"
        case is Int32: return "int"
        case is Int: return "long"
        case is Double: return "double"
        case is Decimal128: return "decimal"
        case is Bool: return "bool"
        case is Date: return "date"
        case is ObjectId: return "objectId"
        case is Null: return "null"
        case is Binary: return "binary"
        case is RegularExpression: return "regex"
        case is Timestamp: return "timestamp"
        case let document as Document: return document.isArray ? "array" : "object"
        default: return "other"
        }
    }

    private static func example(_ value: Primitive) -> String {
        if value is Null { return "" }
        let text = DocumentExporter.cellText(value)
        return text.count > exampleLength ? String(text.prefix(exampleLength)) + "…" : text
    }
}
