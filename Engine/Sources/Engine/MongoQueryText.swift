import Foundation

/// A query value with its BSON type and, for an object, its keys in order: what the query builder edits,
/// formats and reads back. A plain integer (`5`) and a double (`5.0`) stay apart.
public indirect enum MongoValue: Equatable {
    case string(String)
    /// A plain integer, as the shell writes it: Int32 on the wire when it fits, else Int64.
    case int(Int)
    /// `NumberInt(…)`.
    case int32(Int32)
    /// `NumberLong(…)`.
    case int64(Int64)
    case double(Double)
    /// `NumberDecimal("…")`, its text kept as written.
    case decimal(String)
    case bool(Bool)
    case null
    /// Milliseconds since 1970, UTC.
    case date(Int64)
    case objectId(String)
    case regex(pattern: String, options: String)
    case uuid(String)
    case array([MongoValue])
    case object(MongoObject)
}

/// An object whose keys keep their order.
public struct MongoObject: Equatable {
    public var pairs: [(key: String, value: MongoValue)]

    public init(_ pairs: [(key: String, value: MongoValue)] = []) {
        self.pairs = pairs
    }

    public var isEmpty: Bool { pairs.isEmpty }
    public var count: Int { pairs.count }
    public var keys: [String] { pairs.map(\.key) }

    public subscript(key: String) -> MongoValue? {
        pairs.first { $0.key == key }?.value
    }

    public static func == (lhs: MongoObject, rhs: MongoObject) -> Bool {
        lhs.pairs.count == rhs.pairs.count && zip(lhs.pairs, rhs.pairs).allSatisfy { $0.key == $1.key && $0.value == $1.value }
    }
}

/// A find as the shell writes it: `db.c.find(filter, projection).sort(sort).limit(n)`.
public struct MongoQuery: Equatable {
    public var filter: MongoObject
    public var projection: MongoObject?
    public var sort: MongoObject?
    public var limit: Int?

    public init(filter: MongoObject = MongoObject(), projection: MongoObject? = nil, sort: MongoObject? = nil, limit: Int? = nil) {
        self.filter = filter
        self.projection = projection
        self.sort = sort
        self.limit = limit
    }

    /// Projection, sort or limit given: the text needs the `find(…)` form.
    public var hasOptions: Bool { projection != nil || sort != nil || limit != nil }
}

// MARK: - From and to relaxed Extended JSON

