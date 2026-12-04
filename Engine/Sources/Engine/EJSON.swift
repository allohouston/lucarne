import BSON
import Foundation
import NIOCore

/// Conversion between relaxed Extended JSON (`[String: Any]`) and BSON `Document`.
///
/// Relaxed, non-legacy Extended JSON, as js-bson 6 `EJSON.serialize` / `EJSON.deserialize` produce it.
public enum EJSON {
    public struct Failure: Error, CustomStringConvertible {
        public let description: String
    }

    /// Dictionary keys are visited in sorted order: `[String: Any]` carries no key order.
    public static func document(from object: [String: Any]) throws -> Document {
        try makeDocument(from: object)
    }

    /// Keys kept in the given order, for what depends on it: a sort, a projection, a pipeline stage.
    public static func document(from object: OrderedObject) throws -> Document {
        guard let document = try primitive(from: object) as? Document, !document.isArray else {
            throw Failure(description: "expected an object")
        }
        return document
    }

    public static func object(from document: Document) -> [String: Any] {
        var result: [String: Any] = [:]
        for pair in document.pairs {
            result[pair.key] = serialize(pair.value)
        }
        return result
    }

    // MARK: - BSON -> EJSON

    private static func serialize(_ primitive: Primitive) -> Any {
        switch primitive {
        case let value as String:
            return value
        case let value as Bool:
            return value
        case let value as Int32:
            return Int(value)
        case let value as Int:
            // js-bson relaxed turns Int64 into a JS number; keep it native only when lossless.
            return abs(value) <= maxSafeInteger ? value : ["$numberLong": String(value)]
        case let value as Double:
            if value.isFinite { return value }
            return ["$numberDouble": value.isNaN ? "NaN" : (value < 0 ? "-Infinity" : "Infinity")]
        case let value as Date:
            return dateObject(milliseconds: milliseconds(of: value))
        case let value as ObjectId:
            return ["$oid": value.hexString]
        case let value as Binary:
            return [
                "$binary": [
                    "base64": value.data.base64EncodedString(),
                    "subType": String(format: "%02x", subTypeByte(value.subType)),
                ],
            ]
        case let value as Decimal128:
            let (high, low) = decimal128Bits(value)
            return ["$numberDecimal": decimal128String(high: high, low: low)]
        case let value as RegularExpression:
            return ["$regularExpression": ["pattern": value.pattern, "options": value.options]]
        case is Null:
            return NSNull()
        case let value as Timestamp:
            return ["$timestamp": ["t": Int(UInt32(bitPattern: value.timestamp)), "i": Int(UInt32(bitPattern: value.increment))]]
        case is MinKey:
            return ["$minKey": 1]
        case is MaxKey:
            return ["$maxKey": 1]
        case let value as JavaScriptCode:
            return ["$code": value.code]
        case let value as JavaScriptCodeWithScope:
            return ["$code": value.code, "$scope": object(from: value.scope)]
        case let value as Document:
            return value.isArray ? value.values.map(serialize) : object(from: value)
        default:
            return String(describing: primitive)
        }
    }

    // MARK: - EJSON -> BSON

    private static func makeDocument(from object: [String: Any]) throws -> Document {
        var document = Document()
        for key in object.keys.sorted() {
            document[key] = try primitive(from: object[key]!)
        }
        return document
    }

