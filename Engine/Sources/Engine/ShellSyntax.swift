import BSON
import Foundation

/// Parses MongoDB shell syntax (unquoted keys, single quotes, regex literals,
/// `ObjectId(...)`, `ISODate(...)`, ...) into an EJSON relaxed dictionary.
public enum ShellSyntax {
    public enum Error: Swift.Error, Equatable {
        case syntax(String, position: Int)
    }

    /// A top-level object is returned as is. A bare `ObjectId("...")` becomes `{ _id: ... }`.
    public static func parse(_ text: String) throws -> [String: Any] {
        var parser = Parser(Array(text))
        parser.skipWhitespace()
        let startsWithObjectId = parser.hasPrefix("ObjectId")
        let value = try parser.parseValue()
        parser.skipWhitespace()
        guard parser.atEnd else { throw parser.fail("unexpected trailing characters") }
        if startsWithObjectId { return ["_id": value] }
        if let object = value as? [String: Any] { return object }
        throw parser.fail("expected an object", at: 0)
    }

    /// The top-level pairs of an object in the order they are written, for what depends on it (index keys, sort).
    public static func parsePairs(_ text: String) throws -> [(key: String, value: Any)] {
        try parseOrdered(text).pairs
    }

    /// Like `parse`, with every object an `OrderedObject` that keeps its keys in the order they are written.
    public static func parseOrdered(_ text: String) throws -> OrderedObject {
        var parser = Parser(Array(text), ordered: true)
        parser.skipWhitespace()
        let startsWithObjectId = parser.hasPrefix("ObjectId")
        let value = try parser.parseValue()
        parser.skipWhitespace()
        guard parser.atEnd else { throw parser.fail("unexpected trailing characters") }
        if startsWithObjectId { return OrderedObject([("_id", value)]) }
        if let object = value as? OrderedObject { return object }
        throw parser.fail("expected an object", at: 0)
    }

    /// A top-level array, `[ { $match: … }, … ]` for an aggregation pipeline, its objects ordered.
    public static func parseArray(_ text: String) throws -> [Any] {
        var parser = Parser(Array(text), ordered: true)
        parser.skipWhitespace()
        guard parser.hasPrefix("[") else { throw parser.fail("expected an array") }
        let value = try parser.parseValue()
        parser.skipWhitespace()
        guard parser.atEnd else { throw parser.fail("unexpected trailing characters") }
        return value as? [Any] ?? []
    }
}

private struct Parser {
    private let chars: [Character]
    private var index = 0
    /// Objects come out as `OrderedObject` instead of dictionaries.
    private let ordered: Bool

    init(_ chars: [Character], ordered: Bool = false) {
        self.chars = chars
        self.ordered = ordered
    }

    var atEnd: Bool { index >= chars.count }

    func fail(_ message: String, at position: Int? = nil) -> ShellSyntax.Error {
        .syntax(message, position: position ?? index)
    }

    func hasPrefix(_ prefix: String) -> Bool {
        let expected = Array(prefix)
        return index + expected.count <= chars.count && Array(chars[index..<index + expected.count]) == expected
    }

    /// Spaces, line breaks and `// …` comments.
    mutating func skipWhitespace() {
        while index < chars.count {
            if chars[index].isWhitespace {
                index += 1
            } else if chars[index] == "/", chars[safe: index + 1] == "/" {
                while index < chars.count, !chars[index].isNewline { index += 1 }
            } else {
                return
            }
        }
    }

    private mutating func consume(_ char: Character) throws {
        skipWhitespace()
        guard index < chars.count, chars[index] == char else { throw fail("expected '\(char)'") }
        index += 1
    }

    private mutating func consumeIf(_ char: Character) -> Bool {
        skipWhitespace()
        guard index < chars.count, chars[index] == char else { return false }
        index += 1
        return true
    }

    // MARK: - Values

    mutating func parseValue() throws -> Any {
        skipWhitespace()
        guard let char = chars[safe: index] else { throw fail("unexpected end of input") }
        switch char {
        case "{": return ordered ? try parseOrderedObject() : try parseObject()
        case "[": return try parseArray()
        case "\"", "'": return try parseString()
        case "/": return try parseRegex()
        case "-", ".", "0"..."9": return try parseNumber()
        default: return try parseWord()
        }
    }

    private mutating func parseObject() throws -> [String: Any] {
        try consume("{")
        var object: [String: Any] = [:]
        if consumeIf("}") { return object }
        while true {
            let key = try parseKey()
            try consume(":")
            object[key] = try parseValue()
            if consumeIf("}") { return object }
            try consume(",")
            if consumeIf("}") { return object }  // trailing comma
        }
    }

