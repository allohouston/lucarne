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

    mutating func skipWhitespace() {
        while index < chars.count, chars[index].isWhitespace { index += 1 }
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
        case "-", "0"..."9": return try parseNumber()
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
        if chars[index] == "-" { index += 1 }
        while index < chars.count, chars[index].isNumber || "+-.eE".contains(chars[index]) { index += 1 }
        let text = String(chars[start..<index])
        if let int = Int(text) { return int }
        if let double = Double(text), double.isFinite { return double }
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
                guard options.allSatisfy({ "gimsuy".contains($0) }) else { throw fail("invalid regex options '\(options)'") }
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

    // MARK: - Words: literals and helper calls

    private mutating func parseWord() throws -> Any {
        let start = index
        var name = readIdentifier()
        guard !name.isEmpty else { throw fail("unexpected character '\(chars[index])'") }
        switch name {
        case "true": return true
        case "false": return false
        case "null": return NSNull()
        case "new":
            skipWhitespace()
            name = readIdentifier()
        default: break
        }
        guard consumeIf("(") else { throw fail("unknown identifier '\(name)'", at: start) }
        let argument = try parseCallArgument()
        try consume(")")
        return try makeHelper(name, argument: argument, at: start)
    }

    /// Helpers take zero or one argument (a string or a number).
    private mutating func parseCallArgument() throws -> Any? {
        skipWhitespace()
        if chars[safe: index] == ")" { return nil }
        return try parseValue()
    }

    private func makeHelper(_ name: String, argument: Any?, at position: Int) throws -> Any {
        switch name {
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
    private func isoDate(_ argument: Any?, at position: Int) throws -> String {
        let milliseconds: Int64?
        switch argument {
        case let value as Int: milliseconds = Int64(value)
        case let text as String: milliseconds = EJSON.parseISO(text)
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