    private static func primitive(from value: Any) throws -> Primitive {
        if Swift.type(of: value) is AnyObject.Type, let number = value as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return number.boolValue }
            if CFNumberIsFloatType(number) { return number.doubleValue }
            return integer(number.int64Value)
        }
        switch value {
        case is NSNull: return Null()
        case let value as String: return value
        case let value as Bool: return value
        case let value as Int: return integer(Int64(value))
        case let value as Int32: return value
        case let value as Int64: return integer(value)
        case let value as Double: return value
        case let value as Float: return Double(value)
        case let value as Date: return value
        case let value as Data: return binary(value, subType: .generic)
        case let value as [Any]:
            var document = Document(isArray: true)
            for element in value { document.append(try primitive(from: element)) }
            return document
        case let value as [String: Any]:
            return try primitive(fromObject: value)
        case let value as OrderedObject:
            // A type wrapper (`{ $oid: … }`) is read as before; any other object keeps its key order.
            let plain = try primitive(fromObject: value.dictionary)
            guard let document = plain as? Document, !document.isArray else { return plain }
            var ordered = Document()
            for (key, element) in value.pairs { ordered[key] = try primitive(from: element) }
            return ordered
        default:
            throw Failure(description: "unsupported value \(value)")
        }
    }

    private static func primitive(fromObject object: [String: Any]) throws -> Primitive {
        // js-bson ignores `$` keys whose value is null.
        func has(_ key: String) -> Bool {
            guard let value = object[key] else { return false }
            return !(value is NSNull)
        }

        if let undefined = object["$undefined"], !(undefined is NSNull), isTruthy(undefined) {
            return Null()
        }
        if has("$oid") {
            guard let hex = object["$oid"] as? String, let oid = ObjectId(hex) else {
                throw Failure(description: "invalid $oid")
            }
            return oid
        }
        if has("$binary") { return try binary(from: object) }
        if has("$uuid") {
            guard let text = object["$uuid"] as? String, let uuid = UUID(uuidString: text) else {
                throw Failure(description: "invalid $uuid")
            }
            return binary(withUnsafeBytes(of: uuid.uuid) { Data($0) }, subType: .uuid)
        }
        if has("$numberInt") {
            guard let text = object["$numberInt"] as? String, let value = Int32(text) else {
                throw Failure(description: "invalid $numberInt")
            }
            return value
        }
        if has("$numberDecimal") {
            guard let text = object["$numberDecimal"] as? String else {
                throw Failure(description: "invalid $numberDecimal")
            }
            let (high, low) = try decimal128Bits(fromString: text)
            return makeDecimal128(high: high, low: low)
        }
        if has("$numberDouble") {
            guard let text = object["$numberDouble"] as? String else {
                throw Failure(description: "invalid $numberDouble")
            }
            switch text {
            case "NaN": return Double.nan
            case "Infinity": return Double.infinity
            case "-Infinity": return -Double.infinity
            default:
                guard let value = Double(text) else { throw Failure(description: "invalid $numberDouble") }
                return value
            }
        }
        if has("$numberLong") {
            guard let text = object["$numberLong"] as? String, let value = Int64(text) else {
                throw Failure(description: "invalid $numberLong")
            }
            return Int(value)
        }
        if has("$minKey") { return MinKey() }
        if has("$maxKey") { return MaxKey() }
        if has("$regex"), let pattern = object["$regex"] as? String {
            let options = object["$options"] as? String ?? ""
            return RegularExpression(pattern: pattern, options: String(options.sorted()))
        }
        if has("$regularExpression") {
            guard let inner = object["$regularExpression"] as? [String: Any],
                  let pattern = inner["pattern"] as? String else {
                throw Failure(description: "invalid $regularExpression")
            }
            let options = inner["options"] as? String ?? ""
            return RegularExpression(pattern: pattern, options: String(options.sorted()))
        }
        if has("$timestamp") {
            guard let inner = object["$timestamp"] as? [String: Any],
                  let t = int64(from: inner["t"]), let i = int64(from: inner["i"]) else {
                throw Failure(description: "invalid $timestamp")
            }
            return Timestamp(
                increment: Int32(bitPattern: UInt32(truncatingIfNeeded: i)),
                timestamp: Int32(bitPattern: UInt32(truncatingIfNeeded: t))
            )
        }
        if has("$date") { return try date(from: object["$date"]!) }
        if has("$code"), let code = object["$code"] as? String {
            if let scope = object["$scope"] as? [String: Any] {
                return JavaScriptCodeWithScope(code, scope: try makeDocument(from: scope))
            }
            return JavaScriptCode(code)
        }
        return try makeDocument(from: object)
    }

    private static func integer(_ value: Int64) -> Primitive {
        if let narrow = Int32(exactly: value) { return narrow }
        return Int(value)
    }

    private static func int64(from value: Any?) -> Int64? {
        switch value {
        case let value as Int: return Int64(value)
        case let value as Int64: return value
        case let value as Int32: return Int64(value)
        case let value as Double: return Int64(exactly: value)
        case let value as NSNumber: return value.int64Value
        default: return nil
        }
    }

    private static func isTruthy(_ value: Any) -> Bool {
        if let flag = value as? Bool { return flag }
        if let number = value as? NSNumber { return number.doubleValue != 0 }
        if let text = value as? String { return !text.isEmpty }
        return true
    }

    // MARK: - Binary

    private static func binary(_ data: Data, subType: Binary.SubType) -> Binary {
        Binary(subType: subType, buffer: ByteBuffer(bytes: [UInt8](data)))
    }

    private static func binary(from object: [String: Any]) throws -> Binary {
        guard let inner = object["$binary"] as? [String: Any],
              let base64 = inner["base64"] as? String,
              let data = Data(base64Encoded: base64) else {
            throw Failure(description: "invalid $binary")
        }
        var byte: UInt8 = 0
        if let hex = inner["subType"] as? String, !hex.isEmpty {
            guard let parsed = UInt8(hex, radix: 16) else { throw Failure(description: "invalid $binary subType") }
            byte = parsed
        }
        let subType: Binary.SubType
        switch byte {
        case 0x00: subType = .generic
        case 0x01: subType = .function
        case 0x04: subType = .uuid
        case 0x05: subType = .md5
        default: subType = .userDefined(byte)
        }
        return binary(data, subType: subType)
    }

    static func subTypeByte(_ subType: Binary.SubType) -> UInt8 {
        switch subType {
        case .generic: return 0x00
        case .function: return 0x01
        case .uuid: return 0x04
        case .md5: return 0x05
        case .userDefined(let byte): return byte
        }
    }

    // MARK: - Dates

    /// js-bson only writes the ISO form for years 1970 to 9999.
    private static let isoRange: Range<Int64> = 0 ..< 253_402_318_800_000

    static func milliseconds(of date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1000).rounded())
    }

    private static func dateObject(milliseconds ms: Int64) -> [String: Any] {
        guard isoRange.contains(ms) else { return ["$date": ["$numberLong": String(ms)]] }
        let days = ms / 86_400_000
        let rest = Int(ms % 86_400_000)
        let (year, month, day) = civil(fromDays: days)
        var text = String(
            format: "%04d-%02d-%02dT%02d:%02d:%02d",
            year, month, day, rest / 3_600_000, rest / 60_000 % 60, rest / 1000 % 60
        )
        // js-bson drops the milliseconds when they are zero.
        if ms % 1000 != 0 { text += String(format: ".%03d", Int(ms % 1000)) }
        return ["$date": text + "Z"]
    }

    private static func date(from value: Any) throws -> Date {
        var ms: Int64?
        switch value {
        case let text as String:
            ms = parseISO(text)
        case let wrapper as [String: Any]:
            if let text = wrapper["$numberLong"] as? String { ms = Int64(text) }
        default:
            ms = int64(from: value)
        }
        guard let ms else { throw Failure(description: "invalid $date") }
        // Document stores `Int(date.timeIntervalSince1970 * 1000)` (truncated): step up until it round-trips.
        var date = Date(timeIntervalSince1970: Double(ms) / 1000)
        while Int64(date.timeIntervalSince1970 * 1000) < ms {
            date = Date(timeIntervalSince1970: date.timeIntervalSince1970.nextUp)
        }
        return date
    }

    private static let isoPattern = try! NSRegularExpression(
        pattern: #"^(\d{4})-(\d{2})-(\d{2})(?:T(\d{2}):(\d{2})(?::(\d{2})(?:\.(\d+))?)?(Z|[+-]\d{2}:?\d{2})?)?$"#
    )

    static func parseISO(_ text: String) -> Int64? {
        let range = NSRange(text.startIndex..., in: text)
        guard let match = isoPattern.firstMatch(in: text, range: range) else { return nil }
        func group(_ index: Int) -> String? {
            guard let r = Range(match.range(at: index), in: text) else { return nil }
            return String(text[r])
        }
        guard let year = Int(group(1)!), let month = Int(group(2)!), let day = Int(group(3)!),
              (1 ... 12).contains(month), (1 ... daysInMonth(year, month)).contains(day) else { return nil }
        let hour = Int(group(4) ?? "0")!
        let minute = Int(group(5) ?? "0")!
        let second = Int(group(6) ?? "0")!
        guard hour < 24, minute < 60, second < 60 else { return nil }
        let millis = Int((group(7) ?? "").prefix(3).padding(toLength: 3, withPad: "0", startingAt: 0)) ?? 0
        var offsetMinutes = 0
        if let zone = group(8), zone != "Z" {
            let digits = zone.dropFirst().filter { $0 != ":" }
            let total = Int(digits.prefix(2))! * 60 + Int(digits.suffix(2))!
            offsetMinutes = zone.hasPrefix("-") ? -total : total
        }
        let days = Int64(days(fromCivil: year, month, day))
        let seconds = days * 86_400 + Int64(hour * 3600 + minute * 60 + second - offsetMinutes * 60)
        return seconds * 1000 + Int64(millis)
    }

    /// February 30 is refused rather than read as March 1.
    private static func daysInMonth(_ year: Int, _ month: Int) -> Int {
        switch month {
        case 2: return year % 4 == 0 && (year % 100 != 0 || year % 400 == 0) ? 29 : 28
        case 4, 6, 9, 11: return 30
        default: return 31
        }
    }

    // Howard Hinnant's civil calendar algorithms (proleptic Gregorian, days since 1970-01-01).
    private static func days(fromCivil year: Int, _ month: Int, _ day: Int) -> Int {
        let y = month <= 2 ? year - 1 : year
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let doy = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        return era * 146_097 + doe - 719_468
    }

    static func civil(fromDays days: Int64) -> (Int, Int, Int) {
        let z = Int(days) + 719_468
        let era = (z >= 0 ? z : z - 146_096) / 146_097
        let doe = z - era * 146_097
        let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
        let mp = (5 * doy + 2) / 153
        let day = doy - (153 * mp + 2) / 5 + 1
        let month = mp < 10 ? mp + 3 : mp - 9
        return (yoe + era * 400 + (month <= 2 ? 1 : 0), month, day)
    }

    private static let maxSafeInteger = 9_007_199_254_740_991

    // MARK: - Decimal128
    //
    // BSON's `Decimal128` exposes neither its bits nor an initializer, so they travel through
    // the BSON wire format (type 0x13, 16 bytes little endian: low word then high word).

    /// The decimal's text, as `$numberDecimal` writes it.
    static func decimalText(_ value: Decimal128) -> String {
        let (high, low) = decimal128Bits(value)
        return decimal128String(high: high, low: low)
    }

    private static func decimal128Bits(_ value: Decimal128) -> (high: UInt64, low: UInt64) {
        var document = Document()
        document["x"] = value
        let bytes = [UInt8](document.makeData())
        // length (4) + type (1) + "x\0" (2), then the 16 bytes
        func word(_ offset: Int) -> UInt64 {
            (0 ..< 8).reduce(UInt64(0)) { $0 | UInt64(bytes[offset + $1]) << UInt64(8 * $1) }
        }
        return (word(15), word(7))
    }

    private static func makeDecimal128(high: UInt64, low: UInt64) -> Decimal128 {
        var bytes: [UInt8] = [24, 0, 0, 0, 0x13, 0x78, 0]
        for shift in stride(from: 0, to: 64, by: 8) { bytes.append(UInt8(truncatingIfNeeded: low >> UInt64(shift))) }
        for shift in stride(from: 0, to: 64, by: 8) { bytes.append(UInt8(truncatingIfNeeded: high >> UInt64(shift))) }
        bytes.append(0)
        return Document(bytes: bytes)["x"] as! Decimal128
    }

    private static let decimalBias = 6176

    /// Follows js-bson's `Decimal128.toString()`.
    private static func decimal128String(high: UInt64, low: UInt64) -> String {
        let negative = high >> 63 == 1
        let sign = negative ? "-" : ""
        let special = (high >> 58) & 0x1f
        if special == 0x1f { return "NaN" }
        if special == 0x1e { return sign + "Infinity" }

        var exponent: Int
        var digits: String
        if (high >> 61) & 3 == 3 {
            // Non-canonical form: js-bson reads it as a zero significand.
            exponent = Int((high >> 47) & 0x3fff) - decimalBias
            digits = "0"
        } else {
            exponent = Int((high >> 49) & 0x3fff) - decimalBias
            digits = decimalDigits(high: high & 0x1_ffff_ffff_ffff, low: low)
            if digits.count > 34 { digits = "0" }
        }

        let scientificExponent = digits.count - 1 + exponent
        if scientificExponent >= 34 || scientificExponent <= -7 || exponent > 0 {
            var text = sign + String(digits.prefix(1))
            if digits.count > 1 { text += "." + digits.dropFirst() }
            return text + "E" + (scientificExponent > 0 ? "+" : "") + String(scientificExponent)
        }
        if exponent == 0 { return sign + digits }
        let radix = digits.count + exponent
        if radix > 0 {
            let split = digits.index(digits.startIndex, offsetBy: radix)
            return sign + digits[..<split] + "." + digits[split...]
        }
        return sign + "0." + String(repeating: "0", count: -radix) + digits
    }

    private static func decimalDigits(high: UInt64, low: UInt64) -> String {
        var limbs: [UInt32] = [UInt32(high >> 32), UInt32(high & 0xffff_ffff), UInt32(low >> 32), UInt32(low & 0xffff_ffff)]
        var chunks: [UInt32] = []
        while limbs.contains(where: { $0 != 0 }) {
            var remainder: UInt64 = 0
            for index in limbs.indices {
                let current = remainder << 32 | UInt64(limbs[index])
                limbs[index] = UInt32(current / 1_000_000_000)
                remainder = current % 1_000_000_000
            }
            chunks.append(UInt32(remainder))
        }
        guard let first = chunks.last else { return "0" }
        return String(first) + chunks.dropLast().reversed().map { String(format: "%09d", $0) }.joined()
    }

    /// Follows js-bson's `Decimal128.fromString()`, minus its exponent clamping.
    private static func decimal128Bits(fromString input: String) throws -> (high: UInt64, low: UInt64) {
        let invalid = Failure(description: "invalid $numberDecimal \(input)")
        var text = Substring(input)
        var negative = false
        if text.hasPrefix("-") { negative = true; text = text.dropFirst() } else if text.hasPrefix("+") { text = text.dropFirst() }
        let signBit: UInt64 = negative ? 1 << 63 : 0

        switch text.lowercased() {
        case "nan": return (0x7c00_0000_0000_0000, 0)
        case "inf", "infinity": return (signBit | 0x7800_0000_0000_0000, 0)
        default: break
        }

        var exponent = 0
        var mantissa = text
        if let marker = text.firstIndex(where: { $0 == "e" || $0 == "E" }) {
            guard let parsed = Int(text[text.index(after: marker)...]) else { throw invalid }
            exponent = parsed
            mantissa = text[..<marker]
        }
        let parts = mantissa.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
        guard !parts.isEmpty, parts.count <= 2 else { throw invalid }
        let fraction = parts.count == 2 ? parts[1] : ""
        var digits = String(parts[0] + fraction)
        guard !digits.isEmpty, digits.allSatisfy({ $0 >= "0" && $0 <= "9" }) else { throw invalid }
        exponent -= fraction.count

        while digits.count > 1, digits.hasPrefix("0") { digits.removeFirst() }
        while digits.count > 34, digits.hasSuffix("0") { digits.removeLast(); exponent += 1 }
        let biased = exponent + decimalBias
        guard digits.count <= 34, (0 ... 12_287).contains(biased) else { throw invalid }

        var limbs: [UInt32] = [0, 0, 0, 0]
        for character in digits {
            var carry = UInt64(character.wholeNumberValue!)
            for index in stride(from: 3, through: 0, by: -1) {
                let value = UInt64(limbs[index]) * 10 + carry
                limbs[index] = UInt32(value & 0xffff_ffff)
                carry = value >> 32
            }
        }
        let high = UInt64(limbs[0]) << 32 | UInt64(limbs[1])
        let low = UInt64(limbs[2]) << 32 | UInt64(limbs[3])
        return (signBit | UInt64(biased) << 49 | high, low)
    }
}

