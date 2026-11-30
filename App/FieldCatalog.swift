import Engine
import Foundation

/// A field of a collection and how many sampled documents hold each type.
struct FieldInfo: Equatable {
    let path: String
    var types: [String: Int]

    var dominantType: String? { SchemaAnalysis.dominantType(types) }
    var kind: ValueKind { ValueKind(typeName: dominantType) }
}

/// What the builder offers for a field: its operators and its value editor.
enum ValueKind: Equatable {
    case text, number, date, objectId, bool, array, other

    init(typeName: String?) {
        switch typeName {
        case "string": self = .text
        case "int", "long", "double", "decimal": self = .number
        case "date", "timestamp": self = .date
        case "objectId": self = .objectId
        case "bool": self = .bool
        case "array": self = .array
        default: self = .other
        }
    }

    init(value: MongoValue) {
        self.init(typeName: FieldCatalog.typeName(value))
    }
}

/// The where the builder's queries go, read when it needs them.
struct BuilderContext {
    let engine: AppEngine
    let connection: String
    let database: String
    let collection: String
    /// A read-only or production favorite: nothing runs on its own (the live count waits for a click).
    let isProtected: Bool
    /// The documents of the page on screen.
    let documents: [[String: Any]]

    var key: String { [connection, database, collection].joined(separator: "\u{1e}") }
}

/// The fields of each collection: a sample read once (`schema.sample`), completed by the page on screen.
final class FieldCatalog {
    private var sampled: [String: [FieldInfo]] = [:]
    private var pending: Set<String> = []

    /// The known fields, in their order; a first call for a collection reads its sample and calls `onUpdate` once done.
    func fields(_ context: BuilderContext, onUpdate: @escaping () -> Void) -> [FieldInfo] {
        let key = context.key
        if sampled[key] == nil, !pending.contains(key) {
            pending.insert(key)
            let params: [String: Any] = [
                "connection": context.connection, "database": context.database, "collection": context.collection,
                "size": 200, "maxTimeMS": 2000,
            ]
            context.engine.request(method: "schema.sample", params: params) { [weak self] result in
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.pending.remove(key)
                    let reply = (try? result.get()) as? [String: Any]
                    let types = reply?["fields"] as? [String: [String: Int]] ?? [:]
                    let order = reply?["order"] as? [String] ?? types.keys.sorted()
                    self.sampled[key] = order.map { FieldInfo(path: $0, types: types[$0] ?? [:]) }
                    onUpdate()
                }
            }
        }
        var fields = sampled[key] ?? []
        var index = Dictionary(uniqueKeysWithValues: fields.enumerated().map { ($1.path, $0) })
        for (path, type) in Self.pageFields(context.documents) {
            if let at = index[path] {
                if fields[at].types.isEmpty { fields[at].types[type] = 1 }
            } else {
                index[path] = fields.count
                fields.append(FieldInfo(path: path, types: [type: 1]))
            }
        }
        return fields
    }

    func forget(_ context: BuilderContext) {
        sampled[context.key] = nil
    }

    /// The paths of the documents on screen, nested ones in dot notation, with the type of their first value.
    static func pageFields(_ documents: [[String: Any]]) -> [(String, String)] {
        var order: [(String, String)] = []
        var seen: Set<String> = []
        func visit(_ object: MongoObject, prefix: String) {
            for (key, value) in object.pairs {
                let path = prefix.isEmpty ? key : prefix + "." + key
                if seen.insert(path).inserted { order.append((path, typeName(value))) }
                switch value {
                case .object(let child): visit(child, prefix: path)
                case .array(let elements):
                    for case .object(let child) in elements { visit(child, prefix: path) }
                default: break
                }
            }
        }
        for document in documents.prefix(200) {
            if case .object(let object) = MongoValue(any: document) { visit(object, prefix: "") }
        }
        return order
    }

    /// The type names of `schema.sample`.
    static func typeName(_ value: MongoValue) -> String {
        switch value {
        case .string: return "string"
        case .int(let number): return Int32(exactly: number) == nil ? "long" : "int"
        case .int32: return "int"
        case .int64: return "long"
        case .double: return "double"
        case .decimal: return "decimal"
        case .bool: return "bool"
        case .null: return "null"
        case .date: return "date"
        case .objectId: return "objectId"
        case .regex: return "regex"
        case .uuid: return "binary"
        case .array: return "array"
        case .object: return "object"
        }
    }
}