extension MongoValue {
    /// What `ShellSyntax`, `JSONSerialization` or the engine give (relaxed Extended JSON, objects ordered or
    /// not): a type wrapper such as `{ $oid: … }` becomes its type. A dictionary's keys are taken sorted.
    public init(any value: Any) {
        if Swift.type(of: value) is AnyObject.Type, let number = value as? NSNumber, !(value is String) {
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                self = .bool(number.boolValue)
            } else if CFNumberIsFloatType(number) {
                self = Self.finite(number.doubleValue)
            } else {
                self = .int(Int(number.int64Value))
            }
            return
        }
        switch value {
        case let text as String: self = .string(text)
        case let flag as Bool: self = .bool(flag)
        case let number as Int: self = .int(number)
        case let number as Int32: self = .int32(number)
        case let number as Int64: self = .int64(number)
        case let number as Double: self = Self.finite(number)
        case is NSNull: self = .null
        case let array as [Any]: self = .array(array.map(MongoValue.init(any:)))
        case let object as OrderedObject: self = Self.object(object.pairs.map { ($0.key, $0.value) })
        case let object as [String: Any]: self = Self.object(object.keys.sorted().map { ($0, object[$0]!) })
        default: self = .string(String(describing: value))
        }
    }

    /// A double that is not finite has no literal: it stays `{ $numberDouble: "NaN" }`.
    private static func finite(_ value: Double) -> MongoValue {
        value.isFinite ? .double(value) : .object(MongoObject([("$numberDouble", .string(value.isNaN ? "NaN" : (value < 0 ? "-Infinity" : "Infinity")))]))
    }

    private static func object(_ pairs: [(String, Any)]) -> MongoValue {
        if let typed = wrapper(pairs) { return typed }
        return .object(MongoObject(pairs.map { ($0.0, MongoValue(any: $0.1)) }))
    }

    /// `{ $oid: "…" }`, `{ $date: … }`, `{ $numberLong: "…" }`…: exactly the wrapper's keys, with a valid value.
    private static func wrapper(_ pairs: [(String, Any)]) -> MongoValue? {
        guard let (key, value) = pairs.first else { return nil }
        func inner(_ value: Any) -> [String: Any]? {
            (value as? OrderedObject)?.dictionary ?? value as? [String: Any]
        }
        if pairs.count == 1 {
            switch key {
            case "$oid":
                guard let hex = value as? String, hex.count == 24, hex.allSatisfy(\.isHexDigit) else { return nil }
                return .objectId(hex)
            case "$date":
                if let text = value as? String { return EJSON.parseISO(text).map(MongoValue.date) }
                if let text = inner(value)?["$numberLong"] as? String, inner(value)?.count == 1 { return Int64(text).map(MongoValue.date) }
                if !(value is Bool), let number = value as? Int { return .date(Int64(number)) }
                return nil
            case "$numberLong":
                return (value as? String).flatMap { Int64($0) }.map(MongoValue.int64)
            case "$numberInt":
                return (value as? String).flatMap { Int32($0) }.map(MongoValue.int32)
            case "$numberDecimal":
                guard let text = value as? String, !text.isEmpty else { return nil }
                return .decimal(text)
            case "$numberDouble":
                guard let text = value as? String, let number = Double(text), number.isFinite else { return nil }
                return .double(number)
            case "$uuid":
                guard let text = value as? String, UUID(uuidString: text) != nil else { return nil }
                return .uuid(text)
            case "$regularExpression":
                guard let object = inner(value), let pattern = object["pattern"] as? String,
                      Set(object.keys).isSubset(of: ["pattern", "options"]) else { return nil }
                return .regex(pattern: pattern, options: object["options"] as? String ?? "")
            default:
                return nil
            }
        }
        return nil
    }

    /// Relaxed Extended JSON for the engine: objects as `OrderedObject`, types as their wrappers.
    public var any: Any {
        switch self {
        case .string(let text): return text
        case .int(let number): return number
        case .int32(let number): return ["$numberInt": String(number)]
        case .int64(let number): return ["$numberLong": String(number)]
        case .double(let number): return number
        case .decimal(let text): return ["$numberDecimal": text]
        case .bool(let flag): return flag
        case .null: return NSNull()
        case .date(let milliseconds):
            guard EJSON.shellDateRange.contains(milliseconds) else { return ["$date": ["$numberLong": String(milliseconds)]] }
            return ["$date": EJSON.isoText(milliseconds: milliseconds)]
        case .objectId(let hex): return ["$oid": hex]
        case .regex(let pattern, let options): return ["$regularExpression": ["pattern": pattern, "options": options]]
        case .uuid(let text): return ["$uuid": text]
        case .array(let values): return values.map(\.any)
        case .object(let object): return object.any
        }
    }
}

extension MongoObject {
    public init(any object: OrderedObject) {
        self.init(object.pairs.map { ($0.key, MongoValue(any: $0.value)) })
    }

    public var any: OrderedObject {
        OrderedObject(pairs.map { ($0.key, $0.value.any) })
    }
}

extension EJSON {
    /// Years 0 to 9999: what an ISO date can write.
    static let shellDateRange: ClosedRange<Int64> = -62_167_219_200_000 ... 253_402_300_799_999

    /// `2025-06-01T19:00:00.000Z`, the milliseconds always written, as mongosh does.
    static func isoText(milliseconds: Int64) -> String {
        let (days, rest) = milliseconds.quotientAndRemainder(dividingBy: 86_400_000)
        let (day, time) = rest < 0 ? (days - 1, Int(rest + 86_400_000)) : (days, Int(rest))
        let (year, month, dayOfMonth) = civil(fromDays: day)
        return String(
            format: "%04d-%02d-%02dT%02d:%02d:%02d.%03dZ",
            year, month, dayOfMonth, time / 3_600_000, time / 60_000 % 60, time / 1000 % 60, time % 1000
        )
    }
}