// MARK: - Canonical text

/// Canonical Extended JSON as text, in the document's key order: how the journal stored documents
/// before raw BSON. A subdocument whose first key is a wrapper such as `$oid` reads back as that type.
extension EJSON {
    public static func document(fromCanonicalText text: String) throws -> Document {
        var parser = JSONTextParser(bytes: Array(text.utf8))
        let value = try parser.parse()
        guard case .object(let pairs) = value else { throw Failure(description: "canonical text is not an object") }
        return try orderedDocument(pairs)
    }

    private static let wrapperKeys: Set<String> = [
        "$oid", "$binary", "$uuid", "$numberInt", "$numberLong", "$numberDouble", "$numberDecimal", "$date",
        "$regularExpression", "$regex", "$timestamp", "$minKey", "$maxKey", "$code", "$undefined",
    ]

    private static func orderedDocument(_ pairs: [(String, JSONTextValue)]) throws -> Document {
        var document = Document()
        for (key, value) in pairs {
            document[key] = try orderedPrimitive(value)
        }
        return document
    }

    private static func orderedPrimitive(_ value: JSONTextValue) throws -> Primitive {
        switch value {
        case .object(let pairs):
            guard let first = pairs.first?.0, wrapperKeys.contains(first) else { return try orderedDocument(pairs) }
            if first == "$code", case .string(let code)? = pairs.first?.1 {
                if let scope = pairs.first(where: { $0.0 == "$scope" }), case .object(let scopePairs) = scope.1 {
                    return JavaScriptCodeWithScope(code, scope: try orderedDocument(scopePairs))
                }
                return JavaScriptCode(code)
            }
            guard let object = foundationValue(value) as? [String: Any] else { return try orderedDocument(pairs) }
            return try primitive(fromObject: object)
        case .array(let elements):
            var document = Document(isArray: true)
            for element in elements { document.append(try orderedPrimitive(element)) }
            return document
        case .string(let text):
            return text
        case .number(let text):
            if let value = Int64(text) { return integer(value) }
            guard let value = Double(text) else { throw Failure(description: "invalid number \(text)") }
            return value
        case .bool(let flag):
            return flag
        case .null:
            return Null()
        }
    }

