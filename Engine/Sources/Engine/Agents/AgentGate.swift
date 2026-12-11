import BSON
import Foundation

/// What an agent may read through the MCP server, and how much at once. The app sets them from Settings.
public struct AgentLimits: Equatable {
    /// Documents returned when the agent does not say how many.
    public var defaultLimit: Int
    /// The most documents one call returns, whatever the agent asks.
    public var maxLimit: Int
    /// The most bytes of Extended JSON one call returns: documents past it are left out, and the reply says so.
    public var maxBytes: Int
    /// The server gives up a command past this time.
    public var maxTimeMS: Int
    /// The most values `distinct` returns.
    public var maxDistinct: Int
    /// Documents sampled to infer a schema.
    public var schemaSample: Int
    /// An agent's insert or update touching more documents than this asks the user first. Deletes always ask.
    public var writeConfirmAbove: Int

    public init(
        defaultLimit: Int = 20, maxLimit: Int = 100, maxBytes: Int = 256_000, maxTimeMS: Int = 10_000,
        maxDistinct: Int = 200, schemaSample: Int = 500, writeConfirmAbove: Int = 100
    ) {
        self.maxLimit = max(1, min(maxLimit, 1_000))
        self.defaultLimit = max(1, min(defaultLimit, self.maxLimit))
        self.maxBytes = max(8_000, min(maxBytes, 4_000_000))
        self.maxTimeMS = max(100, min(maxTimeMS, 120_000))
        self.maxDistinct = max(1, min(maxDistinct, 10_000))
        self.schemaSample = max(10, min(schemaSample, 5_000))
        self.writeConfirmAbove = max(0, min(writeConfirmAbove, 100_000))
    }
}

/// The collections of one connection an agent may read: database name → collection names. Nothing else exists for it.
public struct AgentScope: Equatable {
    public var collections: [String: Set<String>]

    public init(collections: [String: Set<String>]) {
        self.collections = collections.filter { !$0.value.isEmpty }
    }

    public func allows(_ database: String, _ collection: String) -> Bool {
        collections[database]?.contains(collection) == true
    }

    public var databases: [String] { collections.keys.sorted() }
}

public struct AgentRefusal: LocalizedError, Equatable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

/// Read only, by construction: the commands an agent can send are built here, from a closed list, and every
/// filter or pipeline it gives is checked first. There is no way to name another command.
public enum AgentGate {
    /// The aggregation stages an agent may use. Anything else is refused, `$out` and `$merge` first.
    public static let allowedStages: Set<String> = [
        "$match", "$project", "$addFields", "$set", "$unset", "$group", "$sort", "$limit", "$skip", "$unwind",
        "$lookup", "$graphLookup", "$unionWith", "$facet", "$bucket", "$bucketAuto", "$sortByCount", "$count",
        "$sample", "$replaceRoot", "$replaceWith", "$geoNear", "$densify", "$fill", "$setWindowFields", "$redact",
    ]

    /// Operators refused at any depth: they run JavaScript on the server, or write.
    public static let forbiddenOperators: Set<String> = ["$where", "$function", "$accumulator", "$out", "$merge"]

    /// A filter, a projection, a sort or an expression: no forbidden operator anywhere inside.
    public static func check(_ document: Document, _ what: String) throws {
        for pair in document.pairs {
            let key = pair.key, value = pair.value
            if forbiddenOperators.contains(key) {
                throw AgentRefusal(String(localized: "\(key) n’est pas autorisé pour un agent (lecture seule, sans JavaScript)", bundle: .module))
            }
            if value is JavaScriptCode || value is JavaScriptCodeWithScope {
                throw AgentRefusal(String(localized: "du code JavaScript n’est pas autorisé pour un agent", bundle: .module))
            }
            if let nested = value as? Document { try check(nested, what) }
        }
    }

    /// Each stage alone in its document, from the closed list, its contents checked; the collections it reaches
    /// through `$lookup`, `$graphLookup` and `$unionWith` must be in `scope` too.
    public static func check(pipeline: [Document], database: String, scope: AgentScope) throws {
        for stage in pipeline {
            guard stage.keys.count == 1, let name = stage.keys.first else {
                throw AgentRefusal(String(localized: "chaque étape du pipeline doit avoir un seul opérateur", bundle: .module))
            }
            guard allowedStages.contains(name) else {
                throw AgentRefusal(String(localized: "étape \(name) non autorisée pour un agent (lecture seule)", bundle: .module))
            }
            let body = stage[name]
            switch name {
            case "$lookup", "$graphLookup":
                guard let spec = body as? Document else { throw AgentRefusal(String(localized: "\(name) illisible", bundle: .module)) }
                try reach(spec["from"], database: database, scope: scope, stage: name)
                if let inner = spec["pipeline"] as? Document {
                    try check(pipeline: try stages(inner), database: database, scope: scope)
                }
                try check(spec.removing(keys: ["pipeline"]), name)
            case "$unionWith":
                if let spec = body as? Document {
                    try reach(spec["coll"], database: database, scope: scope, stage: name)
                    if let inner = spec["pipeline"] as? Document {
                        try check(pipeline: try stages(inner), database: database, scope: scope)
                    }
                } else {
                    try reach(body, database: database, scope: scope, stage: name)
                }
            case "$facet":
                guard let facets = body as? Document else { throw AgentRefusal(String(localized: "$facet illisible", bundle: .module)) }
                for pair in facets.pairs {
                    let inner = pair.value
                    guard let inner = inner as? Document else { throw AgentRefusal(String(localized: "$facet illisible", bundle: .module)) }
                    try check(pipeline: try stages(inner), database: database, scope: scope)
                }
            default:
                if let body = body as? Document { try check(body, name) }
                if body is JavaScriptCode || body is JavaScriptCodeWithScope {
                    throw AgentRefusal(String(localized: "du code JavaScript n’est pas autorisé pour un agent", bundle: .module))
                }
            }
        }
    }