// MARK: - Text

/// Writes a query as the shell, mongosh or Extended JSON do, and reads back any of these forms.
public enum MongoQueryText {
    public enum Style: Equatable {
        /// Indented, `ObjectId("…")`, `ISODate("…")`.
        case shell
        /// The same on one line.
        case shellCompact
        /// `db.c.find({…}, {…}).sort({…}).limit(n)`, on one line.
        case mongosh(collection: String)
        /// Indented, `$oid`, `$date`, `$numberLong`, every key quoted.
        case extendedJSON
    }

    public enum Error: Swift.Error, Equatable {
        case syntax(String)
    }

    /// A filter, or any object (a projection, a sort).
    public static func format(_ object: MongoObject, style: Style) -> String {
        if case .mongosh = style { return format(MongoQuery(filter: object), style: style) }
        return render(.object(object), json: style.isExtendedJSON, indented: style.isIndented).text
    }

    /// One value, on one line.
    public static func format(_ value: MongoValue, style: Style) -> String {
        render(value, json: style.isExtendedJSON, indented: false, top: false).text
    }

    /// The filter alone when nothing else is set; else the `find(…)` form (`db.c.find(…)` in the mongosh style).
    public static func format(_ query: MongoQuery, style: Style) -> String {
        layout(query, style: style).text
    }

    /// The text of `format(query, style:)` and where its filter starts in it, in UTF-16 units.
    public static func layout(_ query: MongoQuery, style: Style) -> (text: String, filterStart: Int) {
        let json = style.isExtendedJSON
        let prefix: String
        switch style {
        case .mongosh(let collection):
            prefix = collectionAccess(collection) + ".find("
        default:
            guard query.hasOptions else { return (render(.object(query.filter), json: json, indented: style.isIndented).text, 0) }
            prefix = "find("
        }
        var text = prefix + render(.object(query.filter), json: json, indented: style.isIndented).text
        if let projection = query.projection { text += ", " + render(.object(projection), json: json, indented: false).text }
        text += ")"
        if let sort = query.sort { text += ".sort(" + render(.object(sort), json: json, indented: false).text + ")" }
        if let limit = query.limit { text += ".limit(\(limit))" }
        return (text, prefix.utf16.count)
    }

    private static func collectionAccess(_ name: String) -> String {
        let plain = !name.isEmpty && name.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { isIdentifier(String($0)) }
        return plain ? "db." + name : "db.getCollection(" + EJSON.quoted(name) + ")"
    }

    // MARK: Writing

    /// Text and where each pair or array element sits in it (UTF-16 offsets), by its path of indices from the top.
    struct Rendered {
        var text = ""
        var ranges: [[Int]: Range<Int>] = [:]

        mutating func append(_ string: String) {
            text += string
        }

        mutating func append(_ other: Rendered, under path: [Int]) {
            let offset = text.utf16.count
            for (key, range) in other.ranges {
                ranges[path + key] = (range.lowerBound + offset) ..< (range.upperBound + offset)
            }
            text += other.text
        }

        mutating func mark(_ path: [Int], from start: Int) {
            ranges[path] = start ..< text.utf16.count
        }
    }

    /// A nested object or array this short stays on one line in the indented styles.
    private static let inlineWidth = 64