    private static func foundationValue(_ value: JSONTextValue) -> Any {
        switch value {
        case .object(let pairs):
            var object: [String: Any] = [:]
            for (key, element) in pairs { object[key] = foundationValue(element) }
            return object
        case .array(let elements):
            return elements.map(foundationValue)
        case .string(let text):
            return text
        case .number(let text):
            if let value = Int(text) { return value }
            return Double(text) ?? 0
        case .bool(let flag):
            return flag
        case .null:
            return NSNull()
        }
    }
}

/// JSON with the object keys in their written order, which `JSONSerialization` drops.
private indirect enum JSONTextValue {
    case object([(String, JSONTextValue)])
    case array([JSONTextValue])
    case string(String)
    case number(String)
    case bool(Bool)
    case null
}

private struct JSONTextParser {
    let bytes: [UInt8]
    var index = 0

    mutating func parse() throws -> JSONTextValue {
        let value = try parseValue()
        skipSpace()
        guard index == bytes.count else { throw failure() }
        return value
    }

    private func failure() -> EJSON.Failure {
        EJSON.Failure(description: "invalid canonical text at byte \(index)")
    }

    private mutating func skipSpace() {
        while index < bytes.count, [0x20, 0x09, 0x0a, 0x0d].contains(bytes[index]) { index += 1 }
    }

