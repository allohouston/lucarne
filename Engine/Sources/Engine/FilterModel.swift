import Foundation

/// The filter as the query builder shows it: groups of rules, one rule per line.
///
/// `encode` writes the Mongo filter; `decode` reads one back, or gives nil for anything the builder cannot show
/// (`$expr`, `$where`, `$elemMatch`, an unknown operator…): such a filter stays text and is never rewritten.
public struct FilterGroup: Equatable {
    public enum Kind: String, CaseIterable {
        case and, or, nor

        var key: String { "$" + rawValue }
    }

    public var kind: Kind
    public var items: [FilterItem]

    public init(kind: Kind = .and, items: [FilterItem] = []) {
        self.kind = kind
        self.items = items
    }
}

public indirect enum FilterItem: Equatable {
    case rule(FilterRule)
    case group(FilterGroup)
}

public enum FilterOperator: String, CaseIterable {
    case eq, ne, gt, gte, lt, lte
    /// Two values; `inclusive` chooses `$gte`/`$lte` or `$gt`/`$lt`.
    case between
    /// A regex of the escaped text; `caseInsensitive` adds `i`.
    case contains, startsWith, endsWith
    case oneOf, noneOf
    case exists, notExists, isNull
    case all, isEmpty
    case type

    /// How many values the operator takes; nil for a list of any length.
    public var arity: Int? {
        switch self {
        case .exists, .notExists, .isNull, .isEmpty: return 0
        case .between: return 2
        case .oneOf, .noneOf, .all: return nil
        default: return 1
        }
    }

    public var isText: Bool { self == .contains || self == .startsWith || self == .endsWith }

    /// The Mongo form, as the builder's Mongo labels show it.
    public var mongoLabel: String {
        switch self {
        case .eq: return "$eq"
        case .ne: return "$ne"
        case .gt: return "$gt"
        case .gte: return "$gte"
        case .lt: return "$lt"
        case .lte: return "$lte"
        case .between: return "$gte $lte"
        case .contains: return "/…/"
        case .startsWith: return "/^…/"
        case .endsWith: return "/…$/"
        case .oneOf: return "$in"
        case .noneOf: return "$nin"
        case .exists: return "$exists: true"
        case .notExists: return "$exists: false"
        case .isNull: return "null"
        case .all: return "$all"
        case .isEmpty: return "$size: 0"
        case .type: return "$type"
        }
    }
}

public struct FilterRule: Equatable {
    public var path: String
    public var op: FilterOperator
    public var values: [MongoValue]
    public var enabled: Bool
    /// Text operators: `i`.
    public var caseInsensitive: Bool
    /// `between`: bounds included.
    public var inclusive: Bool

    public init(
        path: String, op: FilterOperator, values: [MongoValue] = [], enabled: Bool = true, caseInsensitive: Bool = false, inclusive: Bool = true
    ) {
        self.path = path
        self.op = op
        self.values = values
        self.enabled = enabled
        self.caseInsensitive = caseInsensitive
        self.inclusive = inclusive
    }

    /// A field and the values its operator needs: what `encode` writes. The others are skipped, like disabled ones.
    public var isComplete: Bool {
        guard !path.isEmpty else { return false }
        if op.isText { guard values.count == 1, case .string = values[0] else { return false } }
        return op.arity.map { values.count == $0 } ?? true
    }
}

// MARK: - Encoding

public enum FilterModel {
    /// The filter, its rules' text, and the range of each written rule in the text (UTF-16 offsets), by the
    /// rule's path of item indices from the top group: `[2]`, or `[3, 0]` for the first rule of the fourth item.
    public struct Encoded {
        public var filter: MongoObject
        public var text: String
        public var ranges: [[Int]: Range<Int>]
    }

    /// The filter: disabled and incomplete rules left out, the rules of one field merged
    /// (`{ age: { $gte: 18, $lt: 65 } }`) when their operators differ.
    public static func encode(_ group: FilterGroup) -> MongoObject {
        root(group).object
    }

    /// `encode`, written in `style`, with where each rule lands in the text.
    public static func encode(_ group: FilterGroup, style: MongoQueryText.Style) -> Encoded {
        let built = root(group)
        let rendered = MongoQueryText.render(.object(built.object), json: style.isExtendedJSON, indented: style.isIndented)
        var ranges: [[Int]: Range<Int>] = [:]
        for mark in built.marks {
            guard let range = rendered.ranges[mark.at] else { continue }
            if let known = ranges[mark.rule] {
                ranges[mark.rule] = min(known.lowerBound, range.lowerBound) ..< max(known.upperBound, range.upperBound)
            } else {
                ranges[mark.rule] = range
            }
        }
        return Encoded(filter: built.object, text: rendered.text, ranges: ranges)
    }