    static func render(_ value: MongoValue, json: Bool, indented: Bool, top: Bool = true, indent: Int = 0) -> Rendered {
        switch value {
        case .object(let object):
            if object.isEmpty { return Rendered(text: "{}") }
            let compact = renderObjectInline(object, json: json)
            guard indented, top || compact.text.count > inlineWidth || compact.text.contains("\n") else { return compact }
            var out = Rendered()
            out.append("{\n")
            let pad = String(repeating: "  ", count: indent + 1)
            for (index, pair) in object.pairs.enumerated() {
                out.append(pad)
                let start = out.text.utf16.count
                out.append(key(pair.key, json: json) + ": ")
                out.append(render(pair.value, json: json, indented: true, top: false, indent: indent + 1), under: [index])
                out.mark([index], from: start)
                out.append(index < object.count - 1 ? ",\n" : "\n")
            }
            out.append(String(repeating: "  ", count: indent) + "}")
            return out
        case .array(let values):
            if values.isEmpty { return Rendered(text: "[]") }
            let compact = renderArrayInline(values, json: json)
            guard indented, compact.text.count > inlineWidth || compact.text.contains("\n") else { return compact }
            var out = Rendered()
            out.append("[\n")
            let pad = String(repeating: "  ", count: indent + 1)
            for (index, element) in values.enumerated() {
                out.append(pad)
                let start = out.text.utf16.count
                out.append(render(element, json: json, indented: true, top: false, indent: indent + 1), under: [index])
                out.mark([index], from: start)
                out.append(index < values.count - 1 ? ",\n" : "\n")
            }
            out.append(String(repeating: "  ", count: indent) + "]")
            return out
        default:
            return Rendered(text: json ? extendedScalar(value) : shellScalar(value))
        }
    }

    private static func renderObjectInline(_ object: MongoObject, json: Bool) -> Rendered {
        var out = Rendered()
        out.append("{ ")
        for (index, pair) in object.pairs.enumerated() {
            if index > 0 { out.append(", ") }
            let start = out.text.utf16.count
            out.append(key(pair.key, json: json) + ": ")
            out.append(render(pair.value, json: json, indented: false, top: false), under: [index])
            out.mark([index], from: start)
        }
        out.append(" }")
        return out
    }

    private static func renderArrayInline(_ values: [MongoValue], json: Bool) -> Rendered {
        var out = Rendered()
        out.append("[")
        for (index, element) in values.enumerated() {
            if index > 0 { out.append(", ") }
            let start = out.text.utf16.count
            out.append(render(element, json: json, indented: false, top: false), under: [index])
            out.mark([index], from: start)
        }
        out.append("]")
        return out
    }

    private static func key(_ key: String, json: Bool) -> String {
        !json && isIdentifier(key) ? key : EJSON.quoted(key)
    }

    /// A JavaScript identifier: written without quotes. A dotted path keeps its quotes, as JavaScript needs.
    static func isIdentifier(_ text: String) -> Bool {
        guard let first = text.unicodeScalars.first, first.isASCII, first == "_" || first == "$" || CharacterSet.letters.contains(first) else {
            return false
        }
        return text.unicodeScalars.allSatisfy { $0.isASCII && ($0 == "_" || $0 == "$" || CharacterSet.alphanumerics.contains($0)) }
    }

    private static let maxSafeInteger: Int64 = 9_007_199_254_740_991

    static func shellScalar(_ value: MongoValue) -> String {
        switch value {
        case .string(let text): return EJSON.quoted(text)
        case .int(let number): return String(number)
        case .int32(let number): return "NumberInt(\(number))"
        case .int64(let number): return abs(number) > maxSafeInteger ? "NumberLong(\"\(number)\")" : "NumberLong(\(number))"
        case .double(let number): return EJSON.doubleText(number)
        case .decimal(let text): return "NumberDecimal(\(EJSON.quoted(text)))"
        case .bool(let flag): return flag ? "true" : "false"
        case .null: return "null"
        case .date(let milliseconds):
            guard EJSON.shellDateRange.contains(milliseconds) else { return "{ $date: { $numberLong: \"\(milliseconds)\" } }" }
            return "ISODate(\"\(EJSON.isoText(milliseconds: milliseconds))\")"
        case .objectId(let hex): return "ObjectId(\"\(hex)\")"
        case .regex(let pattern, let options):
            if regexLiteralFits(pattern: pattern, options: options) { return "/\(pattern)/\(options)" }
            return "{ $regularExpression: { pattern: \(EJSON.quoted(pattern)), options: \(EJSON.quoted(options)) } }"
        case .uuid(let text): return "UUID(\(EJSON.quoted(text)))"
        case .array, .object: return ""
        }
    }