    private mutating func consume(_ byte: UInt8) -> Bool {
        skipSpace()
        guard index < bytes.count, bytes[index] == byte else { return false }
        index += 1
        return true
    }

    private mutating func expect(_ byte: UInt8) throws {
        guard consume(byte) else { throw failure() }
    }

    private mutating func parseValue() throws -> JSONTextValue {
        skipSpace()
        guard index < bytes.count else { throw failure() }
        switch bytes[index] {
        case UInt8(ascii: "{"):
            index += 1
            var pairs: [(String, JSONTextValue)] = []
            if consume(UInt8(ascii: "}")) { return .object(pairs) }
            repeat {
                skipSpace()
                let key = try parseString()
                try expect(UInt8(ascii: ":"))
                pairs.append((key, try parseValue()))
            } while consume(UInt8(ascii: ","))
            try expect(UInt8(ascii: "}"))
            return .object(pairs)
        case UInt8(ascii: "["):
            index += 1
            var elements: [JSONTextValue] = []
            if consume(UInt8(ascii: "]")) { return .array(elements) }
            repeat { elements.append(try parseValue()) } while consume(UInt8(ascii: ","))
            try expect(UInt8(ascii: "]"))
            return .array(elements)
        case UInt8(ascii: "\""):
            return .string(try parseString())
        case UInt8(ascii: "t"):
            try literal("true")
            return .bool(true)
        case UInt8(ascii: "f"):
            try literal("false")
            return .bool(false)
        case UInt8(ascii: "n"):
            try literal("null")
            return .null
        default:
            let start = index
            while index < bytes.count, "+-.eE0123456789".utf8.contains(bytes[index]) { index += 1 }
            guard index > start else { throw failure() }
            return .number(String(decoding: bytes[start ..< index], as: UTF8.self))
        }
    }

