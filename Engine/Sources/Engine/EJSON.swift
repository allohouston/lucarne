import BSON
import Foundation
import NIOCore

/// Conversion between relaxed Extended JSON (`[String: Any]`) and BSON `Document`.
///
/// Mirrors what `Sidecar/mongo.ts` does with `EJSON.serialize` / `EJSON.deserialize`
/// (js-bson 6, relaxed, non-legacy).
public enum EJSON {
    public struct Failure: Error, CustomStringConvertible {
        public let description: String
    }

    /// Dictionary keys are visited in sorted order: `[String: Any]` carries no key order.
    public static func document(from object: [String: Any]) throws -> Document {
        try makeDocument(from: object)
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

    private static func subTypeByte(_ subType: Binary.SubType) -> UInt8 {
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

    private static func milliseconds(of date: Date) -> Int64 {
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

    private static func parseISO(_ text: String) -> Int64? {
        let range = NSRange(text.startIndex..., in: text)
        guard let match = isoPattern.firstMatch(in: text, range: range) else { return nil }
        func group(_ index: Int) -> String? {
            guard let r = Range(match.range(at: index), in: text) else { return nil }
            return String(text[r])
        }
        guard let year = Int(group(1)!), let month = Int(group(2)!), let day = Int(group(3)!),
              (1 ... 12).contains(month), (1 ... 31).contains(day) else { return nil }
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

    // Howard Hinnant's civil calendar algorithms (proleptic Gregorian, days since 1970-01-01).
    private static func days(fromCivil year: Int, _ month: Int, _ day: Int) -> Int {
        let y = month <= 2 ? year - 1 : year
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let doy = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        return era * 146_097 + doe - 719_468
    }

    private static func civil(fromDays days: Int64) -> (Int, Int, Int) {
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