    static func extendedScalar(_ value: MongoValue) -> String {
        func wrapper(_ key: String, _ text: String) -> String { "{ \"\(key)\": \(EJSON.quoted(text)) }" }
        switch value {
        case .int32(let number): return wrapper("$numberInt", String(number))
        case .int64(let number): return wrapper("$numberLong", String(number))
        case .decimal(let text): return wrapper("$numberDecimal", text)
        case .date(let milliseconds):
            guard EJSON.shellDateRange.contains(milliseconds) else { return "{ \"$date\": { \"$numberLong\": \"\(milliseconds)\" } }" }
            return wrapper("$date", EJSON.isoText(milliseconds: milliseconds))
        case .objectId(let hex): return wrapper("$oid", hex)
        case .regex(let pattern, let options):
            return "{ \"$regularExpression\": { \"pattern\": \(EJSON.quoted(pattern)), \"options\": \(EJSON.quoted(options)) } }"
        case .uuid(let text): return wrapper("$uuid", text)
        default: return shellScalar(value)
        }
    }

    /// `/…/i` reads back as the same pattern only if it has no bare `/`, no line break and no trailing lone `\`,
    /// and options the shell knows.
    private static func regexLiteralFits(pattern: String, options: String) -> Bool {
        guard !pattern.isEmpty, options.allSatisfy({ "gimsuy".contains($0) }) else { return false }
        var escaped = false
        for character in pattern {
            if character == "\n" || character == "\r" { return false }
            if escaped {
                escaped = false
            } else if character == "\\" {
                escaped = true
            } else if character == "/" {
                return false
            }
        }
        return !escaped
    }

    // MARK: Reading

    /// A filter alone (shell syntax, JSON or Extended JSON, or a bare `ObjectId("…")` for `{ _id: … }`), or a
    /// `db.c.find(…)` / `db.getCollection("c").find(…)` / `find(…)` chained with `.projection`, `.sort` and `.limit`.
    public static func parse(_ text: String) throws -> MongoQuery {
        var trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasSuffix(";") { trimmed = String(trimmed.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines) }
        if trimmed.isEmpty { return MongoQuery() }
        if trimmed.hasPrefix("db.") || trimmed.hasPrefix("find(") || trimmed.hasPrefix(".find(") {
            return try parseChain(Array(trimmed))
        }
        return MongoQuery(filter: try object(trimmed))
    }

    private static func object(_ text: String) throws -> MongoObject {
        do {
            return MongoObject(any: try ShellSyntax.parseOrdered(text))
        } catch ShellSyntax.Error.syntax(let message, let position) {
            throw Error.syntax("\(message) (position \(position))")
        }
    }