    private mutating func literal(_ word: String) throws {
        let expected = Array(word.utf8)
        guard bytes.count - index >= expected.count, Array(bytes[index ..< index + expected.count]) == expected else {
            throw failure()
        }
        index += expected.count
    }

    private mutating func parseString() throws -> String {
        guard index < bytes.count, bytes[index] == UInt8(ascii: "\"") else { throw failure() }
        index += 1
        var utf8: [UInt8] = []
        while index < bytes.count {
            let byte = bytes[index]
            index += 1
            if byte == UInt8(ascii: "\"") { return String(decoding: utf8, as: UTF8.self) }
            guard byte == UInt8(ascii: "\\") else {
                utf8.append(byte)
                continue
            }
            guard index < bytes.count else { break }
            let escape = bytes[index]
            index += 1
            switch escape {
            case UInt8(ascii: "\""), UInt8(ascii: "\\"), UInt8(ascii: "/"): utf8.append(escape)
            case UInt8(ascii: "b"): utf8.append(0x08)
            case UInt8(ascii: "f"): utf8.append(0x0c)
            case UInt8(ascii: "n"): utf8.append(0x0a)
            case UInt8(ascii: "r"): utf8.append(0x0d)
            case UInt8(ascii: "t"): utf8.append(0x09)
            case UInt8(ascii: "u"):
                var code = try hex4()
                if (0xd800 ..< 0xdc00).contains(code), bytes[index...].starts(with: Array("\\u".utf8)) {
                    index += 2
                    let low = try hex4()
                    code = 0x10000 + ((code - 0xd800) << 10) + (low - 0xdc00)
                }
                guard let scalar = Unicode.Scalar(code) else { throw failure() }
                utf8.append(contentsOf: Array(String(Character(scalar)).utf8))
            default:
                throw failure()
            }
        }
        throw failure()
    }