    /// One rule alone, `{ status: "active" }`: what the builder copies, and its disabled rules in the preview.
    public static func fragment(_ rule: FilterRule) -> MongoObject? {
        guard rule.isComplete else { return nil }
        return MongoObject([(rule.path, condition(rule).value)])
    }

    /// An object under construction, and for each rule the paths (from this object) of the pairs it wrote.
    private struct Built {
        var object = MongoObject()
        var marks: [(rule: [Int], at: [Int])] = []
    }

    /// How a rule writes its field: a plain value (`status: "active"`), or operators that can share the field.
    private enum Condition {
        case value(MongoValue)
        case operators([(String, MongoValue)])

        var value: MongoValue {
            switch self {
            case .value(let value): return value
            case .operators(let pairs): return .object(MongoObject(pairs))
            }
        }
    }

    private static func root(_ group: FilterGroup) -> Built {
        object(for: group, prefix: []) ?? Built()
    }

    /// The group as one object; nil when it writes nothing (no enabled, complete rule).
    private static func object(for group: FilterGroup, prefix: [Int]) -> Built? {
        switch group.kind {
        case .or, .nor:
            guard let list = elements(group.items, prefix: prefix) else { return nil }
            return wrap(group.kind.key, list)
        case .and:
            if let merged = merged(group.items, prefix: prefix) { return merged.object.isEmpty ? nil : merged }
            // Two rules write the same key: each item becomes an element of `$and`.
            guard let list = elements(group.items, prefix: prefix) else { return nil }
            return wrap("$and", list)
        }
    }

    private static func wrap(_ key: String, _ list: Built) -> Built {
        var built = Built()
        built.object.pairs = [(key, list.object.pairs.first?.value ?? .array([]))]
        built.marks = list.marks.map { ($0.rule, [0] + $0.at) }
        return built
    }

    /// The items as the elements of an array, under the key 0 of the returned object; nil when none writes anything.
    private static func elements(_ items: [FilterItem], prefix: [Int]) -> Built? {
        var values: [MongoValue] = []
        var marks: [(rule: [Int], at: [Int])] = []
        for (index, item) in items.enumerated() {
            let path = prefix + [index]
            let element: Built?
            switch item {
            case .rule(let rule):
                guard rule.enabled, rule.isComplete else { continue }
                var built = Built()
                built.object.pairs = [(rule.path, condition(rule).value)]
                built.marks = [(path, [0])]
                element = built
            case .group(let group):
                element = object(for: group, prefix: path)
            }
            guard let element else { continue }
            marks += element.marks.map { ($0.rule, [values.count] + $0.at) }
            values.append(.object(element.object))
        }
        guard !values.isEmpty else { return nil }
        var built = Built()
        built.object.pairs = [("", .array(values))]
        built.marks = marks
        return built
    }

    /// The items of an `and` group as one object, the operators of one field merged; nil when two rules
    /// would write the same key.
    private static func merged(_ items: [FilterItem], prefix: [Int]) -> Built? {
        var built = Built()
        // Per key written by rules: the rules that share it and which of its operators each wrote.
        var shared: [String: [(rule: [Int], operators: [Int])]] = [:]
        var operatorKeys: Set<String> = []
        for (index, item) in items.enumerated() {
            let path = prefix + [index]
            switch item {
            case .rule(let rule):
                guard rule.enabled, rule.isComplete else { continue }
                let condition = condition(rule)
                if let existing = built.object.pairs.firstIndex(where: { $0.key == rule.path }) {
                    guard operatorKeys.contains(rule.path), case .operators(let pairs) = condition,
                          case .object(var object) = built.object.pairs[existing].value,
                          Set(object.keys).isDisjoint(with: pairs.map(\.0)) else { return nil }
                    let start = object.count
                    object.pairs += pairs
                    built.object.pairs[existing].value = .object(object)
                    shared[rule.path, default: []].append((path, Array(start ..< object.count)))
                } else {
                    built.object.pairs.append((rule.path, condition.value))
                    if case .operators(let pairs) = condition {
                        operatorKeys.insert(rule.path)
                        shared[rule.path] = [(path, Array(0 ..< pairs.count))]
                    } else {
                        shared[rule.path] = [(path, [])]
                    }
                }
            case .group(let group):
                let element: Built?
                let key: String
                switch group.kind {
                case .and:
                    key = "$and"
                    element = elements(group.items, prefix: path).map { wrap(key, $0) }
                case .or, .nor:
                    key = group.kind.key
                    element = object(for: group, prefix: path)
                }
                guard let element else { continue }
                guard !built.object.keys.contains(key) else { return nil }
                let at = built.object.count
                built.object.pairs.append((key, element.object.pairs[0].value))
                built.marks += element.marks.map { ($0.rule, [at] + $0.at.dropFirst()) }
            }
        }
        // A rule alone on its field owns the whole pair; rules sharing one own their operators.
        for (key, rules) in shared {
            guard let at = built.object.pairs.firstIndex(where: { $0.key == key }) else { continue }
            if rules.count == 1 {
                built.marks.append((rules[0].rule, [at]))
            } else {
                for entry in rules {
                    built.marks += entry.operators.map { (entry.rule, [at, $0]) }
                }
            }
        }
        return built
    }