    private mutating func parseOrderedObject() throws -> OrderedObject {
        try consume("{")
        var object = OrderedObject()
        if consumeIf("}") { return object }
        while true {
            let key = try parseKey()
            try consume(":")
            object[key] = try parseValue()
            if consumeIf("}") { return object }
            try consume(",")
            if consumeIf("}") { return object }  // trailing comma
        }
    }

    private mutating func parseArray() throws -> [Any] {
        try consume("[")
        var array: [Any] = []
        if consumeIf("]") { return array }
        while true {
            array.append(try parseValue())
            if consumeIf("]") { return array }
            try consume(",")
            if consumeIf("]") { return array }  // trailing comma
        }
    }

    private mutating func parseKey() throws -> String {
        skipWhitespace()
        guard let char = chars[safe: index] else { throw fail("unexpected end of input") }
        if char == "\"" || char == "'" { return try parseString() }
        var word = readIdentifier()
        guard !word.isEmpty else { throw fail("expected a key") }
        // A dotted path, `address.city`, is written without quotes in the shell.
        while chars[safe: index] == ".", chars[safe: index + 1].map({ $0.isLetter || $0.isNumber || $0 == "_" }) == true {
            index += 1
            word += "." + readIdentifier()
        }
        return word
    }

    private mutating func readIdentifier() -> String {
        let start = index
        while index < chars.count, chars[index].isLetter || chars[index].isNumber || chars[index] == "_" || chars[index] == "$" {
            index += 1
        }
        return String(chars[start..<index])
    }

    private mutating func parseString() throws -> String {
        let start = index
        let quote = chars[index]
        index += 1
        var result = ""
        while index < chars.count {
            let char = chars[index]
            index += 1
            if char == quote { return result }
            guard char == "\\" else {
                result.append(char)
                continue
            }
            guard let escaped = chars[safe: index] else { break }
            index += 1
            switch escaped {
            case "n": result.append("\n")
            case "t": result.append("\t")
            case "r": result.append("\r")
            case "b": result.append("\u{08}")
            case "f": result.append("\u{0C}")
            case "u":
                guard index + 4 <= chars.count,
                      let code = UInt32(String(chars[index..<index + 4]), radix: 16),
                      let scalar = Unicode.Scalar(code) else { throw fail("invalid \\u escape") }
                result.unicodeScalars.append(scalar)
                index += 4
            default: result.append(escaped)
            }
        }
        throw fail("unterminated string", at: start)
    }

    private mutating func parseNumber() throws -> Any {
        let start = index
        if chars[index] == "-" {
            index += 1
            skipWhitespace()
            if hasPrefix("Infinity") {
                index += "Infinity".count
                return -Double.infinity
            }
        }
        while index < chars.count, chars[index].isNumber || "+-.eE".contains(chars[index]) { index += 1 }
        let text = String(chars[start..<index])
        if let int = Int(text) { return int }
        // `.5` and `-.5` too, as JavaScript reads them.
        let digits = text.hasPrefix("-.") ? "-0" + text.dropFirst() : text.hasPrefix(".") ? "0" + text : text
        if let double = Double(digits), double.isFinite { return double }
        throw fail("invalid number '\(text)'", at: start)
    }

    private mutating func parseRegex() throws -> [String: Any] {
        let start = index
        index += 1
        var pattern = ""
        var inClass = false
        while index < chars.count {
            let char = chars[index]
            index += 1
            if char == "/" && !inClass {
                let options = readIdentifier()
                try checkRegexOptions(options, at: start)
                return ["$regularExpression": ["pattern": pattern, "options": options]]
            }
            if char == "[" { inClass = true }
            if char == "]" { inClass = false }
            pattern.append(char)
            if char == "\\", let next = chars[safe: index] {
                pattern.append(next)
                index += 1
            }
        }
        throw fail("unterminated regex", at: start)
    }

    /// i, m, s, x and u, as MongoDB takes them; `g` and `y` only make sense in JavaScript, said so.
    private func checkRegexOptions(_ options: String, at position: Int) throws {
        if let wrong = options.first(where: { $0 == "g" || $0 == "y" }) {
            let flag = String(wrong)
            throw fail(String(localized: "option de regex « \(flag) » non prise en charge par MongoDB : utilisez i, m, s, x ou u", bundle: .module), at: position)
        }
        guard options.allSatisfy(ShellSyntax.regexOptions.contains) else {
            throw fail(String(localized: "options de regex invalides « \(options) » : utilisez i, m, s, x ou u", bundle: .module), at: position)
        }
    }

    // MARK: - Words: literals and helper calls