    private static func parseChain(_ chars: [Character]) throws -> MongoQuery {
        var index = 0
        func skipSpace() {
            while index < chars.count, chars[index].isWhitespace { index += 1 }
        }
        func starts(_ word: String) -> Bool {
            let expected = Array(word)
            return index + expected.count <= chars.count && Array(chars[index ..< index + expected.count]) == expected
        }
        // `db.name.` or `db.getCollection("name").`: the collection is not part of the query.
        if starts("db.") {
            index += 3
            if starts("getCollection(") {
                index += "getCollection".count
                index = try closing(chars, from: index) + 1
                guard index < chars.count, chars[index] == "." else { throw Error.syntax("expected .find(") }
            } else {
                let rest = String(chars[index...])
                guard let found = rest.range(of: ".find(") else { throw Error.syntax("expected .find(") }
                index += rest.distance(from: rest.startIndex, to: found.lowerBound)
            }
        }
        var query = MongoQuery()
        var sawFind = false
        while true {
            skipSpace()
            if index >= chars.count { break }
            if chars[index] == "." { index += 1 }
            skipSpace()
            let nameStart = index
            while index < chars.count, chars[index].isLetter { index += 1 }
            let name = String(chars[nameStart ..< index])
            skipSpace()
            guard index < chars.count, chars[index] == "(" else { throw Error.syntax("expected ( after \(name)") }
            let end = try closing(chars, from: index)
            let arguments = try splitArguments(Array(chars[index + 1 ..< end]))
            index = end + 1
            switch name {
            case "find" where !sawFind:
                sawFind = true
                guard arguments.count <= 2 else { throw Error.syntax("find takes a filter and a projection") }
                if let filter = arguments.first { query.filter = try object(filter) }
                if arguments.count == 2 { query.projection = try object(arguments[1]) }
            case "projection", "project":
                guard sawFind, arguments.count == 1 else { throw Error.syntax("projection takes an object") }
                query.projection = try object(arguments[0])
            case "sort":
                guard sawFind, arguments.count == 1 else { throw Error.syntax("sort takes an object") }
                query.sort = try object(arguments[0])
            case "limit":
                guard sawFind, arguments.count == 1, let limit = Int(arguments[0].trimmingCharacters(in: .whitespaces)) else {
                    throw Error.syntax("limit takes a number")
                }
                query.limit = limit
            case "toArray", "pretty":
                guard sawFind, arguments.isEmpty else { throw Error.syntax("\(name) takes no argument") }
            default:
                throw Error.syntax("unsupported \(name)(…)")
            }
        }
        guard sawFind else { throw Error.syntax("expected find(…)") }
        return query
    }

    /// The index of the `)` that closes the `(` at `open`, skipping strings and regex literals.
    private static func closing(_ chars: [Character], from open: Int) throws -> Int {
        var depth = 0
        var index = open
        var previous: Character = "("
        while index < chars.count {
            let char = chars[index]
            switch char {
            case "\"", "'":
                index = try endOfString(chars, from: index)
            case "/" where "([{,:".contains(previous):
                index = try endOfRegex(chars, from: index)
            case "(", "[", "{":
                depth += 1
            case ")", "]", "}":
                depth -= 1
                if depth == 0 {
                    guard char == ")" else { throw Error.syntax("unbalanced brackets") }
                    return index
                }
            default:
                break
            }
            if !chars[index].isWhitespace { previous = chars[index] }
            index += 1
        }
        throw Error.syntax("missing )")
    }

    private static func endOfString(_ chars: [Character], from start: Int) throws -> Int {
        let quote = chars[start]
        var index = start + 1
        while index < chars.count {
            if chars[index] == "\\" {
                index += 2
                continue
            }
            if chars[index] == quote { return index }
            index += 1
        }
        throw Error.syntax("unterminated string")
    }

    private static func endOfRegex(_ chars: [Character], from start: Int) throws -> Int {
        var index = start + 1
        var inClass = false
        while index < chars.count {
            switch chars[index] {
            case "\\": index += 1
            case "[": inClass = true
            case "]": inClass = false
            case "/" where !inClass: return index
            default: break
            }
            index += 1
        }
        throw Error.syntax("unterminated regex")
    }

    /// The arguments between the brackets, split on the commas of the top level.
    private static func splitArguments(_ chars: [Character]) throws -> [String] {
        var arguments: [String] = []
        var depth = 0
        var start = 0
        var index = 0
        var previous: Character = "("
        while index < chars.count {
            let char = chars[index]
            switch char {
            case "\"", "'": index = try endOfString(chars, from: index)
            case "/" where "([{,:".contains(previous): index = try endOfRegex(chars, from: index)
            case "(", "[", "{": depth += 1
            case ")", "]", "}": depth -= 1
            case "," where depth == 0:
                arguments.append(String(chars[start ..< index]))
                start = index + 1
            default: break
            }
            if !chars[index].isWhitespace { previous = chars[index] }
            index += 1
        }
        let last = String(chars[start...])
        if !last.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !arguments.isEmpty { arguments.append(last) }
        return arguments
    }
}

extension MongoQueryText.Style {
    var isExtendedJSON: Bool { self == .extendedJSON }
    var isIndented: Bool { self == .shell || self == .extendedJSON }
}