    private static func condition(_ rule: FilterRule) -> Condition {
        let first = rule.values.first ?? .null
        switch rule.op {
        case .eq:
            // An object whose first key is an operator would be read as operators, and null as « is null ».
            if case .object(let object) = first, object.keys.first?.hasPrefix("$") == true { return .operators([("$eq", first)]) }
            if first == .null { return .operators([("$eq", first)]) }
            return .value(first)
        case .ne: return .operators([("$ne", first)])
        case .gt: return .operators([("$gt", first)])
        case .gte: return .operators([("$gte", first)])
        case .lt: return .operators([("$lt", first)])
        case .lte: return .operators([("$lte", first)])
        case .between:
            let second = rule.values.count > 1 ? rule.values[1] : .null
            return rule.inclusive ? .operators([("$gte", first), ("$lte", second)]) : .operators([("$gt", first), ("$lt", second)])
        case .contains, .startsWith, .endsWith:
            guard case .string(let text) = first else { return .value(first) }
            var pattern = escapeRegex(text)
            if rule.op == .startsWith { pattern = "^" + pattern }
            if rule.op == .endsWith { pattern += "$" }
            return .value(.regex(pattern: pattern, options: rule.caseInsensitive ? "i" : ""))
        case .oneOf: return .operators([("$in", .array(rule.values))])
        case .noneOf: return .operators([("$nin", .array(rule.values))])
        case .all: return .operators([("$all", .array(rule.values))])
        case .exists: return .operators([("$exists", .bool(true))])
        case .notExists: return .operators([("$exists", .bool(false))])
        case .isNull: return .value(.null)
        case .isEmpty: return .operators([("$size", .int(0))])
        case .type: return .operators([("$type", first)])
        }
    }

    // MARK: - Decoding

    /// The groups and rules of a filter; nil when any part of it has no rule to show it.
    public static func decode(_ filter: MongoObject) -> FilterGroup? {
        // `{ $or: [...] }` alone is an « at least one » group at the top.
        if filter.count == 1, let (key, value) = filter.pairs.first, let kind = kind(of: key) {
            guard let items = elements(value) else { return nil }
            if kind != .and { return FilterGroup(kind: kind, items: items) }
            // `$and` alone: the top group itself when its items could not be merged, else a group of its own.
            let flat = FilterGroup(kind: .and, items: items)
            return merged(items, prefix: []) == nil ? flat : FilterGroup(kind: .and, items: [.group(flat)])
        }
        guard let items = andItems(filter) else { return nil }
        return FilterGroup(kind: .and, items: items)
    }

    private static func kind(of key: String) -> FilterGroup.Kind? {
        FilterGroup.Kind.allCases.first { $0.key == key }
    }

    /// The pairs of an object, read as « all of »: a rule (or several) per field, a group per `$and`/`$or`/`$nor`.
    private static func andItems(_ object: MongoObject) -> [FilterItem]? {
        var items: [FilterItem] = []
        for (key, value) in object.pairs {
            if let kind = kind(of: key) {
                guard let elements = elements(value) else { return nil }
                items.append(.group(FilterGroup(kind: kind, items: elements)))
            } else {
                guard !key.hasPrefix("$"), !key.isEmpty, let rules = rules(path: key, value) else { return nil }
                items += rules.map(FilterItem.rule)
            }
        }
        return items
    }

    /// The elements of a `$and`/`$or`/`$nor` array, one item each.
    private static func elements(_ value: MongoValue) -> [FilterItem]? {
        guard case .array(let values) = value, !values.isEmpty else { return nil }
        var items: [FilterItem] = []
        for element in values {
            guard case .object(let object) = element else { return nil }
            if object.count == 1, let (key, inner) = object.pairs.first, let kind = kind(of: key) {
                guard let nested = elements(inner) else { return nil }
                items.append(.group(FilterGroup(kind: kind, items: nested)))
                continue
            }
            // `{}` matches every document: dropping it, as an empty group is, would change the result.
            guard let nested = andItems(object), !nested.isEmpty else { return nil }
            if nested.count == 1, case .rule = nested[0] {
                items.append(nested[0])
            } else {
                items.append(.group(FilterGroup(kind: .and, items: nested)))
            }
        }
        return items
    }