    private mutating func parseWord() throws -> Any {
        let start = index
        var name = readIdentifier()
        guard !name.isEmpty else { throw fail("unexpected character '\(chars[index])'") }
        switch name {
        case "true": return true
        case "false": return false
        case "null": return NSNull()
        case "Infinity": return Double.infinity
        case "NaN": return Double.nan
        case "new":
            skipWhitespace()
            name = readIdentifier()
        default: break
        }
        guard consumeIf("(") else { throw fail("unknown identifier '\(name)'", at: start) }
        let arguments = try parseCallArguments()
        switch name {
        case "Timestamp", "BinData", "RegExp":
            return try makeHelper(name, arguments: arguments, at: start)
        default:
            guard arguments.count <= 1 else { throw fail("\(name) expects one argument", at: start) }
            return try makeHelper(name, argument: arguments.first, at: start)
        }
    }

    /// The arguments of a helper call, up to its closing parenthesis.
    private mutating func parseCallArguments() throws -> [Any] {
        var arguments: [Any] = []
        if consumeIf(")") { return arguments }
        while true {
            arguments.append(try parseValue())
            if consumeIf(")") { return arguments }
            try consume(",")
        }
    }

    /// The helpers of several arguments: `Timestamp(t, i)`, `BinData(subtype, "base64")`, `RegExp("…", "flags")`.
    private func makeHelper(_ name: String, arguments: [Any], at position: Int) throws -> Any {
        switch name {
        case "Timestamp":
            guard arguments.count == 2, let t = arguments[0] as? Int, let i = arguments[1] as? Int,
                  UInt32(exactly: t) != nil, UInt32(exactly: i) != nil else {
                throw fail("Timestamp expects two 32-bit unsigned integers", at: position)
            }
            return ["$timestamp": ["t": t, "i": i]]
        case "BinData":
            guard arguments.count == 2, let subType = arguments[0] as? Int, (0 ... 255).contains(subType),
                  let base64 = arguments[1] as? String, Data(base64Encoded: base64) != nil else {
                throw fail("BinData expects a subtype (0 to 255) and a base64 string", at: position)
            }
            return ["$binary": ["base64": base64, "subType": String(format: "%02x", subType)]]
        default:
            guard (1 ... 2).contains(arguments.count), let pattern = arguments[0] as? String else {
                throw fail("RegExp expects a pattern string and its flags", at: position)
            }
            let options = arguments.count == 2 ? arguments[1] as? String : ""
            guard let options else { throw fail("RegExp expects a pattern string and its flags", at: position) }
            try checkRegexOptions(options, at: position)
            return ["$regularExpression": ["pattern": pattern, "options": options]]
        }
    }

    private func makeHelper(_ name: String, argument: Any?, at position: Int) throws -> Any {
        switch name {
        case "MinKey":
            guard argument == nil else { throw fail("MinKey takes no argument", at: position) }
            return ["$minKey": 1]
        case "MaxKey":
            guard argument == nil else { throw fail("MaxKey takes no argument", at: position) }
            return ["$maxKey": 1]
        case "ObjectId":
            guard let hex = argument as? String, hex.count == 24, hex.allSatisfy(\.isHexDigit) else {
                throw fail("ObjectId expects 24 hex characters", at: position)
            }
            return ["$oid": hex]
        case "ISODate", "Date":
            return ["$date": try isoDate(argument, at: position)]
        case "NumberLong", "Long":
            guard let text = integerText(argument), Int64(text) != nil else {
                throw fail("NumberLong expects a 64-bit integer", at: position)
            }
            return ["$numberLong": text]
        case "NumberInt", "Int32":
            guard let text = integerText(argument), Int32(text) != nil else {
                throw fail("NumberInt expects a 32-bit integer", at: position)
            }
            return ["$numberInt": text]
        case "NumberDecimal", "Decimal128":
            guard let text = argument as? String, Double(text) != nil else {
                throw fail("NumberDecimal expects a numeric string", at: position)
            }
            return ["$numberDecimal": text]
        case "Double":
            // mongosh writes a double that holds a whole number as `Double(5)`.
            if let value = argument as? Int { return Double(value) }
            if let value = argument as? Double { return value }
            guard let text = argument as? String, let value = Double(text), value.isFinite else {
                throw fail("Double expects a number", at: position)
            }
            return value
        case "UUID":
            guard let text = argument as? String, UUID(uuidString: text) != nil else {
                throw fail("UUID expects a valid UUID string", at: position)
            }
            return ["$uuid": text.lowercased()]
        default:
            throw fail("unknown function '\(name)'", at: position)
        }
    }

    private func integerText(_ argument: Any?) -> String? {
        if let text = argument as? String { return text }
        if let int = argument as? Int { return String(int) }
        return nil
    }

