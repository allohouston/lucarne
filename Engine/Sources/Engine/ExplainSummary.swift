import Foundation

/// What an `explain` with `executionStats` says, in a few figures: the plan the server chose, whether it read the
/// whole collection, and how much it examined to return what it returned.
public struct ExplainSummary: Equatable {
    /// The stages of the winning plan, from the one that returns documents down to the one that reads them.
    public var stages: [String] = []
    /// The indexes the winning plan scans, in plan order.
    public var indexes: [String] = []
    /// A stage reads the collection document by document, without an index.
    public var collectionScan: Bool { stages.contains("COLLSCAN") }
    public var returned: Int?
    public var docsExamined: Int?
    public var keysExamined: Int?
    public var milliseconds: Int?
    public var rejectedPlans = 0

    public init(explain: [String: Any]) {
        let planner = explain["queryPlanner"] as? [String: Any] ?? [:]
        if let plan = planner["winningPlan"] as? [String: Any] { walk(Self.classic(plan)) }
        rejectedPlans = (planner["rejectedPlans"] as? [Any])?.count ?? 0
        if let stats = explain["executionStats"] as? [String: Any] {
            returned = Self.int(stats["nReturned"])
            docsExamined = Self.int(stats["totalDocsExamined"])
            keysExamined = Self.int(stats["totalKeysExamined"])
            milliseconds = Self.int(stats["executionTimeMillis"])
        }
    }

    /// Documents examined per document returned; nil when nothing was returned or examined.
    public var examinedPerReturned: Double? {
        guard let docsExamined, let returned, docsExamined > 0, returned > 0 else { return nil }
        return Double(docsExamined) / Double(returned)
    }

    private mutating func walk(_ stage: [String: Any]) {
        if let name = stage["stage"] as? String {
            stages.append(name)
            if let index = stage["indexName"] as? String, !indexes.contains(index) { indexes.append(index) }
        }
        if let input = stage["inputStage"] as? [String: Any] { walk(input) }
        for key in ["inputStages", "shards"] {
            for child in stage[key] as? [[String: Any]] ?? [] {
                walk((child["winningPlan"] as? [String: Any]).map(Self.classic) ?? child)
            }
        }
    }

    /// The slot based engine (7.0+) puts the classic tree under `queryPlan`.
    private static func classic(_ plan: [String: Any]) -> [String: Any] {
        plan["queryPlan"] as? [String: Any] ?? plan
    }

    private static func int(_ value: Any?) -> Int? {
        switch value {
        case let number as NSNumber where CFGetTypeID(number) != CFBooleanGetTypeID(): return number.intValue
        case let object as [String: Any]: return (object["$numberLong"] as? String).flatMap { Int($0) }
        default: return nil
        }
    }
}