    /// The rules a field's condition holds: one, or one per operator.
    private static func rules(path: String, _ value: MongoValue) -> [FilterRule]? {
        switch value {
        case .null:
            return [FilterRule(path: path, op: .isNull)]
        case .regex(let pattern, let options):
            return [textRule(path: path, pattern: pattern, options: options) ?? FilterRule(path: path, op: .eq, values: [value])]
        case .object(let object) where object.keys.contains(where: { $0.hasPrefix("$") }):
            guard object.keys.allSatisfy({ $0.hasPrefix("$") }) else { return nil }
            return operatorRules(path: path, object)
        default:
            return [FilterRule(path: path, op: .eq, values: [value])]
        }
    }

    private static func operatorRules(path: String, _ object: MongoObject) -> [FilterRule]? {
        let keys = object.keys
        if keys == ["$gte", "$lte"] || keys == ["$gt", "$lt"] {
            return [FilterRule(path: path, op: .between, values: object.pairs.map(\.value), inclusive: keys[0] == "$gte")]
        }
        if keys == ["$regex"] || keys == ["$regex", "$options"] {
            guard case .string(let pattern)? = object["$regex"] else { return nil }
            var options = ""
            if let value = object["$options"] {
                guard case .string(let text) = value else { return nil }
                options = text
            }
            return textRule(path: path, pattern: pattern, options: options).map { [$0] }
        }
        var rules: [FilterRule] = []
        for (key, value) in object.pairs {
            let rule: FilterRule
            switch key {
            case "$eq":
                // `{ $eq: /x/ }` matches a stored regex; written plain, `/x/` would match strings instead.
                if case .regex = value { return nil }
                rule = FilterRule(path: path, op: .eq, values: [value])
            case "$ne": rule = FilterRule(path: path, op: .ne, values: [value])
            case "$gt": rule = FilterRule(path: path, op: .gt, values: [value])
            case "$gte": rule = FilterRule(path: path, op: .gte, values: [value])
            case "$lt": rule = FilterRule(path: path, op: .lt, values: [value])
            case "$lte": rule = FilterRule(path: path, op: .lte, values: [value])
            case "$in", "$nin", "$all":
                guard case .array(let values) = value else { return nil }
                rule = FilterRule(path: path, op: key == "$in" ? .oneOf : key == "$nin" ? .noneOf : .all, values: values)
            case "$exists":
                guard case .bool(let flag) = value else { return nil }
                rule = FilterRule(path: path, op: flag ? .exists : .notExists)
            case "$size":
                guard value == .int(0) else { return nil }
                rule = FilterRule(path: path, op: .isEmpty)
            case "$type":
                switch value {
                case .string, .int: rule = FilterRule(path: path, op: .type, values: [value])
                default: return nil
                }
            default:
                return nil
            }
            rules.append(rule)
        }
        // An `$eq` whose value reads as a plain value of its own is written back without `$eq`: fine; but two
        // rules here must merge back into this same object, which `$eq` (written plain) would not.
        if rules.count > 1, rules.contains(where: { $0.op == .eq }) { return nil }
        return rules
    }

    /// `/abc/`, `/^abc/`, `/abc$/` (`i` allowed) whose text is literal: contains, starts with, ends with.
    private static func textRule(path: String, pattern: String, options: String) -> FilterRule? {
        guard options.isEmpty || options == "i" else { return nil }
        var body = Substring(pattern)
        var op = FilterOperator.contains
        if body.hasPrefix("^") {
            op = .startsWith
            body = body.dropFirst()
        }
        // A final `$` is an anchor unless a backslash escapes it.
        if body.hasSuffix("$"), body.dropLast().reversed().prefix(while: { $0 == "\\" }).count.isMultiple(of: 2) {
            guard op == .contains else { return nil }
            op = .endsWith
            body = body.dropLast()
        }
        guard let text = unescapeRegex(String(body)) else { return nil }
        return FilterRule(path: path, op: op, values: [.string(text)], caseInsensitive: options == "i")
    }

    private static let regexSpecials: Set<Character> = ["\\", "^", "$", ".", "|", "?", "*", "+", "(", ")", "[", "]", "{", "}", "/"]

    static func escapeRegex(_ text: String) -> String {
        var out = ""
        for character in text {
            if regexSpecials.contains(character) { out.append("\\") }
            out.append(character)
        }
        return out
    }

    /// The text a pattern matches literally, or nil when it holds any regex syntax.
    static func unescapeRegex(_ pattern: String) -> String? {
        var out = ""
        var escaped = false
        for character in pattern {
            if escaped {
                guard regexSpecials.contains(character) else { return nil }
                out.append(character)
                escaped = false
            } else if character == "\\" {
                escaped = true
            } else {
                guard !regexSpecials.contains(character) else { return nil }
                out.append(character)
            }
        }
        return escaped ? nil : out
    }
}