    private mutating func hex4() throws -> UInt32 {
        guard bytes.count - index >= 4,
              let code = UInt32(String(decoding: bytes[index ..< index + 4], as: UTF8.self), radix: 16) else {
            throw failure()
        }
        index += 4
        return code
    }
}

/// A JSON object whose keys keep the order they were written in. A repeated key keeps its first place and its last value.
public struct OrderedObject {
    public private(set) var pairs: [(key: String, value: Any)] = []

    public init(_ pairs: [(key: String, value: Any)] = []) {
        for pair in pairs { self[pair.key] = pair.value }
    }

    public var keys: [String] { pairs.map(\.key) }
    public var count: Int { pairs.count }

    public subscript(key: String) -> Any? {
        get { pairs.first { $0.key == key }?.value }
        set {
            if let index = pairs.firstIndex(where: { $0.key == key }) {
                if let newValue { pairs[index].value = newValue } else { pairs.remove(at: index) }
            } else if let newValue {
                pairs.append((key, newValue))
            }
        }
    }

    /// The same object as a dictionary, nested ordered objects included: the order is lost.
    public var dictionary: [String: Any] {
        var result: [String: Any] = [:]
        for (key, value) in pairs { result[key] = Self.plain(value) }
        return result
    }

    private static func plain(_ value: Any) -> Any {
        switch value {
        case let object as OrderedObject: return object.dictionary
        case let array as [Any]: return array.map(plain)
        default: return value
        }
    }
}

// MARK: - BSON -> Extended JSON text

extension EJSON {
    /// The document as Extended JSON text, its keys in BSON order. Canonical keeps every type
    /// (`$numberInt`, `$numberLong`, `$numberDouble`, `$date` in milliseconds); relaxed writes plain numbers and ISO dates.
    public static func text(from document: Document, canonical: Bool) -> String {
        var output = ""
        write(document, canonical: canonical, to: &output)
        return output
    }