    private static func reach(_ target: Primitive?, database: String, scope: AgentScope, stage: String) throws {
        guard let collection = target as? String, !collection.isEmpty else {
            throw AgentRefusal(String(localized: "\(stage) : seule une collection de la même base est autorisée", bundle: .module))
        }
        guard scope.allows(database, collection) else {
            throw AgentRefusal(String(localized: "\(stage) vers « \(collection) » : collection non exposée aux agents", bundle: .module))
        }
    }

    private static func stages(_ array: Document) throws -> [Document] {
        try array.values.map { value in
            guard let stage = value as? Document else { throw AgentRefusal(String(localized: "pipeline illisible", bundle: .module)) }
            return stage
        }
    }

    /// The number of documents to ask for: the agent's, else the default, never over the cap.
    public static func limit(_ asked: Int?, _ limits: AgentLimits) -> Int {
        guard let asked, asked >= 1 else { return limits.defaultLimit }
        return min(asked, limits.maxLimit)
    }

    // MARK: - The only commands an agent can send

    /// One more document than asked for, to tell the agent there are more.
    public static func findCommand(
        collection: String, filter: Document, projection: Document?, sort: Document?, skip: Int, limit: Int, limits: AgentLimits
    ) throws -> Document {
        try check(filter, "filter")
        if let projection { try check(projection, "projection") }
        if let sort { try check(sort, "sort") }
        var command: Document = ["find": collection, "filter": filter]
        if let projection, !projection.isEmpty { command["projection"] = projection }
        if let sort, !sort.isEmpty { command["sort"] = sort }
        if skip > 0 { command["skip"] = Int(min(skip, 10_000_000)) }
        command["limit"] = Int(limit + 1)
        command["batchSize"] = Int(limit + 1)
        command["singleBatch"] = true
        command["maxTimeMS"] = Int(limits.maxTimeMS)
        return command
    }

    public static func countCommand(collection: String, filter: Document, limits: AgentLimits) throws -> Document {
        try check(filter, "filter")
        return ["count": collection, "query": filter, "maxTimeMS": Int(limits.maxTimeMS)]
    }

    public static func distinctCommand(collection: String, field: String, filter: Document, limits: AgentLimits) throws -> Document {
        guard !field.isEmpty, !field.hasPrefix("$") else { throw AgentRefusal(String(localized: "champ illisible", bundle: .module)) }
        try check(filter, "filter")
        return ["distinct": collection, "key": field, "query": filter, "maxTimeMS": Int(limits.maxTimeMS)]
    }

    /// The pipeline, checked, then cut to one more document than asked for.
    public static func aggregateCommand(
        database: String, collection: String, pipeline: [Document], limit: Int, scope: AgentScope, limits: AgentLimits
    ) throws -> Document {
        try check(pipeline: pipeline, database: database, scope: scope)
        var stages = Document(isArray: true)
        for stage in pipeline { stages.append(stage) }
        stages.append(["$limit": Int(limit + 1)] as Document)
        return [
            "aggregate": collection, "pipeline": stages, "cursor": ["batchSize": Int(limit + 1)] as Document,
            "maxTimeMS": Int(limits.maxTimeMS),
        ]
    }

    public static func sampleCommand(collection: String, limits: AgentLimits) -> Document {
        let stages: Document = [["$sample": ["size": Int(limits.schemaSample)] as Document] as Document]
        return [
            "aggregate": collection, "pipeline": stages, "cursor": ["batchSize": Int(limits.schemaSample)] as Document,
            "maxTimeMS": Int(limits.maxTimeMS),
        ]
    }

    public static func listIndexesCommand(collection: String) -> Document {
        ["listIndexes": collection, "cursor": ["batchSize": Int(1_000)] as Document]
    }

    /// The estimated size of a collection: a count without filter reads the metadata only.
    public static func estimatedCountCommand(collection: String) -> Document {
        ["count": collection, "maxTimeMS": Int(2_000)]
    }

    /// The plan of a find or of an aggregation (checked as above), without its documents.
    public static func explainCommand(_ inner: Document, executionStats: Bool, limits: AgentLimits) -> Document {
        var inner = inner
        inner["maxTimeMS"] = nil
        return [
            "explain": inner, "verbosity": executionStats ? "executionStats" : "queryPlanner",
            "maxTimeMS": Int(limits.maxTimeMS),
        ]
    }

    /// The names of the databases, without their size: run on admin.
    public static let listDatabasesCommand: Document = ["listDatabases": 1, "nameOnly": true, "authorizedDatabases": true]

    /// The names of the collections of a database.
    public static let listCollectionsCommand: Document = [
        "listCollections": 1, "nameOnly": true, "authorizedCollections": true, "cursor": ["batchSize": Int(10_000)] as Document,
    ]

    /// Databases an agent never sees.
    public static let systemDatabases: Set<String> = ["admin", "local", "config"]

    /// The commands this file builds: what `SwiftEngine.agentCommand` accepts, and nothing more.
    static let commandNames: Set<String> = [
        "find", "count", "distinct", "aggregate", "listIndexes", "explain", "listDatabases", "listCollections",
    ]
}

private extension Document {
    func removing(keys: Set<String>) -> Document {
        var copy = Document()
        for pair in pairs where !keys.contains(pair.key) { copy[pair.key] = pair.value }
        return copy
    }
}