    /// Pure calendar arithmetic, as EJSON reads `$date`: no drift of a millisecond through `Date`.
    /// No argument is now. `2024-01-15 10:00:00`, with a space, is read as UTC; an impossible date is refused.
    private func isoDate(_ argument: Any?, at position: Int) throws -> String {
        let milliseconds: Int64?
        switch argument {
        case nil: milliseconds = EJSON.milliseconds(of: Date())
        case let value as Int: milliseconds = Int64(value)
        case let text as String:
            var text = text.trimmingCharacters(in: .whitespaces)
            if text.count > 10, text[text.index(text.startIndex, offsetBy: 10)] == " " {
                text.replaceSubrange(text.index(text.startIndex, offsetBy: 10) ... text.index(text.startIndex, offsetBy: 10), with: "T")
            }
            milliseconds = EJSON.parseISO(text)
        default: milliseconds = nil
        }
        guard let milliseconds else { throw fail("invalid date", at: position) }
        return EJSON.isoText(milliseconds: milliseconds)
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}

// MARK: - BSON -> shell text

extension ShellSyntax {
    /// The document in mongosh syntax, its keys in order, indented by two spaces, every type written so that
    /// `parseOrdered` reads it back the same: `NumberLong("5")`, `3.0`, `NumberDecimal("…")`, `ISODate("…")`,
    /// `ObjectId("…")`, `UUID("…")`, `BinData(…)`, `Timestamp(…)`, `/…/i`, `MinKey()`. An Int32 is a plain number.
    public static func text(from document: Document) -> String {
        var output = ""
        write(document, indent: 0, to: &output)
        return output
    }

    private static func write(_ value: Primitive, indent: Int, to output: inout String) {
        switch value {
        case let document as Document:
            let opening = document.isArray ? "[" : "{"
            let closing = document.isArray ? "]" : "}"
            guard !document.isEmpty else { return output += opening + closing }
            output += opening + "\n"
            let pad = String(repeating: "  ", count: indent + 1)
            let pairs = Array(document.pairs)
            for (index, pair) in pairs.enumerated() {
                output += pad
                if !document.isArray {
                    output += (MongoQueryText.isIdentifier(pair.key) ? pair.key : EJSON.quoted(pair.key)) + ": "
                }
                write(pair.value, indent: indent + 1, to: &output)
                output += index < pairs.count - 1 ? ",\n" : "\n"
            }
            output += String(repeating: "  ", count: indent) + closing
        default:
            output += scalarText(value)
        }
    }

    static func scalarText(_ value: Primitive) -> String {
        switch value {
        case let value as String: return EJSON.quoted(value)
        case let value as Bool: return value ? "true" : "false"
        case let value as Int32: return String(value)
        case let value as Int: return "NumberLong(\"\(value)\")"
        case let value as Double:
            if value.isNaN { return "NaN" }
            if value.isInfinite { return value < 0 ? "-Infinity" : "Infinity" }
            return EJSON.doubleText(value)
        case let value as Decimal128: return "NumberDecimal(\(EJSON.quoted(EJSON.decimalText(value))))"
        case let value as Date:
            let milliseconds = EJSON.milliseconds(of: value)
            guard EJSON.shellDateRange.contains(milliseconds) else { return "{ $date: { $numberLong: \"\(milliseconds)\" } }" }
            return "ISODate(\"\(EJSON.isoText(milliseconds: milliseconds))\")"
        case let value as ObjectId: return "ObjectId(\"\(value.hexString)\")"
        case let value as Binary:
            let byte = EJSON.subTypeByte(value.subType)
            if byte == 4, value.data.count == 16 {
                let uuid = value.data.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
                return "UUID(\"\(uuid.uuidString.lowercased())\")"
            }
            return "BinData(\(byte), \"\(value.data.base64EncodedString())\")"
        case let value as RegularExpression:
            if regexLiteralFits(pattern: value.pattern, options: value.options) { return "/\(value.pattern)/\(value.options)" }
            return "RegExp(\(EJSON.quoted(value.pattern)), \(EJSON.quoted(value.options)))"
        case is Null: return "null"
        case let value as Timestamp:
            return "Timestamp(\(UInt32(bitPattern: value.timestamp)), \(UInt32(bitPattern: value.increment)))"
        case is MinKey: return "MinKey()"
        case is MaxKey: return "MaxKey()"
        case let value as JavaScriptCode: return "{ $code: \(EJSON.quoted(value.code)) }"
        case let value as JavaScriptCodeWithScope:
            var scope = ""
            write(value.scope, indent: 0, to: &scope)
            return "{ $code: \(EJSON.quoted(value.code)), $scope: \(scope.replacingOccurrences(of: "\n", with: " ")) }"
        default:
            return EJSON.quoted(String(describing: value))
        }
    }

    /// The options the parser takes in a regex literal or `RegExp(…)`: `g` and `y` mean nothing to MongoDB.
    static let regexOptions: Set<Character> = ["i", "m", "s", "x", "u"]

    /// `/…/i` reads back as the same pattern only if it has no bare `/`, no line break and no trailing lone `\`.
    static func regexLiteralFits(pattern: String, options: String) -> Bool {
        guard !pattern.isEmpty, !pattern.hasPrefix("*"), options.allSatisfy(regexOptions.contains) else { return false }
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
}