    /// One value as Extended JSON text: a CSV cell holding a subdocument or an array.
    static func text(fromValue value: Primitive, canonical: Bool) -> String {
        var output = ""
        write(value, canonical: canonical, to: &output)
        return output
    }

    private static func write(_ value: Primitive, canonical: Bool, to output: inout String) {
        func wrapper(_ key: String, _ text: String) {
            output += "{\"\(key)\":\"\(text)\"}"
        }
        switch value {
        case let value as String:
            output += quoted(value)
        case let value as Bool:
            output += value ? "true" : "false"
        case let value as Int32:
            canonical ? wrapper("$numberInt", String(value)) : (output += String(value))
        case let value as Int:
            canonical || abs(value) > maxSafeInteger ? wrapper("$numberLong", String(value)) : (output += String(value))
        case let value as Double:
            if !value.isFinite {
                wrapper("$numberDouble", value.isNaN ? "NaN" : (value < 0 ? "-Infinity" : "Infinity"))
            } else if canonical {
                wrapper("$numberDouble", doubleText(value))
            } else {
                output += doubleText(value)
            }
        case let value as Date:
            let ms = milliseconds(of: value)
            if canonical || !isoRange.contains(ms) {
                output += "{\"$date\":{\"$numberLong\":\"\(ms)\"}}"
            } else {
                output += "{\"$date\":\(quoted(dateObject(milliseconds: ms)["$date"] as? String ?? ""))}"
            }
        case let value as ObjectId:
            wrapper("$oid", value.hexString)
        case let value as Binary:
            output += "{\"$binary\":{\"base64\":\"\(value.data.base64EncodedString())\",\"subType\":\""
                + String(format: "%02x", subTypeByte(value.subType)) + "\"}}"
        case let value as Decimal128:
            let (high, low) = decimal128Bits(value)
            wrapper("$numberDecimal", decimal128String(high: high, low: low))
        case let value as RegularExpression:
            output += "{\"$regularExpression\":{\"pattern\":\(quoted(value.pattern)),\"options\":\(quoted(value.options))}}"
        case is Null:
            output += "null"
        case let value as Timestamp:
            output += "{\"$timestamp\":{\"t\":\(UInt32(bitPattern: value.timestamp)),\"i\":\(UInt32(bitPattern: value.increment))}}"
        case is MinKey:
            output += "{\"$minKey\":1}"
        case is MaxKey:
            output += "{\"$maxKey\":1}"
        case let value as JavaScriptCode:
            output += "{\"$code\":\(quoted(value.code))}"
        case let value as JavaScriptCodeWithScope:
            output += "{\"$code\":\(quoted(value.code)),\"$scope\":"
            write(value.scope, canonical: canonical, to: &output)
            output += "}"
        case let value as Document:
            if value.isArray {
                output += "["
                for (index, element) in value.values.enumerated() {
                    if index > 0 { output += "," }
                    write(element, canonical: canonical, to: &output)
                }
                output += "]"
            } else {
                output += "{"
                for (index, pair) in value.pairs.enumerated() {
                    if index > 0 { output += "," }
                    output += quoted(pair.key) + ":"
                    write(pair.value, canonical: canonical, to: &output)
                }
                output += "}"
            }
        default:
            output += quoted(String(describing: value))
        }
    }

    /// Shortest text that reads back as the same double, always with a fraction or an exponent: `1.0`, `1e+100`.
    static func doubleText(_ value: Double) -> String {
        let text = "\(value)"
        return text.contains(where: { $0 == "." || $0 == "e" || $0 == "E" }) ? text : text + ".0"
    }

    static func quoted(_ text: String) -> String {
        var output = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": output += "\\\""
            case "\\": output += "\\\\"
            case "\n": output += "\\n"
            case "\r": output += "\\r"
            case "\t": output += "\\t"
            case "\u{08}": output += "\\b"
            case "\u{0C}": output += "\\f"
            // U+0085, U+2028 and U+2029 end a line for some readers: escaped, a document stays on one line (JSON Lines).
            case _ where scalar.value < 0x20 || scalar.value == 0x85 || scalar.value == 0x2028 || scalar.value == 0x2029:
                output += String(format: "\\u%04x", scalar.value)
            default: output.unicodeScalars.append(scalar)
            }
        }
        return output + "\""
    }
}
