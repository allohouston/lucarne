import BSON
import Foundation
import Logging
import MongoClient
import DNSClient
import MongoKitten
import NIOCore
import NIOPosix
import NIOSSL

public final class SwiftEngine {
    private let lock = NSLock()
    private var sessions: [String: Session] = [:]
    private var reconnections: [String: Task<Session, Error>] = [:]
    /// The finds and aggregations the app gave a `requestId`, until they finish or are cancelled.
    private var queries: [String: RunningQuery] = [:]
    /// The commands agents are running (MCP), to kill them on the server when the MCP server stops.
    private var agentQueries: [String: RunningQuery] = [:]
    private var verifier: SSHHostKeyVerifier?
    private let journalURL: URL?
    private var openedJournal: Journal?
    private var limit: Int
    public static let journalLimits = 0 ... 1_000_000

    /// Above this many documents, an update, replace, or delete is refused instead of journaled.
    /// Set from the app settings; a value out of `journalLimits` is clamped.
    public var journalLimit: Int {
        get { lock.withLock { limit } }
        set { lock.withLock { limit = min(max(newValue, Self.journalLimits.lowerBound), Self.journalLimits.upperBound) } }
    }

    /// With a nil journal URL, writes are not journaled: only tests do that, the app always gives one.
    public init(journalURL: URL?, journalLimit: Int = 10_000) {
        precondition(Self.journalLimits.contains(journalLimit), "journalLimit hors de 0…1 000 000")
        self.journalURL = journalURL
        self.limit = journalLimit
    }

    /// Without one, a connection through an SSH tunnel is refused rather than trusting any host key.
    public var hostKeyVerifier: SSHHostKeyVerifier? {
        get { lock.withLock { verifier } }
        set { lock.withLock { verifier = newValue } }
    }

    public func handles(_ method: String) -> Bool {
        switch method {
        case "ping", "connections.connect", "connections.test", "connections.disconnect", "connections.reconnect",
            "databases.list",
            "collections.list", "collections.stats", "collections.create", "collections.rename", "collections.drop",
            "databases.drop", "documents.find", "documents.count", "documents.insert", "documents.update", "documents.delete",
            "documents.replace", "documents.updateMany", "documents.deleteMany", "aggregate.run", "indexes.list", "indexes.stats", "export.metadata", "schema.analyze", "schema.sample", "indexes.create", "indexes.modify", "indexes.drop", "indexes.hide", "explain.find",
            "documents.canonical", "documents.shellText", "documents.paste", "documents.import", "database.command", "journal.operations",
            "journal.documents", "journal.restore", "queries.cancel":
            return true
        default:
            return false
        }
    }

    public func request(
        method: String,
        params: [String: Any]?,
        completion: @escaping (Result<Any, Error>) -> Void
    ) {
        let params = params ?? [:]
        switch method {
        case "ping":
            completion(.success("pong"))
        case "connections.connect":
            run(completion) {
                try await self.connect(params)
                return ["ok": true]
            }
        case "connections.test":
            testConnection(params: params, onStep: { _ in }, completion: completion)
        case "connections.disconnect":
            run(completion) {
                let id = try Self.required(params, "connection")
                await self.disconnect(id)
                return ["ok": true]
            }
        case "connections.reconnect":
            run(completion) {
                let id = try Self.required(params, "connection")
                _ = try await self.reconnect(id, after: try self.session(id))
                return ["ok": true]
            }
        case "databases.list":
            run(completion) {
                try await self.reconnecting(try Self.required(params, "connection")) { session in
                    try await session.cluster.listDatabases().map(\.name).sorted()
                }
            }
        case "collections.list":
            run(completion) {
                let id = try Self.required(params, "connection")
                let database = try Self.required(params, "database")
                return try await self.reconnecting(id) { session in
                    try await session.cluster[database].listCollections().map(\.name).sorted()
                }
            }
        case "collections.stats":
            run(completion) {
                let id = try Self.required(params, "connection")
                let database = try Self.required(params, "database")
                let names = (params["collections"] as? [String]) ?? []
                return try await self.reconnecting(id) { session in
                    ["stats": try await Self.collectionStats(session, database, names)]
                }
            }
        case "collections.create":
            run(completion) {
                let id = try Self.required(params, "connection")
                let database = try Self.required(params, "database")
                let name = try Self.collectionName(params, "collection")
                let (session, _) = try await self.beforeWrite(id) { _ in }
                _ = try await Self.once { try await Self.command(session, database, ["create": name]) }
                return ["ok": true]
            }
        case "collections.rename":
            run(completion) {
                let id = try Self.required(params, "connection")
                let database = try Self.required(params, "database")
                let collection = try Self.required(params, "collection")
                let name = try Self.collectionName(params, "name")
                let (session, _) = try await self.beforeWrite(id) { _ in }
                // renameCollection runs on admin, with full namespaces; dropTarget false refuses an existing name.
                _ = try await Self.once {
                    try await Self.command(session, "admin", [
                        "renameCollection": "\(database).\(collection)", "to": "\(database).\(name)", "dropTarget": false,
                    ])
                }
                return ["ok": true]
            }
        case "collections.drop":
            run(completion) {
                let id = try Self.required(params, "connection")
                let database = try Self.required(params, "database")
                let collection = try Self.required(params, "collection")
                let (session, _) = try await self.beforeWrite(id) { _ in }
                _ = try await Self.once { try await Self.command(session, database, ["drop": collection]) }
                return ["ok": true]
            }
        case "databases.drop":
            run(completion) {
                let id = try Self.required(params, "connection")
                let database = try Self.required(params, "database")
                guard !["admin", "local", "config"].contains(database) else {
                    throw SwiftEngineError.failure(String(localized: "la base \(database) est une base système : suppression refusée", bundle: .module))
                }
                let (session, _) = try await self.beforeWrite(id) { _ in }
                _ = try await Self.once { try await Self.command(session, database, ["dropDatabase": 1]) }
                return ["ok": true]
            }
        case "documents.find":
            runQuery(params, completion) { running in
                let id = try Self.required(params, "connection")
                let database = try Self.required(params, "database")
                let collection = try Self.required(params, "collection")
                var filter = try Self.optionalDocument(params, "filter")
                // Marks the operation on the server, for `queries.cancel` to find it in `$currentOp`.
                if let tag = running.tag { filter["$comment"] = tag }
                let projection = params["projection"] != nil ? try Self.optionalDocument(params, "projection") : nil
                let sort = params["sort"] != nil ? try Self.optionalDocument(params, "sort") : nil
                let documents = try await self.reconnecting(id) { session in
                    try self.attach(running, to: session)
                    var query = session.cluster[database][collection].find(filter)
                    if let projection {
                        query = query.project(projection)
                    }
                    if let sort {
                        query = query.sort(sort)
                    }
                    return try await query
                        .skip(Self.clampSkip(Self.number(params["skip"]) ?? 0))
                        .limit(Self.clampLimit(Self.number(params["limit"]) ?? Double(Self.pageLimit)))
                        .drain()
                }
                return ["documents": documents.map(EJSON.object(from:)), "fields": Self.fieldOrder(documents)]
            }
        case "documents.count":
            run(completion) {
                let id = try Self.required(params, "connection")
                let database = try Self.required(params, "database")
                let collection = try Self.required(params, "collection")
                let filter = try Self.optionalDocument(params, "filter")
                // The builder's live count: given up by the server past `maxTimeMS`.
                if let maxTime = Self.number(params["maxTimeMS"]) {
                    return try await self.reconnecting(id) { session in
                        let reply = try await Self.command(
                            session, database, ["count": collection, "query": filter, "maxTimeMS": max(1, Int(maxTime))], writable: false
                        )
                        return ["count": Int(Self.number(reply["n"]) ?? 0)]
                    }
                }
                return ["count": try await self.reconnecting(id) { try await $0.cluster[database][collection].count(filter) }]
            }
        case "documents.insert":
            run(completion) {
                let id = try Self.required(params, "connection")
                let database = try Self.required(params, "database")
                let collection = try Self.required(params, "collection")
                var document = try Self.documentOrText(params)
                let (session, newId) = try await self.beforeWrite(id) { try await Self.idMaker($0, database, collection) }
                // First, as a pasted document gets it.
                document = Self.withId(document, newId)
                let reply = try await Self.once { try await session.cluster[database][collection].insert(document) }
                try Self.checkWrite(reply.ok)
                guard let insertedId = document["_id"] else {
                    throw SwiftEngineError.failure(String(localized: "insertion sans _id", bundle: .module))
                }
                return ["insertedId": Self.ejsonValueObject(insertedId)]
            }
        case "documents.update":
            run(completion) {
                let id = try Self.required(params, "connection")
                let database = try Self.required(params, "database")
                let collection = try Self.required(params, "collection")
                let filter = try Self.idFilter(params)
                let hasSet = Self.hasObjectKeys(params, "set")
                let hasUnset = Self.hasObjectKeys(params, "unset")
                var update = Document()
                var set = hasSet ? try Self.optionalDocument(params, "set") : Document()
                if hasUnset { update["$unset"] = try Self.optionalDocument(params, "unset") }
                let keepTypes = params["keepNumericTypes"] as? Bool == true
                    && set.values.contains { $0 is Int32 || $0 is Int || $0 is Double }
                let (session, entry) = try await self.beforeWrite(id) { session -> JournalEntry? in
                    guard hasSet || hasUnset else { return nil }
                    if keepTypes, let current = try await session.cluster[database][collection].findOne(filter) {
                        set = Self.keepingNumericTypes(set, of: current)
                    }
                    return try await self.journalBefore("update", session, id, database, collection, filter)
                }
                if hasSet { update["$set"] = set }
                if !hasSet, !hasUnset {
                    return ["matchedCount": 0, "modifiedCount": 0]
                }
                let reply = try await Self.write(entry, applied: Self.applied) {
                    try await session.cluster[database][collection].updateOne(where: filter, to: update)
                }
                try Self.checkWrite(reply.ok)
                return ["matchedCount": reply.updatableCount, "modifiedCount": reply.updatedCount]
            }
        case "documents.delete":
            run(completion) {
                let id = try Self.required(params, "connection")
                let database = try Self.required(params, "database")
                let collection = try Self.required(params, "collection")
                let filter = try Self.idFilter(params)
                let (session, entry) = try await self.beforeWrite(id) { session in
                    try await self.journalBefore("delete", session, id, database, collection, filter)
                }
                let reply = try await Self.write(entry, applied: { $0.ok == 1 && ($0.writeErrors ?? []).isEmpty }) {
                    try await session.cluster[database][collection].deleteOne(where: filter)
                }
                try Self.checkWrite(reply.ok)
                return ["deletedCount": reply.deletes]
            }
        case "documents.replace":
            run(completion) {
                let id = try Self.required(params, "connection")
                let database = try Self.required(params, "database")
                let collection = try Self.required(params, "collection")
                let filter = try Self.idFilter(params)
                var replacement = try Self.documentOrText(params)
                replacement["_id"] = nil
                let (session, entry) = try await self.beforeWrite(id) { session in
                    try await self.journalBefore("replace", session, id, database, collection, filter)
                }
                let reply = try await Self.write(entry, applied: Self.applied) {
                    try await session.cluster[database][collection].updateOne(where: filter, to: replacement)
                }
                try Self.checkWrite(reply.ok)
                return ["matchedCount": reply.updatableCount, "modifiedCount": reply.updatedCount]
            }
        case "documents.updateMany":
            run(completion) {
                let id = try Self.required(params, "connection")
                let database = try Self.required(params, "database")
                let collection = try Self.required(params, "collection")
                let filter = try Self.manyFilter(params)
                let update = try Self.manyUpdate(params)
                if Self.unjournaled(params) {
                    let (session, _) = try await self.beforeWrite(id) { _ in () }
                    let reply = try await Self.once { try await session.cluster[database][collection].updateMany(where: filter, to: update) }
                    if reply.ok != 1 || !(reply.writeErrors ?? []).isEmpty {
                        throw SwiftEngineError.failure(Self.writeError(reply.writeErrors))
                    }
                    return ["matchedCount": reply.updatableCount, "modifiedCount": reply.updatedCount, "journaled": false]
                }
                let (session, (entry, ids)) = try await self.beforeWrite(id) { session in
                    try await self.journalMany("updateMany", session, id, database, collection, filter, params)
                }
                let reply = try await Self.write(entry, applied: { $0.failure == nil }) {
                    try await Self.writeInBatches(ids, filter) { batch in
                        let reply = try await session.cluster[database][collection].updateMany(where: batch, to: update)
                        let failed = reply.ok != 1 || !(reply.writeErrors ?? []).isEmpty
                        return (reply.updatableCount, reply.updatedCount, failed ? Self.writeError(reply.writeErrors) : nil)
                    }
                }
                try Self.checkMany(reply, of: ids.count)
                return ["matchedCount": reply.matched, "modifiedCount": reply.changed]
            }
        case "documents.deleteMany":
            run(completion) {
                let id = try Self.required(params, "connection")
                let database = try Self.required(params, "database")
                let collection = try Self.required(params, "collection")
                let filter = try Self.manyFilter(params)
                if Self.unjournaled(params) {
                    let (session, _) = try await self.beforeWrite(id) { _ in () }
                    let reply = try await Self.once { try await session.cluster[database][collection].deleteAll(where: filter) }
                    if reply.ok != 1 || !(reply.writeErrors ?? []).isEmpty {
                        throw SwiftEngineError.failure(Self.writeError(reply.writeErrors))
                    }
                    return ["deletedCount": reply.deletes, "journaled": false]
                }
                let (session, (entry, ids)) = try await self.beforeWrite(id) { session in
                    try await self.journalMany("deleteMany", session, id, database, collection, filter, params)
                }
                let reply = try await Self.write(entry, applied: { $0.failure == nil }) {
                    try await Self.writeInBatches(ids, filter) { batch in
                        let reply = try await session.cluster[database][collection].deleteAll(where: batch)
                        let failed = reply.ok != 1 || !(reply.writeErrors ?? []).isEmpty
                        return (reply.deletes, reply.deletes, failed ? Self.writeError(reply.writeErrors) : nil)
                    }
                }
                try Self.checkMany(reply, of: ids.count)
                return ["deletedCount": reply.changed]
            }
        case "aggregate.run":
            runQuery(params, completion) { running in
                let id = try Self.required(params, "connection")
                let database = try Self.required(params, "database")
                let collection = try Self.required(params, "collection")
                var stages = try Self.pipelineParam(params, "pipeline")
                let writes = stages.contains { $0.keys.contains("$out") || $0.keys.contains("$merge") }
                // $out and $merge must stay the last stage.
                // The limit asked for, if any: no hidden cap. $out and $merge stay the last stage.
                if !writes, let limit = Self.number(params["limit"]), limit >= 1 { stages.append(["$limit": Int(limit.rounded(.down))]) }
                func drain(_ session: Session) async throws -> [Document] {
                    try self.attach(running, to: session)
                    return try await AggregateBuilderPipeline(
                        stages: stages.map { DocumentAggregateStage(stage: $0) },
                        collection: session.cluster[database][collection]
                    ).comment(running.tag).drain()
                }
                let documents: [Document]
                if writes {
                    // $out and $merge write: refused on a read-only connection, like every other write.
                    let session = try await self.reconnecting(id) { session in
                        try self.assertWritable(session)
                        _ = try await session.cluster.next(for: .writable)
                        return session
                    }
                    documents = try await Self.once { try await drain(session) }
                } else {
                    documents = try await self.reconnecting(id, drain)
                }
                return ["documents": documents.map(EJSON.object(from:)), "fields": Self.fieldOrder(documents)]
            }
        case "indexes.list":
            run(completion) {
                let id = try Self.required(params, "connection")
                let database = try Self.required(params, "database")
                let collection = try Self.required(params, "collection")
                let indexes = try await self.reconnecting(id) { session in
                    try await Self.command(
                        session, database, ["listIndexes": collection, "cursor": ["batchSize": 10_000] as Document], writable: false
                    )
                }
                let batch = (indexes["cursor"] as? Document)?["firstBatch"] as? Document
                return ["indexes": (batch?.values ?? []).compactMap { ($0 as? Document).map(Self.indexObject(from:)) }]
            }
        case "schema.analyze":
            // A random sample ($sample) of `size` documents, or all of them in a smaller collection.
            run(completion) {
                let id = try Self.required(params, "connection")
                let database = try Self.required(params, "database")
                let collection = try Self.required(params, "collection")
                let size = max(1, min(Int(Self.number(params["size"]) ?? 1000), 10_000))
                return try await self.reconnecting(id) { session in
                    let target = session.cluster[database][collection]
                    // A count without a filter reads the collection's metadata: instant, even on millions.
                    let counted = try await Self.command(session, database, ["count": collection], writable: false)
                    let total = Int(Self.number(counted["n"]) ?? 0)
                    let documents: [Document]
                    if total <= size {
                        documents = try await target.find().limit(size).drain()
                    } else {
                        documents = try await AggregateBuilderPipeline(
                            stages: [DocumentAggregateStage(stage: ["$sample": ["size": size] as Document])], collection: target
                        ).drain()
                    }
                    let fields = SchemaAnalysis.analyze(documents).map { field -> [String: Any] in
                        ["path": field.path, "count": field.count, "types": field.types, "examples": field.examples]
                    }
                    return ["sampled": documents.count, "total": total, "fields": fields]
                }
            }
        case "schema.sample":
            // The query builder's fields: the types of each path in a random sample, quick and bounded by `maxTimeMS`.
            run(completion) {
                let id = try Self.required(params, "connection")
                let database = try Self.required(params, "database")
                let collection = try Self.required(params, "collection")
                let size = max(1, min(Int(Self.number(params["size"]) ?? 200), 1000))
                let maxTime = max(1, Int(Self.number(params["maxTimeMS"]) ?? 2000))
                return try await self.reconnecting(id) { session in
                    let reply = try await Self.command(
                        session, database,
                        [
                            "aggregate": collection,
                            "pipeline": [["$sample": ["size": size] as Document] as Document] as Document,
                            "cursor": ["batchSize": size] as Document,
                            "maxTimeMS": maxTime,
                        ],
                        writable: false
                    )
                    let batch = (reply["cursor"] as? Document)?["firstBatch"] as? Document
                    let fields = SchemaAnalysis.analyze((batch?.values ?? []).compactMap { $0 as? Document })
                    var types: [String: [String: Int]] = [:]
                    for field in fields { types[field.path] = field.types }
                    return ["fields": types, "order": fields.map(\.path)]
                }
            }
        case "export.metadata":
            // The `.metadata.json` of a mongodump folder: the collection's options and indexes, for mongorestore.
            run(completion) {
                let id = try Self.required(params, "connection")
                let database = try Self.required(params, "database")
                let collection = try Self.required(params, "collection")
                return try await self.reconnecting(id) { session in
                    let listed = try await Self.command(
                        session, database, ["listCollections": 1, "filter": ["name": collection] as Document], writable: false
                    )
                    let info = (((listed["cursor"] as? Document)?["firstBatch"] as? Document)?.values.first) as? Document
                    let indexes = try await Self.command(
                        session, database, ["listIndexes": collection, "cursor": ["batchSize": 10_000] as Document], writable: false
                    )
                    var specs = Document(isArray: true)
                    for case var index as Document in ((indexes["cursor"] as? Document)?["firstBatch"] as? Document)?.values ?? [] {
                        index["ns"] = nil
                        specs.append(index)
                    }
                    var metadata: Document = [
                        "indexes": specs,
                        "collectionName": collection,
                        "type": info?["type"] as? String ?? "collection",
                    ]
                    metadata["options"] = (info?["options"] as? Document) ?? Document()
                    if let uuid = (info?["info"] as? Document)?["uuid"] as? Binary, uuid.data.count == 16 {
                        metadata["uuid"] = uuid.data.map { String(format: "%02x", $0) }.joined()
                    }
                    return ["text": EJSON.text(from: metadata, canonical: true)]
                }
            }
        case "indexes.stats":
            run(completion) {
                let id = try Self.required(params, "connection")
                let database = try Self.required(params, "database")
                let collection = try Self.required(params, "collection")
                return try await self.reconnecting(id) { session in
                    try await Self.indexStats(session, database, collection)
                }
            }
        case "indexes.create":
            run(completion) {
                let id = try Self.required(params, "connection")
                let database = try Self.required(params, "database")
                let collection = try Self.required(params, "collection")
                let index = try Self.indexSpecification(params)
                let (session, _) = try await self.beforeWrite(id) { _ in }
                _ = try await Self.once {
                    try await Self.command(session, database, ["createIndexes": collection, "indexes": [index] as Document])
                }
                return ["name": index["name"] as? String ?? ""]
            }
        case "indexes.modify":
            // Changes the index `name` into the definition given as for `indexes.create`. With collMod when only
            // the TTL or hidden change; else the new index is built before the old one is dropped, so the
            // collection is never without it. Same keys with other options cannot coexist: then drop, create.
            run(completion) {
                let id = try Self.required(params, "connection")
                let database = try Self.required(params, "database")
                let collection = try Self.required(params, "collection")
                let name = try Self.required(params, "name")
                guard name != "_id_" else { throw SwiftEngineError.failure(String(localized: "l’index _id ne peut pas être modifié", bundle: .module)) }
                var index = try Self.indexSpecification(params)
                if let newName = params["newName"] as? String, !newName.isEmpty { index["name"] = newName }
                let (session, old) = try await self.beforeWrite(id) { session -> Document in
                    let listed = try await Self.command(
                        session, database, ["listIndexes": collection, "cursor": ["batchSize": 10_000] as Document], writable: false
                    )
                    let all = ((listed["cursor"] as? Document)?["firstBatch"] as? Document)?.values.compactMap { $0 as? Document } ?? []
                    guard let old = all.first(where: { $0["name"] as? String == name }) else {
                        throw SwiftEngineError.failure(String(localized: "index introuvable : \(name)", bundle: .module))
                    }
                    return old
                }
                if Self.onlyCollModChanges(old, index) {
                    var change: Document = ["name": name]
                    change["expireAfterSeconds"] = index["expireAfterSeconds"]
                    change["hidden"] = index["hidden"] as? Bool ?? false
                    _ = try await Self.once { try await Self.command(session, database, ["collMod": collection, "index": change]) }
                    return ["mode": "collMod"]
                }
                let wanted = index["name"] as? String ?? name
                let sameKeys = Self.indexText(old["key"]) == Self.indexText(index["key"])
                func create(_ index: Document) async throws {
                    _ = try await Self.once {
                        try await Self.command(session, database, ["createIndexes": collection, "indexes": [index] as Document])
                    }
                }
                // Another name and other keys: both indexes can coexist, the new one is built before the old one goes.
                if wanted != name, !sameKeys {
                    try await create(index)
                    _ = try await Self.once { try await Self.command(session, database, ["dropIndexes": collection, "index": name]) }
                    return ["mode": "replaced", "name": wanted]
                }
                // The same name, or the same keys: the old index goes first. When the new one cannot be built
                // (a unique index on duplicated values), the old one is built again.
                _ = try await Self.once { try await Self.command(session, database, ["dropIndexes": collection, "index": name]) }
                do {
                    try await create(index)
                } catch {
                    let reason = Self.reported(error).localizedDescription
                    var original = old
                    original["v"] = nil
                    original["ns"] = nil
                    do {
                        try await create(original)
                    } catch {
                        let again = Self.reported(error).localizedDescription
                        throw SwiftEngineError.failure(
                            String(localized: "\(reason) ; l’index d’origine n’a pas pu être rétabli : \(again)", bundle: .module)
                        )
                    }
                    throw SwiftEngineError.failure(String(localized: "\(reason) ; l’index d’origine a été rétabli", bundle: .module))
                }
                return ["mode": sameKeys ? "recreated" : "replaced", "name": wanted]
            }
        case "indexes.drop":
            run(completion) {
                let id = try Self.required(params, "connection")
                let database = try Self.required(params, "database")
                let collection = try Self.required(params, "collection")
                let name = try Self.required(params, "name")
                guard name != "_id_" else { throw SwiftEngineError.failure(String(localized: "l’index _id ne peut pas être supprimé", bundle: .module)) }
                let (session, _) = try await self.beforeWrite(id) { _ in }
                _ = try await Self.once {
                    try await Self.command(session, database, ["dropIndexes": collection, "index": name])
                }
                return ["ok": true]
            }
        case "indexes.hide":
            run(completion) {
                let id = try Self.required(params, "connection")
                let database = try Self.required(params, "database")
                let collection = try Self.required(params, "collection")
                let name = try Self.required(params, "name")
                guard name != "_id_" else { throw SwiftEngineError.failure(String(localized: "l’index _id ne peut pas être masqué", bundle: .module)) }
                guard let hidden = params["hidden"] as? Bool else { throw SwiftEngineError.failure(String(localized: "hidden manquant", bundle: .module)) }
                let (session, _) = try await self.beforeWrite(id) { _ in }
                _ = try await Self.once {
                    try await Self.command(
                        session, database, ["collMod": collection, "index": ["name": name, "hidden": hidden] as Document]
                    )
                }
                return ["ok": true]
            }
        case "explain.find":
            run(completion) {
                let id = try Self.required(params, "connection")
                let database = try Self.required(params, "database")
                let collection = try Self.required(params, "collection")
                let filter = try Self.optionalDocument(params, "filter")
                let limit = Self.clampLimit(Self.number(params["limit"]) ?? Double(Self.pageLimit))
                // The same query as documents.find: a sort can make the server choose another index.
                let projection = params["projection"] != nil ? try Self.optionalDocument(params, "projection") : nil
                let sort = params["sort"] != nil ? try Self.optionalDocument(params, "sort") : nil
                let explanation = try await self.reconnecting(id) { session in
                    var query = session.cluster[database][collection].find(filter)
                        .skip(Self.clampSkip(Self.number(params["skip"]) ?? 0))
                        .limit(limit)
                    if let projection { query = query.project(projection) }
                    if let sort { query = query.sort(sort) }
                    return try await query.explain(verbosity: .executionStats)
                }
                return ["explain": EJSON.object(from: explanation)]
            }
        case "documents.canonical":
            run(completion) {
                let id = try Self.required(params, "connection")
                let database = try Self.required(params, "database")
                let collection = try Self.required(params, "collection")
                guard let ids = params["ids"] as? [Any], !ids.isEmpty else { throw SwiftEngineError.failure(String(localized: "ids manquant", bundle: .module)) }
                guard ids.count <= Self.clipboardLimit else {
                    throw SwiftEngineError.failure(String(localized: "au plus \(Self.clipboardLimit) documents à la fois", bundle: .module))
                }
                let wanted = try ids.map { try EJSON.document(from: ["_id": $0])["_id"] ?? Null() }
                let found = try await self.reconnecting(id) { session in
                    try await session.cluster[database][collection].find(Self.idsFilter(wanted)).drain()
                }
                // In the order of the selection; a number `_id` matches whatever its type, a subdocument whatever its key order.
                func key(_ value: Primitive?) -> String { value.map { Self.comparableText($0) } ?? "" }
                let byId = Dictionary(found.map { (key($0["_id"]), $0) }, uniquingKeysWith: { first, _ in first })
                var exporter = DocumentExporter(format: .json(canonical: true))
                var text = exporter.header
                var count = 0
                for value in wanted {
                    guard let document = byId[key(value)] else { continue }
                    text += exporter.row(document)
                    count += 1
                }
                return ["text": text + exporter.footer, "count": count]
            }
        case "documents.shellText":
            // The stored document in shell syntax, for the JSON editor: key order and types kept, read back by
            // `documents.replace` / `documents.insert` with `text`. `omitId` leaves the `_id` out (a duplicate).
            run(completion) {
                let id = try Self.required(params, "connection")
                let database = try Self.required(params, "database")
                let collection = try Self.required(params, "collection")
                let filter = try Self.idFilter(params)
                let found = try await self.reconnecting(id) { session in
                    try await session.cluster[database][collection].findOne(filter)
                }
                guard var document = found else {
                    throw SwiftEngineError.failure(String(localized: "document introuvable", bundle: .module))
                }
                if params["omitId"] as? Bool == true { document["_id"] = nil }
                return ["text": ShellSyntax.text(from: document)]
            }
        case "database.command":
            // db.runCommand() from the console: commands that only read. A write (or a drop) goes through the
            // app's own writes, journaled and confirmed.
            run(completion) {
                let id = try Self.required(params, "connection")
                let database = try Self.required(params, "database")
                let command = try Self.requiredDocument(params, "command")
                guard let name = command.keys.first, Self.readCommands.contains(name.lowercased()) else {
                    let name = command.keys.first ?? ""
                    throw SwiftEngineError.failure(String(localized: "commande non autorisée dans la console : \(name) (lecture seule)", bundle: .module))
                }
                let reply = try await self.reconnecting(id) { session in
                    try await Self.command(session, database, command, writable: false)
                }
                return ["result": EJSON.object(from: reply)]
            }
        case "documents.paste":
            run(completion) {
                let id = try Self.required(params, "connection")
                let database = try Self.required(params, "database")
                let collection = try Self.required(params, "collection")
                let newId = try await self.reconnecting(id) { try await Self.idMaker($0, database, collection) }
                let documents = try Self.pastedDocuments(try Self.required(params, "text"), newId: newId)
                return try await self.writeDocuments(documents, id: id, database: database, collection: collection, params: params)
            }
        case "documents.newIds":
            // New `_id`s as an insert in this collection would make them: for the console's insertOne and insertMany.
            run(completion) {
                let id = try Self.required(params, "connection")
                let database = try Self.required(params, "database")
                let collection = try Self.collectionName(params, "collection")
                let count = min(max(Int(Self.number(params["count"]) ?? 1), 0), Self.clipboardLimit)
                let newId = try await self.reconnecting(id) { try await Self.idMaker($0, database, collection) }
                return ["ids": (0..<count).map { _ in Self.ejsonValueObject(newId()) }]
            }
        case "documents.import":
            // One batch of an import: EJSON text (an array) or raw BSON documents (`bson`, base64), written as a paste.
            run(completion) {
                let id = try Self.required(params, "connection")
                let database = try Self.required(params, "database")
                let collection = try Self.collectionName(params, "collection")
                let newId = try await self.reconnecting(id) { try await Self.idMaker($0, database, collection) }
                let documents: [Document]
                if let encoded = params["bson"] as? [Any] {
                    documents = try encoded.map { value in
                        guard let text = value as? String, let data = Data(base64Encoded: text) else {
                            throw SwiftEngineError.failure(String(localized: "BSON illisible", bundle: .module))
                        }
                        var document = Document(data: data)
                        guard document.validate().isValid else { throw SwiftEngineError.failure(String(localized: "BSON illisible", bundle: .module)) }
                        document = Self.withId(document, newId)
                        return document
                    }
                } else {
                    documents = try Self.pastedDocuments(try Self.required(params, "text"), newId: newId)
                }
                var params = params
                if params["journalKind"] == nil { params["journalKind"] = "import" }
                return try await self.writeDocuments(documents, id: id, database: database, collection: collection, params: params)
            }
        case "journal.operations":
            run(completion) {
                let id = try Self.required(params, "connection")
                let database = params["database"] as? String
                let collection = params["collection"] as? String
                let operations = try self.requiredJournal().operations(
                    connection: id,
                    database: database,
                    collection: collection
                )
                return ["operations": operations.map(Self.operationObject(from:))]
            }
        case "journal.documents":
            run(completion) {
                guard let number = Self.number(params["operation"]), let operation = Int64(exactly: number) else {
                    throw SwiftEngineError.failure(String(localized: "operation manquant", bundle: .module))
                }
                let documents = try self.requiredJournal().documents(operation: operation)
                // `documents` is relaxed, for display only; a restore needs `bson`, which keeps every type and the key order.
                return [
                    "documents": documents.map(EJSON.object(from:)),
                    "bson": documents.map { $0.makeData().base64EncodedString() },
                ]
            }
        case "journal.restore":
            run(completion) {
                let id = try Self.required(params, "connection")
                guard let number = Self.number(params["operation"]), let operationId = Int64(exactly: number) else {
                    throw SwiftEngineError.failure(String(localized: "operation manquant", bundle: .module))
                }
                let journal = try self.requiredJournal()
                guard let operation = try journal.operations(connection: id, id: operationId).first else {
                    throw SwiftEngineError.failure(String(localized: "opération introuvable", bundle: .module))
                }
                let images = try Self.restoredImages(try journal.documents(operation: operationId), params["ids"])
                let filter: Document = ["_id": ["$in": Self.idArray(images)] as Document]
                if operation.kind == "insert" {
                    // Undoing an insert removes the documents it added, their current state journaled first.
                    let (session, (entry, ids)) = try await self.beforeWrite(id) { session in
                        try await self.journalMany("restore", session, id, operation.database, operation.collection, filter, params)
                    }
                    guard !ids.isEmpty else { return ["restored": 0, "upserted": 0, "deleted": 0] }
                    let reply = try await Self.write(entry, applied: { $0.ok == 1 }) {
                        try await session.cluster[operation.database][operation.collection].deleteAll(where: ["_id": ["$in": Document(array: ids)] as Document])
                    }
                    return ["restored": 0, "upserted": 0, "deleted": reply.deletes]
                }
                // The images go back as they were, the current state of the same `_id`s is journaled first.
                let (session, (entry, _)) = try await self.beforeWrite(id) { session in
                    try await self.journalMany("restore", session, id, operation.database, operation.collection, filter, params)
                }
                let reply = try await Self.write(entry, applied: { $0.failure == nil }) {
                    try await Self.upsertImages(images, session, operation.database, operation.collection)
                }
                if let failure = reply.failure {
                    throw SwiftEngineError.failure(
                        String(localized: "restauration interrompue : certains des \(images.count) documents ont peut-être été restaurés : \(failure)", bundle: .module)
                    )
                }
                return ["restored": reply.restored, "upserted": reply.upserted]
            }
        case "queries.cancel":
            cancelQuery(params, completion)
        default:
            completion(.failure(SwiftEngineError.unknownMethod(method)))
        }
    }

    /// A class: a reconnection replaces the session only when it is still the one that failed.
    final class Session {
        let cluster: MongoConnectionPool
        let readOnly: Bool
        let close: () async -> Void
        /// What the session was opened with, SSH key and passphrase included, kept to reopen it without asking again.
        let prepared: Prepared?
        /// A connection of its own, closed by the caller: a busy one does not answer before its operation ends.
        let extraConnection: () async throws -> MongoConnection

        init(
            cluster: MongoConnectionPool,
            readOnly: Bool,
            close: @escaping () async -> Void,
            extraConnection: @escaping () async throws -> MongoConnection,
            prepared: Prepared? = nil
        ) {
            self.cluster = cluster
            self.readOnly = readOnly
            self.close = close
            self.extraConnection = extraConnection
            self.prepared = prepared
        }
    }

    /// A find or aggregation the app can cancel. Its `tag` is its `requestId`, sent to the server as a comment.
    /// Every field is guarded by the engine lock.
    final class RunningQuery {
        let tag: String?
        /// Taken by whoever answers first: the end of the query, or its cancellation.
        var completion: ((Result<Any, Error>) -> Void)?
        var task: Task<Void, Never>?
        var session: Session?
        var finished = false

        init(tag: String?, completion: @escaping (Result<Any, Error>) -> Void) {
            self.tag = tag
            self.completion = completion
        }
    }

    /// `run`, for a request that `queries.cancel` can end: the app's `completion` is called once, with the
    /// result or with the cancellation, whichever comes first.
    private func runQuery(
        _ params: [String: Any],
        _ completion: @escaping (Result<Any, Error>) -> Void,
        _ work: @escaping (RunningQuery) async throws -> Any
    ) {
        let requestId = params["requestId"] as? String
        let query = RunningQuery(tag: requestId.map { "lucarne:" + $0 }, completion: completion)
        let task = Task {
            let result: Result<Any, Error>
            do {
                result = .success(try await work(query))
            } catch {
                result = .failure(Self.reported(error))
            }
            let answer: ((Result<Any, Error>) -> Void)? = lock.withLock {
                query.finished = true
                if let requestId, queries[requestId] === query { queries[requestId] = nil }
                defer { query.completion = nil }
                return query.completion
            }
            answer?(result)
        }
        lock.withLock {
            query.task = task
            if let requestId, !query.finished { queries[requestId] = query }
        }
    }

    /// Streams the documents a filter matches (the whole collection with `{}`) to `write`, in chunks of about 1 MB,
    /// never holding them all: `params` are those of `documents.find` without `limit` and `skip`, plus those of
    /// `DocumentExporter`. `onProgress` gets the count written so far. Cancelled with `queries.cancel` and the
    /// `requestId`; a write error ends the export. The answer is `["exported": count]`.
    public func export(
        params: [String: Any],
        write: @escaping (Data) throws -> Void,
        onProgress: @escaping (Int) -> Void,
        completion: @escaping (Result<Any, Error>) -> Void
    ) {
        runQuery(params, completion) { running in
            let id = try Self.required(params, "connection")
            let database = try Self.required(params, "database")
            let collection = try Self.required(params, "collection")
            var params = params
            var filter = try Self.optionalDocument(params, "filter")
            if let tag = running.tag { filter["$comment"] = tag }
            let projection = params["projection"] != nil ? try Self.optionalDocument(params, "projection") : nil
            let sort = params["sort"] != nil ? try Self.optionalDocument(params, "sort") : nil
            // Not `reconnecting`: running it again after part of the file was written would write those documents twice.
            let session = try await self.ready(id)
            try self.attach(running, to: session)
            func find() -> FindQueryBuilder {
                var query = session.cluster[database][collection].find(filter).batchSize(1000)
                if let projection { query = query.project(projection) }
                if let sort { query = query.sort(sort) }
                return query
            }
            // CSV and Excel without chosen columns: the fields of the first thousand documents.
            var fields = (params["fields"] as? [Any])?.compactMap { $0 as? String } ?? []
            if DocumentExporter.needsFields(params), fields.isEmpty {
                fields = DocumentExporter.fieldPaths(try await find().limit(1000).drain())
                if fields.isEmpty { fields = ["_id"] }
                params["fields"] = fields
            }
            var exporter = try DocumentExporter(params: params)
            var buffer = Data(exporter.header.utf8)
            var count = 0
            var truncated = false
            for try await document in find() {
                try Task.checkCancellation()
                if exporter.isFull {
                    truncated = true
                    break
                }
                buffer.append(exporter.rowData(document))
                count += 1
                if buffer.count >= 1 << 20 {
                    try write(buffer)
                    buffer.removeAll(keepingCapacity: true)
                    onProgress(count)
                }
            }
            buffer.append(contentsOf: exporter.footer.utf8)
            try write(buffer)
            onProgress(count)
            return ["exported": count, "fields": fields, "truncated": truncated]
        }
    }

    /// Copies the documents a filter matches (the whole collection with `{}`) into another collection, maybe on another
    /// connection, in batches of 1000 documents or 8 MB, one written while the next is read, never holding them all. `params`: the source as for `documents.find`
    /// (`connection`, `database`, `collection`, `filter`), the target (`targetConnection`, `targetDatabase`,
    /// `targetCollection`), `mode` for the `_id` already in the target (`skip` keeps them, `replace` overwrites them,
    /// journaled first as a paste unless `journal` is false), and `indexes` to create the source's indexes on the target. `onProgress` gets the
    /// count read so far. Cancelled with `queries.cancel` and the `requestId`.
    /// The answer is `["copied": n, "inserted": n, "replaced": n, "skipped": n, "indexes": n]`.
    public func copyCollection(
        params: [String: Any],
        onProgress: @escaping (Int) -> Void,
        completion: @escaping (Result<Any, Error>) -> Void
    ) {
        runQuery(params, completion) { running in
            let id = try Self.required(params, "connection")
            let database = try Self.required(params, "database")
            let collection = try Self.required(params, "collection")
            let targetId = try Self.required(params, "targetConnection")
            let targetDatabase = try Self.required(params, "targetDatabase")
            let targetName = try Self.required(params, "targetCollection")
            let replace = params["mode"] as? String == "replace"
            guard id != targetId || database != targetDatabase || collection != targetName else {
                throw SwiftEngineError.failure(String(localized: "la cible est la collection source", bundle: .module))
            }
            var filter = try Self.optionalDocument(params, "filter")
            if let tag = running.tag { filter["$comment"] = tag }
            // Not `reconnecting` around the loop: running it again would copy the first batches twice.
            let source = try await self.ready(id)
            try self.attach(running, to: source)
            let (target, targetCount) = try await self.beforeWrite(targetId) { session in
                try await session.cluster[targetDatabase][targetName].count()
            }
            // An empty target (a new collection, or one just dropped): nothing to look up before inserting.
            let empty = targetCount == 0
            let journaled = params["journal"] as? Bool != false
            // Replacing into a collection holding more documents than the journal's cap: say so before anything is
            // written; the request comes back with `overrideJournalLimit` once the user accepted.
            if replace, journaled, params["overrideJournalLimit"] as? Bool != true, targetCount > self.journalLimit {
                throw SwiftEngineError.overJournalLimit(count: targetCount, limit: self.journalLimit)
            }
            if empty {
                await Self.createTarget(like: source, database, collection, on: target, targetDatabase, targetName)
            }
            var journalOperation: Int64?
            var read = 0, inserted = 0, replaced = 0, skipped = 0
            /// Writes one batch; returns what it inserted, replaced and skipped.
            func write(_ batch: [Document]) async throws -> (Int, Int, Int) {
                let byId: Document = replace || !empty ? ["_id": ["$in": Self.idArray(batch)] as Document] : [:]
                if replace {
                    var journalParams: [String: Any] = ["overrideJournalLimit": true]
                    if let journalOperation { journalParams["journalOperation"] = journalOperation }
                    let entry: JournalEntry? = journaled
                        ? try await self.journalMany("copy", target, targetId, targetDatabase, targetName, byId, journalParams).0
                        : nil
                    if let entry { journalOperation = entry.operation }
                    let reply = try await Self.write(entry, applied: { $0.failure == nil }) {
                        try await Self.upsertImages(batch, target, targetDatabase, targetName)
                    }
                    if let failure = reply.failure {
                        throw SwiftEngineError.failure(
                            String(localized: "copie interrompue après \(inserted + replaced) documents écrits : \(failure)", bundle: .module)
                        )
                    }
                    return (reply.upserted, reply.restored - reply.upserted, 0)
                }
                var fresh = batch
                if !empty {
                    let taken = try await target.cluster[targetDatabase][targetName].find(byId).project(["_id": 1]).drain().compactMap { $0["_id"] }
                    let takenKeys = Set(taken.map { Self.comparableText($0) })
                    fresh = batch.filter { !takenKeys.contains(Self.comparableText($0["_id"] ?? Null())) }
                }
                guard !fresh.isEmpty else { return (0, 0, batch.count) }
                let reply = try await Self.once { try await Self.insertDocuments(fresh, target, targetDatabase, targetName) }
                if let failure = reply.failure {
                    throw SwiftEngineError.failure(
                        String(localized: "copie interrompue après \(inserted + reply.inserted) documents insérés : \(failure)", bundle: .module)
                    )
                }
                return (reply.inserted, 0, batch.count - fresh.count)
            }
            // One batch is written while the next one is read: the source and the target work at the same time.
            var pending: Task<(Int, Int, Int), Error>?
            func settle() async throws {
                guard let task = pending else { return }
                pending = nil
                let (i, r, k) = try await task.value
                inserted += i
                replaced += r
                skipped += k
                onProgress(inserted + replaced + skipped)
            }
            var batch: [Document] = []
            var bytes = 0
            do {
                for try await document in source.cluster[database][collection].find(filter).batchSize(1000) {
                    try Task.checkCancellation()
                    let size = document.makeByteBuffer().readableBytes
                    // Under the 16 MB of a command, whatever the size of the documents: the batch goes before the
                    // document that would take it over 8 MB.
                    if !batch.isEmpty, batch.count == Self.insertBatchCount || bytes + size > Self.insertBatchBytes {
                        try await settle()
                        let full = batch
                        batch = []
                        bytes = 0
                        pending = Task { try await write(full) }
                    }
                    batch.append(document)
                    bytes += size
                    read += 1
                }
                try await settle()
                if !batch.isEmpty {
                    pending = Task { try await write(batch) }
                    try await settle()
                }
            } catch {
                pending?.cancel()
                _ = try? await pending?.value
                throw error
            }
            var created = 0
            if params["indexes"] as? Bool == true {
                let listed = try await Self.command(
                    source, database, ["listIndexes": collection, "cursor": ["batchSize": 10_000] as Document], writable: false
                )
                var indexes = Document(isArray: true)
                for case let index as Document in ((listed["cursor"] as? Document)?["firstBatch"] as? Document)?.values ?? [] {
                    guard index["name"] as? String != "_id_" else { continue }
                    var copy = index
                    copy["v"] = nil
                    copy["ns"] = nil
                    indexes.append(copy)
                    created += 1
                }
                if created > 0 {
                    _ = try await Self.once {
                        try await Self.command(target, targetDatabase, ["createIndexes": targetName, "indexes": indexes])
                    }
                }
            }
            return ["copied": read, "inserted": inserted, "replaced": replaced, "skipped": skipped, "indexes": created]
        }
    }

    /// A target collection that does not exist yet is created with the source's options: capped, validation,
    /// collation, time series. What the server refuses is left out, and nothing here fails the copy: at worst the
    /// first insert creates a plain collection.
    private static func createTarget(
        like source: Session, _ database: String, _ collection: String,
        on target: Session, _ targetDatabase: String, _ targetName: String
    ) async {
        func first(_ reply: Document?) -> Document? {
            ((reply?["cursor"] as? Document)?["firstBatch"] as? Document)?.values.first as? Document
        }
        let existing = try? await command(
            target, targetDatabase, ["listCollections": 1, "filter": ["name": targetName] as Document, "nameOnly": true], writable: false
        )
        guard let existing, first(existing) == nil else { return }
        let listed = try? await command(
            source, database, ["listCollections": 1, "filter": ["name": collection] as Document], writable: false
        )
        guard let info = first(listed), let options = info["options"] as? Document,
              ["collection", "timeseries"].contains(info["type"] as? String ?? "collection") else { return }
        let groups: [[String]] = [
            ["capped", "size", "max"],
            ["collation"],
            ["validator", "validationLevel", "validationAction"],
            ["timeseries", "expireAfterSeconds"],
            ["clusteredIndex"],
        ]
        var copied: [[(String, Primitive)]] = groups.map { keys in
            keys.compactMap { key -> (String, Primitive)? in
                guard var value = options[key] else { return nil }
                if key == "clusteredIndex", var index = value as? Document {
                    index["v"] = nil
                    value = index
                }
                return (key, value)
            }
        }.filter { !$0.isEmpty }
        // A capped collection needs its size: without it, nothing of the group.
        copied.removeAll { group in group.contains { $0.0 == "capped" } && !group.contains { $0.0 == "size" } }
        while !copied.isEmpty {
            var create: Document = ["create": targetName]
            for (key, value) in copied.joined() { create[key] = value }
            if (try? await once({ try await command(target, targetDatabase, create) })) != nil { return }
            copied.removeLast()
        }
    }

    /// Writes pasted or imported documents (each with an `_id`). `mode`: `check` counts the `_id` already there,
    /// `skip` inserts only the new ones, `replace` overwrites the others, journaled first.
    private func writeDocuments(
        _ documents: [Document], id: String, database: String, collection: String, params: [String: Any]
    ) async throws -> [String: Any] {
        let filter: Document = ["_id": ["$in": Self.idArray(documents)] as Document]
        func existing(_ session: Session) async throws -> [Primitive] {
            try await session.cluster[database][collection].find(filter).project(["_id": 1]).drain().compactMap { $0["_id"] }
        }
        switch params["mode"] as? String {
        case "check":
            let found = try await self.reconnecting(id) { try await existing($0) }
            return ["count": documents.count, "existing": found.count]
        case "skip":
            let (session, taken) = try await self.beforeWrite(id) { try await existing($0) }
            // An Int32 1 and an Int64 1 are the same `_id` for MongoDB.
            let takenKeys = Set(taken.map { Self.comparableText($0) })
            let fresh = documents.filter { !takenKeys.contains(Self.comparableText($0["_id"] ?? Null())) }
            var inserted = 0
            for batch in Self.insertBatches(fresh) {
                let reply = try await Self.once { try await Self.insertDocuments(batch, session, database, collection) }
                inserted += reply.inserted
                if let failure = reply.failure {
                    throw SwiftEngineError.failure(
                        String(localized: "collage interrompu après \(inserted) documents insérés : \(failure)", bundle: .module)
                    )
                }
            }
            return ["inserted": inserted, "skipped": documents.count - fresh.count]
        case "replace":
            // The documents about to be replaced go to the journal first, as for any other write.
            let kind = params["journalKind"] as? String ?? "paste"
            let (session, (entry, _)) = try await self.beforeWrite(id) { session in
                try await self.journalMany(kind, session, id, database, collection, filter, params)
            }
            let reply = try await Self.write(entry, applied: { $0.failure == nil }) {
                try await Self.upsertImages(documents, session, database, collection)
            }
            if let failure = reply.failure {
                throw SwiftEngineError.failure(
                    String(localized: "collage interrompu : certains des \(documents.count) documents ont peut-être été écrits : \(failure)", bundle: .module)
                )
            }
            // The next batch of the same import passes it back, to journal into the same operation.
            var answer: [String: Any] = ["inserted": reply.upserted, "replaced": reply.restored - reply.upserted]
            if let entry { answer["journalOperation"] = entry.operation }
            return answer
        default:
            throw SwiftEngineError.failure(String(localized: "mode manquant : check, skip ou replace", bundle: .module))
        }
    }

    /// Records the session a query runs on, to kill it there; a query cancelled before this is not sent.
    private func attach(_ query: RunningQuery, to session: Session) throws {
        lock.withLock { query.session = session }
        try Task.checkCancellation()
    }

    /// Answers the query at once with a cancellation, then kills its operation on the server. `completion` gets
    /// `serverKilled`: false when the server refused (not enough privileges, say) and the operation may still run.
    private func cancelQuery(_ params: [String: Any], _ completion: @escaping (Result<Any, Error>) -> Void) {
        let requestId: String
        do {
            requestId = try Self.required(params, "requestId")
        } catch {
            return completion(.failure(Self.reported(error)))
        }
        let found: (query: RunningQuery, answer: ((Result<Any, Error>) -> Void)?)? = lock.withLock {
            guard let query = queries.removeValue(forKey: requestId) else { return nil }
            defer { query.completion = nil }
            return (query, query.completion)
        }
        guard let (query, answer) = found else {
            return completion(.success(["cancelled": false]))
        }
        query.task?.cancel()
        answer?(.failure(SwiftEngineError.cancelled))
        Task {
            let killed = await self.killOperations(of: query)
            completion(.success(["cancelled": true, "serverKilled": killed]))
        }
    }

    /// Kills the operations tagged by `query` with `killOp`, found in `$currentOp`, through a connection of their own.
    /// An operation not found yet is looked for again while the query runs: its command may still be on the way.
    /// Nothing to kill counts as killed.
    private func killOperations(of query: RunningQuery) async -> Bool {
        guard let tag = query.tag, let session = lock.withLock({ query.session }) else { return true }
        let connection: MongoConnection
        do {
            connection = try await session.extraConnection()
        } catch {
            return false
        }
        var killed = true
        do {
            for attempt in 0 ..< 5 {
                let operations = try await Self.operationIds(tagged: tag, on: connection)
                for operation in operations {
                    try await connection.execute(["killOp": 1, "op": operation], namespace: .administrativeCommand).assertOK()
                }
                if !operations.isEmpty || lock.withLock({ query.finished }) { break }
                if attempt < 4 { try await Task.sleep(nanoseconds: 100_000_000) }
            }
        } catch {
            killed = false
        }
        await connection.close()
        return killed
    }

    /// The `opid` of this connection's user's operations whose command (or the one that opened their cursor) carries `tag`.
    private static func operationIds(tagged tag: String, on connection: MongoConnection) async throws -> [Primitive] {
        let reply = try await connection.execute(
            [
                "aggregate": 1,
                "pipeline": [["$currentOp": ["allUsers": false] as Document] as Document] as Document,
                "cursor": ["batchSize": 10_000] as Document,
            ],
            namespace: .administrativeCommand
        )
        try reply.assertOK()
        let batch = ((try reply.getDocument())["cursor"] as? Document)?["firstBatch"] as? Document
        return (batch?.values ?? []).compactMap { value in
            guard let operation = value as? Document, let opid = operation["opid"] else { return nil }
            let commands = [operation["command"], operation["originatingCommand"]].compactMap { $0 as? Document }
            let tagged = commands.contains { command in
                (command["comment"] as? String) == tag || ((command["filter"] as? Document)?["$comment"] as? String) == tag
            }
            return tagged ? opid : nil
        }
    }

    func run(
        _ completion: @escaping (Result<Any, Error>) -> Void,
        _ work: @escaping () async throws -> Any
    ) {
        Task {
            do {
                completion(.success(try await work()))
            } catch {
                completion(.failure(Self.reported(error)))
            }
        }
    }

    static func reported(_ error: Error) -> SwiftEngineError {
        if let error = error as? SwiftEngineError {
            switch error {
            case .hostKeyChanged, .connectionLost, .cancelled, .overJournalLimit: return error
            case .unknownMethod, .failure: break
            }
        }
        return .failure(message(for: error))
    }

    /// What `connections.connect` and `connections.test` read from the params, once checked.
    struct Prepared {
        var settings: ConnectionSettings
        var ssh: SSHTunnel.Request?
        var readOnly: Bool
        var connectTimeout: TimeInterval?
        var serverSelectionTimeout: TimeInterval?
        /// A user with no password: MongoDB refuses it with a bare « authentication failed ».
        var passwordMissing = false

        /// The refusal of a login sent without its password says so, instead of reading like a wrong password.
        func explained(_ error: Error) -> Error {
            guard passwordMissing, ErrorMessages.isMongoAuthenticationFailure(error) else { return error }
            return Self.missingPassword
        }

        /// A user without a password is never sent: with SCRAM-SHA-256, MongoKitten stops the whole app on an empty
        /// password (a precondition in PBKDF2) instead of failing the login.
        func requirePassword() throws {
            if passwordMissing { throw Self.missingPassword }
        }

        private static var missingPassword: SwiftEngineError {
            .failure(ErrorMessages.missingPassword)
        }

        /// A user name with an empty password, given in the fields or in the URI.
        static func lacksPassword(_ authentication: ConnectionSettings.Authentication) -> Bool {
            switch authentication {
            case .unauthenticated:
                return false
            case .auto(let user, let password), .scramSha1(let user, let password), .scramSha256(let user, let password),
                 .mongoDBCR(let user, let password):
                return !user.isEmpty && password.isEmpty
            }
        }
    }

    static func prepare(_ params: [String: Any]) async throws -> Prepared {
        let uri = try Self.required(params, "uri")
        var ssh = try Self.sshRequest(params)
        if ssh != nil, uri.hasPrefix("mongodb+srv:") {
            throw SwiftEngineError.failure(String(localized: "mongodb+srv n’est pas pris en charge à travers un tunnel SSH.", bundle: .module))
        }
        var settings = try ConnectionSettings(uri)
        // TLS would check the certificate against 127.0.0.1, which NIOSSL refuses as a server name.
        if ssh != nil, settings.useSSL {
            throw SwiftEngineError.failure(String(localized: "le tunnel ne gère pas TLS", bundle: .module))
        }
        // NIOSSL refuses an IP address as server name; without this the error reads "Hôte injoignable.".
        if settings.useSSL, settings.hosts.contains(where: { Self.isIPAddress($0.hostname) }) {
            throw SwiftEngineError.failure(String(localized: "TLS ne fonctionne pas avec une adresse IP : utilisez le nom d’hôte du certificat.", bundle: .module))
        }
        // MongoKitten ignores these options and always verifies: say so instead of failing on the handshake.
        if settings.useSSL, !settings.verifySSLCertificates || settings.queryParameters.contains(where: {
            Self.unverifiedTLSOptions.contains($0.key.lowercased()) && $0.value.lowercased() == "true"
        }) {
            throw SwiftEngineError.failure(
                String(localized: "La vérification TLS ne peut pas être désactivée : choisissez le certificat CA du serveur.", bundle: .module)
            )
        }
        if let pem = params["caCertificate"] as? Data {
            let certificates = (try? NIOSSLCertificate.fromPEMBytes(Array(pem))) ?? []
            guard certificates.count == 1 else {
                throw SwiftEngineError.failure(
                    certificates.isEmpty
                        ? String(localized: "Certificat CA illisible : un fichier PEM est attendu.", bundle: .module)
                        : String(localized: "Le fichier CA doit contenir un seul certificat.", bundle: .module)
                )
            }
            settings.sslCaCertificate = certificates[0]
        }
        let password = params["password"] as? String ?? ""
        if let user = params["user"] as? String, !user.isEmpty {
            settings.authentication = .auto(username: user, password: password)
        }
        // MongoKitten does not read the TXT record of a mongodb+srv host, where Atlas puts authSource.
        if settings.isSRV, settings.authenticationSource == nil, let host = settings.hosts.first?.hostname {
            let records = await Self.txtRecords(of: host, dnsServer: settings.dnsServer)
            settings.authenticationSource = Self.authSource(fromTXT: records)
        }
        // Defaults: authSource is the database of the URI, and a
        // host that does not answer fails after 4 seconds instead of MongoKitten's 300.
        if settings.authenticationSource == nil {
            settings.authenticationSource = settings.targetDatabase
        }
        let connectTimeout = try Self.optionalPositiveSeconds(params, key: "connectTimeout")
        // The SSH host too waits that long at most: a host behind a VPN left off fails fast and says so.
        ssh?.connectTimeout = connectTimeout
        let serverSelectionTimeout = try Self.optionalPositiveSeconds(params, key: "serverSelectionTimeout")
        let socketTimeout = try Self.optionalPositiveSeconds(params, key: "socketTimeout")
        if settings.queryParameters["connectTimeoutMS"] == nil {
            settings.connectTimeout = connectTimeout ?? 4
        }
        if settings.queryParameters["socketTimeoutMS"] == nil, let socketTimeout {
            settings.socketTimeout = socketTimeout
        }
        return Prepared(
            settings: settings,
            ssh: ssh,
            readOnly: params["readOnly"] as? Bool == true,
            connectTimeout: connectTimeout,
            serverSelectionTimeout: serverSelectionTimeout,
            passwordMissing: Prepared.lacksPassword(settings.authentication)
        )
    }

    private func connect(_ params: [String: Any]) async throws {
        let id = try Self.required(params, "connection")
        let prepared = try await Self.prepare(params)
        await disconnect(id)
        let session = try await open(prepared)
        let previous = lock.withLock { sessions.updateValue(session, forKey: id) }
        await previous?.close()
    }

    private func open(_ prepared: Prepared) async throws -> Session {
        try prepared.requirePassword()
        do {
            return try await openSession(prepared)
        } catch {
            throw prepared.explained(error)
        }
    }

    private func openSession(_ prepared: Prepared) async throws -> Session {
        let session: Session
        if let ssh = prepared.ssh {
            guard let verifier = hostKeyVerifier else {
                throw SwiftEngineError.failure(String(localized: "vérification de la clé d’hôte SSH indisponible", bundle: .module))
            }
            session = try await Self.tunneledSession(
                try await SSHTunnel.open(ssh, verifier: verifier), prepared.settings, readOnly: prepared.readOnly,
                serverSelectionTimeout: prepared.serverSelectionTimeout
            )
        } else {
            session = try await Self.plainSession(prepared)
        }
        return Session(
            cluster: session.cluster, readOnly: session.readOnly, close: session.close,
            extraConnection: session.extraConnection, prepared: prepared
        )
    }

    /// Reopens the session of `id`, tunnel then client, with what `connect` got. Callers share the reconnection in
    /// progress; one whose failed session was already replaced gets the new one without reconnecting again.
    private func reconnect(_ id: String, after failed: Session) async throws -> Session {
        let task: Task<Session, Error> = try lock.withLock {
            if let running = reconnections[id] { return running }
            guard let current = sessions[id] else { throw SwiftEngineError.failure(String(localized: "aucune connexion", bundle: .module)) }
            if current !== failed { return Task { current } }
            let task = Task { try await self.reopen(id, failed) }
            reconnections[id] = task
            return task
        }
        return try await task.value
    }

    /// The failed session stays in place until the new one is open: while its tunnel listens, the next request
    /// fails as a lost connection again and retries, instead of finding the local port closed.
    private func reopen(_ id: String, _ failed: Session) async throws -> Session {
        defer { lock.withLock { reconnections[id] = nil } }
        guard let prepared = failed.prepared else { throw SwiftEngineError.failure(String(localized: "aucune connexion", bundle: .module)) }
        let fresh = try await open(prepared)
        let current: Session? = lock.withLock {
            guard sessions[id] === failed else { return sessions[id] }
            sessions[id] = fresh
            return fresh
        }
        guard current === fresh else {
            // Disconnected or connected again meanwhile.
            await fresh.close()
            guard let current else { throw SwiftEngineError.failure(String(localized: "aucune connexion", bundle: .module)) }
            return current
        }
        await failed.close()
        return fresh
    }

    /// Runs `work` on the session of `id`; when the connection turns out lost, reopens it once and runs `work` again.
    /// Only for what can run twice: a read, or what comes before a write is sent.
    private func reconnecting<T>(_ id: String, _ work: (Session) async throws -> T) async throws -> T {
        let session = try await ready(id)
        do {
            return try await work(session)
        } catch let error where Self.isConnectionLost(error) && !Task.isCancelled {
            return try await work(try await reconnect(id, after: session))
        }
    }

    /// A writable session with a live connection, then `prepare` (the journal): nothing of the write is sent yet,
    /// so a lost connection here is reopened and both run again. The write itself goes through `once`.
    private func beforeWrite<T>(
        _ id: String,
        _ prepare: (Session) async throws -> T
    ) async throws -> (Session, T) {
        try await reconnecting(id) { session in
            try self.assertWritable(session)
            _ = try await session.cluster.next(for: .writable)
            return (session, try await prepare(session))
        }
    }

    /// Sends a write once. Its connection may have died after the server applied it: never send it again,
    /// say that its outcome is unknown.
    private static func once<T>(_ write: () async throws -> T) async throws -> T {
        do {
            return try await write()
        } catch let error where isConnectionLost(error) {
            throw SwiftEngineError.connectionLost(
                String(localized: "Connexion perdue pendant l’écriture : elle a peut-être été appliquée. Vérifiez avant de la refaire.", bundle: .module)
            )
        }
    }

    /// The tunnel or the socket died. Not an authentication refusal, a server error, or a timeout:
    /// reconnecting would not change those.
    static func isConnectionLost(_ error: Error) -> Bool {
        switch error {
        case is TunnelClosed:
            return true
        case let error as MongoError:
            return error.reason == .connectionClosed || error.reason == .noAvailableHosts
        case ChannelError.ioOnClosedChannel, ChannelError.alreadyClosed, ChannelError.eof, ChannelError.outputClosed:
            return true
        case let error as IOError:
            return [ECONNRESET, EPIPE, ECONNABORTED, ENOTCONN].contains(error.errnoCode)
        default:
            return false
        }
    }

    static func plainSession(_ prepared: Prepared) async throws -> Session {
        let settings = prepared.settings
        let cluster: MongoCluster
        do {
            cluster = try await Self.mongoCluster(
                connectingTo: settings,
                connectTimeout: prepared.connectTimeout,
                serverSelectionTimeout: prepared.serverSelectionTimeout
            )
        } catch {
            // A certificate NIOSSL refuses closes the channel, which reads as "I/O on closed channel".
            if settings.useSSL, error is NIOSSLError || error is NIOSSLExtraError
                || error as? ChannelError == .ioOnClosedChannel
            {
                throw SwiftEngineError.failure(
                    String(localized: "Connexion TLS refusée : certificat du serveur non reconnu. Choisis le certificat CA du serveur.", bundle: .module)
                )
            }
            throw error
        }
        return Session(
            cluster: cluster, readOnly: prepared.readOnly, close: { await cluster.disconnect() },
            extraConnection: { try await cluster.next(for: [.notPooled]) }
        )
    }

    private static let unverifiedTLSOptions: Set<String> = [
        "tlsallowinvalidcertificates", "tlsallowinvalidhostnames", "tlsinsecure",
        "sslinvalidhostnameallowed", "sslallowinvalidcertificates",
    ]

    /// The text of each TXT record of `host`, or none when the lookup fails: the connection goes on without them.
    private static func txtRecords(of host: String, dnsServer: String?) async -> [String] {
        do {
            let group = MultiThreadedEventLoopGroup.singleton
            let client = try await (dnsServer.map { DNSClient.connect(on: group, host: $0) } ?? DNSClient.connect(on: group)).get()
            defer { _ = client.close() }
            let reply = try await client.sendQuery(forHost: host, type: .txt, timeout: .seconds(5)).get()
            return reply.answers.compactMap { answer in
                guard case .txt(let record) = answer else { return nil }
                return record.resource.rawValues.joined()
            }
        } catch {
            return []
        }
    }

    private static func isIPAddress(_ host: String) -> Bool {
        var v4 = in_addr()
        var v6 = in6_addr()
        return inet_pton(AF_INET, host, &v4) == 1 || inet_pton(AF_INET6, host, &v6) == 1
    }

    /// `authSource` from the options (`a=b&c=d`) of a mongodb+srv TXT record.
    static func authSource(fromTXT records: [String]) -> String? {
        for record in records {
            for option in record.split(separator: "&") {
                let pair = option.split(separator: "=", maxSplits: 1)
                if pair.count == 2, pair[0].lowercased() == "authsource",
                   let value = String(pair[1]).removingPercentEncoding, !value.isEmpty
                {
                    return value
                }
            }
        }
        return nil
    }

    /// One connection to the local port, without replica set discovery (`directConnection`),
    /// and up to 20 seconds by default to reach Mongo (MongoKitten has no `serverSelectionTimeoutMS`).
    static func tunneledSession(
        _ tunnel: SSHTunnel,
        _ settings: ConnectionSettings,
        readOnly: Bool,
        serverSelectionTimeout: TimeInterval? = nil
    ) async throws -> Session {
        let port = tunnel.port
        let pool = MongoSingleConnectionPool(
            authenticationSource: settings.authenticationSource ?? "admin",
            credentials: settings.authentication
        ) {
            try await tunnelConnection(port: port)
        }
        let selectionLimit = serverSelectionTimeout ?? 20
        let timer = Task {
            try await Task.sleep(nanoseconds: UInt64(selectionLimit * 1_000_000_000))
            await tunnel.close()
        }
        var failure: Error?
        do {
            _ = try await pool.next(for: .basic)
        } catch {
            failure = error
        }
        timer.cancel()
        let timedOut = (try? await timer.value) != nil
        if timedOut || failure != nil {
            await tunnel.close()
            if timedOut {
                let seconds = selectionLimit == selectionLimit.rounded(.towardZero)
                    ? String(Int(selectionLimit)) : String(selectionLimit)
                throw SwiftEngineError.failure(String(localized: "Mongo ne répond pas par le tunnel SSH après \(seconds) s", bundle: .module))
            }
            throw failure!
        }
        return Session(
            cluster: pool, readOnly: readOnly, close: { await tunnel.close() },
            extraConnection: {
                let connection = try await tunnelConnection(port: port)
                try await connection.authenticate(
                    clientDetails: nil,
                    using: settings.authentication,
                    to: settings.authenticationSource ?? "admin"
                )
                return connection
            }
        )
    }

    /// MongoKitten stores `connectTimeout` on `ConnectionSettings` but does not pass it to NIO; enforce it here.
    private static func mongoCluster(
        connectingTo settings: ConnectionSettings,
        connectTimeout: TimeInterval?,
        serverSelectionTimeout: TimeInterval?
    ) async throws -> MongoCluster {
        if let serverSelectionTimeout {
            return try await timedMongoCluster(settings, seconds: serverSelectionTimeout, onTimeout: String(localized: "Délai de sélection du serveur dépassé.", bundle: .module))
        }
        if let connectTimeout {
            return try await timedMongoCluster(settings, seconds: connectTimeout, onTimeout: String(localized: "Délai de connexion dépassé.", bundle: .module))
        }
        return try await MongoCluster(connectingTo: settings)
    }

    private static func timedMongoCluster(
        _ settings: ConnectionSettings,
        seconds: TimeInterval,
        onTimeout: String
    ) async throws -> MongoCluster {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<MongoCluster, Error>) in
            let gate = NSLock()
            var finished = false
            func finish(_ result: Result<MongoCluster, Error>) {
                gate.lock()
                defer { gate.unlock() }
                guard !finished else { return }
                finished = true
                continuation.resume(with: result)
            }
            Task.detached {
                do {
                    finish(.success(try await MongoCluster(connectingTo: settings)))
                } catch {
                    finish(.failure(error))
                }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + seconds) {
                finish(.failure(SwiftEngineError.failure(onTimeout)))
            }
        }
    }

    /// `MongoConnection.connect(settings:)` starts an event loop group per call and never shuts it down;
    /// the pool calls this again each time the tunnel drops. Pending queries fail when the tunnel closes
    /// instead of waiting for MongoKitten's 30 s query timeout.
    private static func tunnelConnection(port: Int) async throws -> MongoConnection {
        let context = MongoClientContext(logger: Logger(label: "lucarne.tunnel"))
        let channel = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .channelInitializer { MongoConnection.addHandlers(to: $0, context: context) }
            .connect(host: "127.0.0.1", port: port)
            .get()
        channel.closeFuture.whenComplete { _ in
            Task { await context.cancelQueries(TunnelClosed()) }
        }
        return MongoConnection(channel: channel, context: context)
    }

    /// Closes every open connection, each client then its SSH tunnel, for a clean quit. `completion` runs,
    /// on any thread, once they are all closed.
    public func closeAll(completion: @escaping () -> Void) {
        let open = lock.withLock { () -> [Session] in
            let all = Array(sessions.values)
            sessions.removeAll()
            return all
        }
        Task {
            await withTaskGroup(of: Void.self) { group in
                for session in open { group.addTask { await session.close() } }
            }
            completion()
        }
    }

    private func disconnect(_ id: String) async {
        let session = lock.withLock { sessions.removeValue(forKey: id) }
        await session?.close()
    }

    private func session(_ id: String) throws -> Session {
        guard let session = lock.withLock({ sessions[id] }) else {
            throw SwiftEngineError.failure(String(localized: "aucune connexion", bundle: .module))
        }
        return session
    }

    /// The session of `id`, after the reconnection in progress if there is one.
    private func ready(_ id: String) async throws -> Session {
        if let running = lock.withLock({ reconnections[id] }) {
            return try await running.value
        }
        return try session(id)
    }

    private func assertWritable(_ session: Session) throws {
        if session.readOnly {
            throw SwiftEngineError.failure(String(localized: "lecture seule", bundle: .module))
        }
    }

    /// Opened on first use, so that a journal that cannot open fails the write, not the app launch.
    private func journal() throws -> Journal? {
        guard let journalURL else { return nil }
        return try lock.withLock {
            if let openedJournal, openedJournal.isCurrent { return openedJournal }
            let journal = try Journal(url: journalURL)
            openedJournal = journal
            return journal
        }
    }

    private func requiredJournal() throws -> Journal {
        guard let journal = try journal() else { throw SwiftEngineError.failure(String(localized: "journal indisponible", bundle: .module)) }
        return journal
    }

    private struct JournalEntry {
        let journal: Journal
        let operation: Int64

        /// The write already ran: when its outcome cannot be recorded, the operation stays `pending`, which is still true.
        func settle(applied: Bool) {
            try? journal.settle(operation: operation, applied: applied)
        }
    }

    /// Commits the documents matched by `filter` to the journal before the write: when this throws,
    /// the write must not run. One operation per call, whatever the number of documents.
    private func journalBefore(
        _ kind: String,
        _ session: Session,
        _ connection: String,
        _ database: String,
        _ collection: String,
        _ filter: Document
    ) async throws -> JournalEntry? {
        guard let journal = try journal() else { return nil }
        let journalLimit = self.journalLimit
        let target = session.cluster[database][collection]
        let documents = try await target.find(filter).limit(journalLimit + 1).drain()
        if documents.count > journalLimit {
            let count = try await target.count(filter)
            throw SwiftEngineError.failure(
                String(localized: "\(count) documents concernés, au-delà du plafond du journal (\(journalLimit)) : écriture refusée", bundle: .module)
            )
        }
        let operation = try journal.record(
            connection: connection,
            database: database,
            collection: collection,
            kind: kind,
            filter: filter,
            documents: documents
        )
        return JournalEntry(journal: journal, operation: operation)
    }

    /// Like `journalBefore`, for a filter that may match many documents: reads them all, commits them to the
    /// journal, and returns their `_id`s, the only documents the write may touch. Nothing matched, nothing journaled.
    /// Above `journalLimit` it is refused, unless the request has `overrideJournalLimit`: then every document is
    /// journaled all the same, only the cap is lifted.
    private func journalMany(
        _ kind: String,
        _ session: Session,
        _ connection: String,
        _ database: String,
        _ collection: String,
        _ filter: Document,
        _ params: [String: Any]
    ) async throws -> (JournalEntry?, [Primitive]) {
        let target = session.cluster[database][collection]
        let journalLimit = self.journalLimit
        let overridden = params["overrideJournalLimit"] as? Bool == true
        var query = target.find(filter)
        if !overridden { query = query.limit(journalLimit + 1) }
        let documents = try await query.drain()
        if !overridden, documents.count > journalLimit {
            throw SwiftEngineError.overJournalLimit(count: try await target.count(filter), limit: journalLimit)
        }
        guard !documents.isEmpty else { return (nil, []) }
        let ids = documents.compactMap { $0["_id"] }
        guard let journal = try journal() else { return (nil, ids) }
        // A later batch of a copy or an import: its documents join the operation of the first batch.
        if let existing = Self.number(params["journalOperation"]).map({ Int64($0) }) {
            try journal.append(operation: existing, documents: documents)
            return (JournalEntry(journal: journal, operation: existing), ids)
        }
        let operation = try journal.record(
            connection: connection,
            database: database,
            collection: collection,
            kind: kind,
            filter: filter,
            documents: documents,
            author: params["author"] as? String
        )
        return (JournalEntry(journal: journal, operation: operation), ids)
    }

    /// What a bulk write did: `failure` is the reason it stopped before the end.
    private struct ManyReply {
        var matched = 0
        var changed = 0
        var failure: String?
    }

    /// A command carries at most 16 MB: the `_id`s go by batches, each one sent once.
    private static let batchSize = 10_000

    /// Sends `send` for each batch of `ids` with `filter` narrowed to them, and stops at the first batch that fails.
    /// `send` returns the matched and changed counts, and the reason it failed if it did.
    private static func writeInBatches(
        _ ids: [Primitive],
        _ filter: Document,
        _ send: (Document) async throws -> (Int, Int, String?)
    ) async throws -> ManyReply {
        var reply = ManyReply()
        for start in stride(from: 0, to: ids.count, by: batchSize) {
            var batch = Document(isArray: true)
            for id in ids[start ..< min(start + batchSize, ids.count)] { batch.append(id) }
            let narrowed: Document = ["$and": [filter, ["_id": ["$in": batch] as Document] as Document] as Document]
            let (matched, changed, failure) = try await send(narrowed)
            reply.matched += matched
            reply.changed += changed
            if let failure {
                reply.failure = failure
                break
            }
        }
        return reply
    }

    private static func writeError(_ errors: [MongoWriteError]?) -> String {
        errors?.first?.message ?? String(localized: "écriture refusée", bundle: .module)
    }

    private static func checkMany(_ reply: ManyReply, of total: Int) throws {
        if let failure = reply.failure {
            // The counts of a statement that failed do not include what it wrote before the error.
            throw SwiftEngineError.failure(
                String(localized: "écriture interrompue : certains des \(total) documents ont peut-être été écrits : \(failure)", bundle: .module)
            )
        }
    }

    /// A bulk write the user chose to send without the journal, past its cap: nothing can be restored from the
    /// history. Only the app sets it, after asking.
    private static func unjournaled(_ params: [String: Any]) -> Bool {
        params["unjournaled"] as? Bool == true
    }

    /// The filter of a bulk write must be given, `{}` included: a missing one is not read as "every document".
    private static func manyFilter(_ params: [String: Any]) throws -> Document {
        guard params["filter"] != nil else { throw SwiftEngineError.failure(String(localized: "filter manquant", bundle: .module)) }
        return try optionalDocument(params, "filter")
    }

    /// Only operators: a document without them would replace every matched document, an array is a pipeline.
    private static func manyUpdate(_ params: [String: Any]) throws -> Document {
        if params["update"] is [Any] {
            throw SwiftEngineError.failure(String(localized: "pipeline d’agrégation non pris en charge : utilisez des opérateurs ($set, $unset, $inc…)", bundle: .module))
        }
        let update = try requiredDocument(params, "update")
        guard !update.isEmpty else { throw SwiftEngineError.failure(String(localized: "update vide", bundle: .module)) }
        guard update.keys.allSatisfy({ $0.hasPrefix("$") }) else {
            throw SwiftEngineError.failure(String(localized: "update sans opérateur : un document de remplacement est refusé ($set, $unset, $inc…)", bundle: .module))
        }
        return update
    }

    private static func write<Reply>(
        _ entry: JournalEntry?,
        applied: (Reply) -> Bool,
        _ work: () async throws -> Reply
    ) async throws -> Reply {
        let reply: Reply
        do {
            reply = try await once(work)
        } catch {
            // Maybe applied: the operation stays `pending`, neither `applied` nor `failed`.
            if case SwiftEngineError.connectionLost = error { throw error }
            entry?.settle(applied: false)
            throw error
        }
        entry?.settle(applied: applied(reply))
        return reply
    }

    private static func applied(_ reply: UpdateReply) -> Bool {
        reply.ok == 1 && (reply.writeErrors ?? []).isEmpty
    }

    /// The images of an operation to put back: all of them, or those whose `_id` is in `ids`, as `journal.documents`
    /// shows them (relaxed Extended JSON). Within an operation two `_id`s never differ by their type alone.
    private static func restoredImages(_ documents: [Document], _ ids: Any?) throws -> [Document] {
        var images = documents
        if let ids {
            guard let list = ids as? [Any] else { throw SwiftEngineError.failure(String(localized: "ids illisible", bundle: .module)) }
            let shown = documents.map { (EJSON.object(from: $0)["_id"] ?? NSNull()) as AnyObject }
            guard list.allSatisfy({ id in shown.contains { (id as AnyObject).isEqual($0) } }) else {
                throw SwiftEngineError.failure(String(localized: "document absent de l’opération", bundle: .module))
            }
            images = zip(documents, shown).filter { image, shown in list.contains { ($0 as AnyObject).isEqual(shown) } }
                .map(\.0)
        }
        guard !images.isEmpty, images.allSatisfy({ $0["_id"] != nil }) else {
            throw SwiftEngineError.failure(String(localized: "aucun document à restaurer", bundle: .module))
        }
        return images
    }

    private static let clipboardLimit = 10_000

    // MARK: - New _id

    /// An `_id` as Meteor makes them.
    static func isMeteorId(_ value: Primitive?) -> Bool {
        guard let text = value as? String else { return false }
        return MeteorId.isValid(text)
    }

    /// How a new `_id` is made in this collection: a Meteor id when the first documents already have one (an app
    /// would not find an ObjectId among them), else an ObjectId, as MongoDB does.
    static func idMaker(_ session: Session, _ database: String, _ collection: String) async throws -> () -> Primitive {
        let sample = try await session.cluster[database][collection].find().project(["_id": 1]).limit(3).drain()
        guard !sample.isEmpty, sample.allSatisfy({ isMeteorId($0["_id"]) }) else { return { ObjectId() } }
        return { MeteorId.make() }
    }

    /// The document with an `_id` first, made by `newId`, when it has none.
    static func withId(_ document: Document, _ newId: () -> Primitive) -> Document {
        guard document["_id"] == nil else { return document }
        var withId: Document = ["_id": newId()]
        for pair in document.pairs { withId[pair.key] = pair.value }
        return withId
    }

    /// Documents from the clipboard: a JSON array or one object, Extended JSON canonical or relaxed (shell syntax
    /// too), keys in order. A document without `_id` gets one from `newId` (an ObjectId by default); two with the
    /// same `_id` are refused.
    static func pastedDocuments(_ text: String, newId: () -> Primitive = { ObjectId() }) throws -> [Document] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let values: [Any]
        do {
            values = trimmed.hasPrefix("[") ? try ShellSyntax.parseArray(trimmed) : [try ShellSyntax.parseOrdered(trimmed)]
        } catch ShellSyntax.Error.syntax(let message, let position) {
            throw SwiftEngineError.failure(String(localized: "presse-papiers illisible : \(message) (position \(position))", bundle: .module))
        }
        guard !values.isEmpty else { throw SwiftEngineError.failure(String(localized: "presse-papiers : aucun document", bundle: .module)) }
        guard values.count <= clipboardLimit else {
            throw SwiftEngineError.failure(String(localized: "au plus \(clipboardLimit) documents à la fois", bundle: .module))
        }
        var seen = Set<String>()
        return try values.enumerated().map { index, value in
            guard let object = value as? OrderedObject else {
                let number = index + 1
                throw SwiftEngineError.failure(String(localized: "presse-papiers : l’élément \(number) n’est pas un document", bundle: .module))
            }
            var document = try EJSON.document(from: object)
            document = Self.withId(document, newId)
            guard seen.insert(comparableText(document["_id"]!, sortKeys: false)).inserted else {
                let number = index + 1
                throw SwiftEngineError.failure(String(localized: "presse-papiers : _id en double, élément \(number)", bundle: .module))
            }
            return document
        }
    }

    /// An insert carries at most this many documents, or bytes: well under the 16 MB of a command.
    static let insertBatchCount = 1000
    static let insertBatchBytes = 8_000_000

    /// `documents` cut into batches of `insertBatchCount` documents or `insertBatchBytes` bytes, a document bigger
    /// than that alone in its own.
    static func insertBatches(_ documents: [Document]) -> [[Document]] {
        var batches: [[Document]] = []
        var batch: [Document] = []
        var bytes = 0
        for document in documents {
            let size = document.makeByteBuffer().readableBytes
            if !batch.isEmpty, batch.count == insertBatchCount || bytes + size > insertBatchBytes {
                batches.append(batch)
                batch = []
                bytes = 0
            }
            batch.append(document)
            bytes += size
        }
        if !batch.isEmpty { batches.append(batch) }
        return batches
    }

    private static func idArray(_ images: [Document]) -> Document {
        bsonArray(images.compactMap { $0["_id"] })
    }

    /// A BSON array with its keys written out: `Document.append` counts the elements already there at each call,
    /// which makes an array of a thousand documents cost a million steps.
    static func bsonArray(_ values: [Primitive]) -> Document {
        var array = Document(isArray: true)
        for (index, value) in values.enumerated() {
            array.appendValue(value, forKey: String(index))
        }
        return array
    }

    /// `insert` sent as a raw command, the documents as they are: MongoKitten's `insertMany` encodes them one
    /// `append` at a time. Returns the count inserted and the first write error.
    private static func insertDocuments(
        _ documents: [Document], _ session: Session, _ database: String, _ collection: String
    ) async throws -> (inserted: Int, failure: String?) {
        let reply = try await command(session, database, [
            "insert": collection, "documents": bsonArray(documents), "ordered": true,
        ])
        return (Int(number(reply["n"]) ?? 0), firstWriteError(reply))
    }

    private static func firstWriteError(_ reply: Document) -> String? {
        guard let errors = reply["writeErrors"] as? Document, let first = errors.values.first as? Document else {
            if let concern = reply["writeConcernError"] as? Document { return concern["errmsg"] as? String ?? "writeConcernError" }
            return nil
        }
        return first["errmsg"] as? String ?? String(localized: "écriture refusée", bundle: .module)
    }

    /// What `upsertImages` wrote: `restored` documents, `upserted` of them inserted again.
    private struct RestoreReply {
        var restored = 0
        var upserted = 0
        var failure: String?
    }

    /// Replaces each document by its `_id` with the image, raw BSON as journaled, inserting it when it is gone.
    /// In batches, each one sent once, stopping at the first that fails.
    private static func upsertImages(
        _ images: [Document],
        _ session: Session,
        _ database: String,
        _ collection: String
    ) async throws -> RestoreReply {
        var reply = RestoreReply()
        var requests: [Primitive] = []
        var bytes = 0
        // A raw `update`: MongoKitten's `UpdateCommand` encodes its requests one `append` at a time.
        func send() async throws {
            let result = try await command(session, database, [
                "update": collection, "updates": bsonArray(requests), "ordered": true,
            ])
            reply.restored += Int(number(result["n"]) ?? 0)
            reply.upserted += (result["upserted"] as? Document)?.count ?? 0
            reply.failure = firstWriteError(result)
            requests = []
            bytes = 0
        }
        for image in images {
            let size = image.makeData().count
            if !requests.isEmpty, requests.count == 1000 || bytes + size > 8_000_000 {
                try await send()
                if reply.failure != nil { return reply }
            }
            var query = Document()
            query["_id"] = image["_id"]
            requests.append(["q": query, "u": image, "upsert": true] as Document)
            bytes += size
        }
        try await send()
        return reply
    }

    private static func operationObject(from operation: Journal.Operation) -> [String: Any] {
        var document = Document()
        document["id"] = Int(operation.id)
        document["connection"] = operation.connection
        document["database"] = operation.database
        document["collection"] = operation.collection
        document["kind"] = operation.kind
        document["date"] = operation.date
        document["filter"] = operation.filter
        document["documentCount"] = operation.documentCount
        document["status"] = operation.status
        if let author = operation.author { document["author"] = author }
        return EJSON.object(from: document)
    }

    private static func required(_ params: [String: Any], _ key: String) throws -> String {
        guard let value = params[key] as? String, !value.isEmpty else {
            throw SwiftEngineError.failure(String(localized: "\(key) manquant", bundle: .module))
        }
        return value
    }

    private static func sshRequest(_ params: [String: Any]) throws -> SSHTunnel.Request? {
        guard let value = params["ssh"] else { return nil }
        guard let ssh = value as? [String: Any] else { throw SwiftEngineError.failure(String(localized: "ssh illisible", bundle: .module)) }
        guard let port = number(ssh["mongoPort"]), port >= 1, port <= 65535 else {
            throw SwiftEngineError.failure(String(localized: "port Mongo manquant", bundle: .module))
        }
        if ssh["password"] != nil {
            throw SwiftEngineError.failure(SSHTunnel.passwordRefused)
        }
        func optional(_ key: String) -> String? {
            guard let text = ssh[key] as? String, !text.isEmpty else { return nil }
            return text
        }
        return SSHTunnel.Request(
            host: try required(ssh, "host"),
            user: optional("user"),
            mongoHost: try required(ssh, "mongoHost"),
            mongoPort: Int(port),
            passphrase: optional("passphrase"),
            config: ssh["config"] as? String ?? "",
            privateKey: ssh["privateKey"] as? Data,
            jumpPrivateKey: ssh["jumpPrivateKey"] as? Data
        )
    }

    /// The commands `db.runCommand` may send from the console: reading only.
    static let readCommands: Set<String> = [
        "ping", "buildinfo", "serverstatus", "hostinfo", "dbstats", "collstats", "listcollections", "listindexes",
        "count", "distinct", "find", "explain", "currentop", "connectionstatus", "getparameter", "ismaster", "hello",
        "top", "listdatabases", "getlog", "replsetgetstatus", "datasize", "features",
    ]

    private static let pageLimit = 50

    private static func hasObjectKeys(_ params: [String: Any], _ key: String) -> Bool {
        guard let object = params[key] as? [String: Any] else { return false }
        return !object.isEmpty
    }

    private static func optionalDocument(_ params: [String: Any], _ key: String) throws -> Document {
        guard let value = params[key] else { return Document() }
        if let ordered = value as? OrderedObject { return try EJSON.document(from: ordered) }
        guard let object = value as? [String: Any] else {
            throw SwiftEngineError.failure(String(localized: "\(key) illisible", bundle: .module))
        }
        if key == "filter", let selection = try selectionFilter(object) { return selection }
        return try EJSON.document(from: object)
    }

    /// The document of an insert or a replace: `text` in shell syntax (order and types as written: `3.0` a double,
    /// `5` an Int32, `NumberLong("5")` an Int64), else `document`.
    private static func documentOrText(_ params: [String: Any]) throws -> Document {
        guard let text = params["text"] as? String else { return try requiredDocument(params, "document") }
        do {
            return try EJSON.document(from: try ShellSyntax.parseOrdered(text))
        } catch ShellSyntax.Error.syntax(let message, let position) {
            throw SwiftEngineError.failure(String(localized: "document illisible : \(message) (position \(position))", bundle: .module))
        } catch let failure as EJSON.Failure {
            let message = failure.description
            throw SwiftEngineError.failure(String(localized: "document illisible : \(message)", bundle: .module))
        }
    }

    private static func requiredDocument(_ params: [String: Any], _ key: String) throws -> Document {
        guard params[key] != nil else {
            throw SwiftEngineError.failure(String(localized: "\(key) manquant", bundle: .module))
        }
        return try optionalDocument(params, key)
    }

    private static func idFilter(_ params: [String: Any]) throws -> Document {
        guard let id = params["id"] else {
            throw SwiftEngineError.failure(String(localized: "id manquant", bundle: .module))
        }
        let filter = try EJSON.document(from: ["_id": id])
        // Mongo forbids `$` subfields in an `_id`: one here is a query operator that could match many documents.
        if let value = filter["_id"], containsOperator(value) {
            throw SwiftEngineError.failure(String(localized: "id invalide : opérateur $ refusé", bundle: .module))
        }
        return idCondition(filter["_id"] ?? Null())
    }

    /// `set` with each number cast to the numeric type the field has in `current` (a NumberLong edited to 6 stays
    /// a NumberLong) when the value fits that type exactly; else as given.
    static func keepingNumericTypes(_ set: Document, of current: Document) -> Document {
        var result = Document()
        for pair in set.pairs {
            let existing = DocumentExporter.value(at: pair.key, in: current)
            result[pair.key] = existing.flatMap { numeric(pair.value, as: $0) } ?? pair.value
        }
        return result
    }

    /// `value` (an Int32, Int64 or double) as the numeric type of `model`, when it holds the same value; nil otherwise.
    private static func numeric(_ value: Primitive, as model: Primitive) -> Primitive? {
        let integer: Int64?
        let double: Double?
        switch value {
        case let value as Int32: integer = Int64(value); double = Double(exactly: value)
        case let value as Int: integer = Int64(value); double = Double(exactly: value)
        case let value as Double: integer = Int64(exactly: value); double = value
        default: return nil
        }
        switch model {
        case is Int32: return integer.flatMap { Int32(exactly: $0) }
        case is Int: return integer.map { Int($0) }
        case is Double: return double
        case is Decimal128:
            let text: String
            if let integer { text = String(integer) } else if let double, double.isFinite { text = "\(double)" } else { return nil }
            return try? EJSON.document(from: ["v": ["$numberDecimal": text]])["v"]
        default: return nil
        }
    }

    /// Whether `value` is a subdocument whose fields can be matched one by one: no key the dotted path would misread.
    private static func isMatchableDocument(_ value: Primitive) -> Bool {
        guard let document = value as? Document, !document.isArray else { return false }
        return document.keys.allSatisfy { !$0.isEmpty && !$0.contains(".") && !$0.hasPrefix("$") }
    }

    /// The filter of one `_id` sent by the app. An `_id` that is a subdocument came through a dictionary, which
    /// sorted its keys, while the server compares subdocuments key order included: it is matched field by field
    /// (`_id.<key>`), with as many keys, whatever their order. Any other `_id` is matched as it is.
    static func idCondition(_ value: Primitive) -> Document {
        guard let document = value as? Document, isMatchableDocument(document) else {
            var filter = Document()
            filter["_id"] = value
            return filter
        }
        var filter = Document()
        var checks: [Primitive] = []
        func visit(_ document: Document, _ path: String) {
            let field = "$" + path
            let size: Document = [
                "$cond": bsonArray([
                    ["$eq": bsonArray([["$type": field] as Document, "object"])] as Document,
                    ["$size": ["$objectToArray": field] as Document] as Document,
                    Int32(-1),
                ]),
            ]
            checks.append(["$eq": bsonArray([size, Int32(document.count)])] as Document)
            for pair in document.pairs {
                let path = path + "." + pair.key
                if let child = pair.value as? Document, isMatchableDocument(child) {
                    visit(child, path)
                } else {
                    filter[path] = pair.value
                }
            }
        }
        visit(document, "_id")
        filter["$expr"] = checks.count == 1 ? checks[0] : ["$and": bsonArray(checks)] as Document
        return filter
    }

    /// The filter of several `_id`s sent by the app: `$in` for the plain ones, `idCondition` for each subdocument.
    static func idsFilter(_ ids: [Primitive]) -> Document {
        var scalars: [Primitive] = []
        var branches: [Primitive] = []
        for id in ids {
            if isMatchableDocument(id) { branches.append(idCondition(id)) } else { scalars.append(id) }
        }
        let plain: Document = ["_id": ["$in": bsonArray(scalars)] as Document]
        if branches.isEmpty { return plain }
        if !scalars.isEmpty { branches.insert(plain, at: 0) }
        if branches.count == 1, let only = branches[0] as? Document { return only }
        return ["$or": bsonArray(branches)]
    }

    /// `{ _id: { $in: [...] } }` from the app (a selection), as a dictionary: rewritten with `idsFilter` when one of
    /// the `_id`s is a subdocument, whose key order the dictionary lost. Nil for any other filter.
    private static func selectionFilter(_ object: [String: Any]) throws -> Document? {
        guard object.count == 1, let condition = object["_id"] as? [String: Any], condition.count == 1,
              let list = condition["$in"] as? [Any] else { return nil }
        let ids = try list.map { try EJSON.document(from: ["_id": $0])["_id"] ?? Null() }
        guard ids.contains(where: isMatchableDocument) else { return nil }
        return idsFilter(ids)
    }

    /// The text two `_id`s share when MongoDB takes them for the same: numbers by value whatever their type
    /// (Int32, Int64, Double, Decimal128), subdocuments with their keys sorted when `sortKeys`.
    static func comparableText(_ value: Primitive, sortKeys: Bool = true) -> String {
        if let number = numberText(value) { return number }
        if let document = value as? Document {
            if document.isArray {
                return "[" + document.values.map { comparableText($0, sortKeys: sortKeys) }.joined(separator: ",") + "]"
            }
            let pairs = sortKeys ? document.pairs.sorted { $0.key < $1.key } : Array(document.pairs)
            return "{" + pairs.map { EJSON.quoted($0.key) + ":" + comparableText($0.value, sortKeys: sortKeys) }.joined(separator: ",") + "}"
        }
        return EJSON.text(fromValue: value, canonical: true)
    }

    private static func numberText(_ value: Primitive) -> String? {
        switch value {
        case let value as Int32: return "#\(value)"
        case let value as Int: return "#\(value)"
        case let value as Double:
            if value.isNaN { return "#NaN" }
            if let integer = Int(exactly: value) { return "#\(integer)" }
            return "#" + EJSON.doubleText(value)
        case let value as Decimal128:
            let text = EJSON.decimalText(value)
            guard let decimal = Decimal(string: text, locale: Locale(identifier: "en_US_POSIX")), !decimal.isNaN else {
                return "#" + text
            }
            var whole = Decimal()
            var source = decimal
            NSDecimalRound(&whole, &source, 0, .plain)
            if whole == decimal, decimal >= Decimal(Int64.min), decimal <= Decimal(Int64.max) {
                return "#\(NSDecimalNumber(decimal: decimal).int64Value)"
            }
            // A fraction: a Decimal128 and a double rarely hold the same value, they are kept apart.
            return "#d" + decimal.description
        default:
            return nil
        }
    }

    private static func containsOperator(_ value: Primitive) -> Bool {
        guard let document = value as? Document else { return false }
        if !document.isArray, document.keys.contains(where: { $0.hasPrefix("$") }) { return true }
        return document.values.contains(where: containsOperator)
    }

    private static func ejsonValueObject(_ value: Primitive) -> Any {
        var wrapper = Document()
        wrapper["v"] = value
        return EJSON.object(from: wrapper)["v"] as Any
    }

    private static func checkWrite(_ ok: Int) throws {
        if ok != 1 {
            throw SwiftEngineError.failure(String(localized: "écriture refusée", bundle: .module))
        }
    }

    private static func number(_ value: Any?) -> Double? {
        // Like JSON `typeof === "number"`: booleans are not numbers.
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        return number.doubleValue
    }

    private static func optionalPositiveSeconds(_ params: [String: Any], key: String) throws -> TimeInterval? {
        guard let value = params[key] else { return nil }
        let seconds: Double
        if let number = number(value) {
            seconds = number
        } else if let integer = value as? Int {
            seconds = Double(integer)
        } else if let double = value as? Double {
            seconds = double
        } else {
            throw SwiftEngineError.failure(String(localized: "\(key) invalide", bundle: .module))
        }
        guard seconds.isFinite, seconds > 0 else {
            throw SwiftEngineError.failure(String(localized: "\(key) invalide", bundle: .module))
        }
        return seconds
    }

    /// The top-level keys of `documents` in the order they first appear. The relaxed objects sent beside it
    /// are dictionaries and forget that order; the results table shows its columns in it.
    static func fieldOrder(_ documents: [Document]) -> [String] {
        var seen = Set<String>()
        var order: [String] = []
        for document in documents {
            for key in document.keys where seen.insert(key).inserted {
                order.append(key)
            }
        }
        return order
    }

    private static func clampSkip(_ skip: Double) -> Int {
        guard skip.isFinite, skip >= 1 else { return 0 }
        return Int(min(skip.rounded(.down), 10_000_000))
    }

    private static func clampLimit(_ limit: Double) -> Int {
        guard limit.isFinite, limit >= 1 else { return pageLimit }
        // No cap: as many documents as asked for, as Studio 3T does.
        return Int(min(limit.rounded(.down), Double(Int32.max)))
    }

    private static func pipelineParam(_ params: [String: Any], _ key: String) throws -> [Document] {
        guard let value = params[key] else {
            throw SwiftEngineError.failure(String(localized: "\(key) requis", bundle: .module))
        }
        guard let array = value as? [Any] else {
            throw SwiftEngineError.failure(String(localized: "\(key) requis", bundle: .module))
        }
        return try array.map { item in
            if let ordered = item as? OrderedObject { return try EJSON.document(from: ordered) }
            guard let object = item as? [String: Any] else {
                throw SwiftEngineError.failure(String(localized: "\(key) requis", bundle: .module))
            }
            return try EJSON.document(from: object)
        }
    }

    /// The index as the server lists it, plus `keys`: its fields in order, as `[field, direction]` pairs.
    private static func indexObject(from index: Document) -> [String: Any] {
        var object = EJSON.object(from: index)
        if let key = index["key"] as? Document {
            object["keys"] = key.pairs.map { [$0.key, EJSON.object(from: ["v": $0.value])["v"] ?? NSNull()] }
        }
        return object
    }

    /// `keys` is an array of `[field, direction]` pairs: an index on several fields depends on their order,
    /// which a dictionary does not keep. Options: `name`, `unique`, `sparse`, `hidden`, `expireAfterSeconds`.
    static func indexSpecification(_ params: [String: Any]) throws -> Document {
        guard let pairs = params["keys"] as? [Any], !pairs.isEmpty else { throw SwiftEngineError.failure(String(localized: "keys manquant", bundle: .module)) }
        var key = Document()
        var nameParts: [String] = []
        for pair in pairs {
            guard let pair = pair as? [Any], pair.count == 2, let field = pair[0] as? String, !field.isEmpty else {
                throw SwiftEngineError.failure(String(localized: "keys illisible", bundle: .module))
            }
            guard key[field] == nil else { throw SwiftEngineError.failure(String(localized: "champ en double dans l’index : \(field)", bundle: .module)) }
            let value: Primitive
            let label: String
            if let direction = number(pair[1]), direction == 1 || direction == -1 {
                value = Int32(direction)
                label = direction == 1 ? "1" : "-1"
            } else if let kind = pair[1] as? String, ["text", "2dsphere", "2d", "hashed"].contains(kind) {
                value = kind
                label = kind
            } else {
                throw SwiftEngineError.failure(String(localized: "direction invalide pour \(field) : 1, -1, \"text\", \"2dsphere\", \"2d\" ou \"hashed\"", bundle: .module))
            }
            key[field] = value
            nameParts.append("\(field)_\(label)")
        }
        var index: Document = ["key": key]
        let name = (params["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? nameParts.joined(separator: "_")
        index["name"] = name
        if params["unique"] as? Bool == true { index["unique"] = true }
        if params["sparse"] as? Bool == true { index["sparse"] = true }
        if params["hidden"] as? Bool == true { index["hidden"] = true }
        if params["expireAfterSeconds"] != nil {
            guard let seconds = number(params["expireAfterSeconds"]), seconds >= 0, seconds <= 2_147_483_647,
                  seconds == seconds.rounded() else {
                throw SwiftEngineError.failure(String(localized: "expireAfterSeconds invalide", bundle: .module))
            }
            guard pairs.count == 1 else { throw SwiftEngineError.failure(String(localized: "un index TTL porte sur un seul champ", bundle: .module)) }
            index["expireAfterSeconds"] = Int32(seconds)
        }
        if params["partialFilterExpression"] != nil {
            let partial = try optionalDocument(params, "partialFilterExpression")
            if !partial.keys.isEmpty { index["partialFilterExpression"] = partial }
        }
        if params["collation"] != nil {
            let collation = try optionalDocument(params, "collation")
            if !collation.keys.isEmpty { index["collation"] = collation }
        }
        return index
    }

    /// Whether two index definitions differ only by what `collMod` changes in place: the TTL and hidden.
    /// Numbers by value (`1`, `1.0` and `NumberLong(1)` are the same direction), keys in their order.
    static func indexText(_ value: Primitive?) -> String {
        value.map { comparableText($0, sortKeys: false) } ?? ""
    }

    static func onlyCollModChanges(_ old: Document, _ new: Document) -> Bool {
        // `unique: false` and `sparse: false` are as good as nothing.
        func text(_ document: Document, _ key: String) -> String {
            if ["unique", "sparse"].contains(key), document[key] as? Bool == false { return "" }
            return indexText(document[key])
        }
        for key in ["key", "name", "unique", "sparse", "partialFilterExpression", "collation"] where text(old, key) != text(new, key) {
            return false
        }
        // collMod changes a TTL, it does not add or remove one.
        return (old["expireAfterSeconds"] == nil) == (new["expireAfterSeconds"] == nil)
    }

    /// Runs a database command and returns its reply, an error when the server refuses it.
    /// A new collection name: not empty, no `$`, no NUL, not `system.` (MongoDB's own rules).
    private static func collectionName(_ params: [String: Any], _ key: String) throws -> String {
        let name = try required(params, key).trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, !name.contains("$"), !name.contains("\u{0}"), !name.hasPrefix("system.") else {
            throw SwiftEngineError.failure(String(localized: "nom de collection invalide : \(name)", bundle: .module))
        }
        return name
    }

    /// Size figures of each collection, from `$collStats` (summed over the shards). A view, or a collection
    /// the user may not read the stats of, is left out rather than failing the others.
    /// The size of each index (`sizes`, bytes, summed over shards) and its use since the server started
    /// (`usage`: `ops` and `since`, summed over shards). Either may be missing: a user without the right to run
    /// `$collStats` or `$indexStats` still sees the indexes.
    private static func indexStats(_ session: Session, _ database: String, _ collection: String) async throws -> [String: Any] {
        func batch(_ stage: Document) async -> [Document] {
            let reply = try? await command(
                session, database, ["aggregate": collection, "pipeline": [stage] as Document, "cursor": [:] as Document], writable: false
            )
            return (((reply?["cursor"] as? Document)?["firstBatch"] as? Document)?.values ?? []).compactMap { $0 as? Document }
        }
        var sizes: [String: Double] = [:]
        for shard in await batch(["$collStats": ["storageStats": [:] as Document] as Document]) {
            guard let indexSizes = (shard["storageStats"] as? Document)?["indexSizes"] as? Document else { continue }
            for pair in indexSizes.pairs {
                if let bytes = number(pair.value) { sizes[pair.key, default: 0] += bytes }
            }
        }
        var usage: [String: [String: Any]] = [:]
        for entry in await batch(["$indexStats": [:] as Document]) {
            guard let name = entry["name"] as? String, let accesses = entry["accesses"] as? Document else { continue }
            let ops = (usage[name]?["ops"] as? Double ?? 0) + (number(accesses["ops"]) ?? 0)
            var item: [String: Any] = ["ops": ops]
            if let since = accesses["since"] as? Date {
                let earlier = (usage[name]?["since"] as? String).flatMap { ISO8601DateFormatter().date(from: $0) }
                item["since"] = ISO8601DateFormatter().string(from: min(since, earlier ?? since))
            }
            usage[name] = item
        }
        return ["sizes": sizes, "usage": usage]
    }

    private static func collectionStats(_ session: Session, _ database: String, _ names: [String]) async throws -> [String: Any] {
        var result: [String: Any] = [:]
        // A few at a time: through an SSH tunnel each one is a round trip.
        for chunk in stride(from: 0, to: names.count, by: 8).map({ Array(names[$0..<min($0 + 8, names.count)]) }) {
            try await withThrowingTaskGroup(of: (String, [String: Any]?).self) { group in
                for name in chunk {
                    group.addTask {
                        let pipeline: Document = [["$collStats": ["storageStats": [:] as Document] as Document] as Document]
                        guard let reply = try? await command(
                            session, database, ["aggregate": name, "pipeline": pipeline, "cursor": [:] as Document], writable: false
                        ) else { return (name, nil) }
                        let batch = ((reply["cursor"] as? Document)?["firstBatch"] as? Document)?.values ?? []
                        var totals: [String: Double] = [:]
                        for case let shard as Document in batch {
                            guard let storage = shard["storageStats"] as? Document else { continue }
                            for key in ["count", "size", "storageSize", "nindexes", "totalIndexSize"] {
                                if let value = number(storage[key]) {
                                    // Every shard holds every index: count them once.
                                    totals[key] = key == "nindexes" ? value : (totals[key] ?? 0) + value
                                }
                            }
                        }
                        return (name, totals.isEmpty ? nil : totals)
                    }
                }
                for try await (name, stats) in group {
                    if let stats { result[name] = stats }
                }
            }
        }
        return result
    }

    private static func command(
        _ session: Session,
        _ database: String,
        _ command: Document,
        writable: Bool = true
    ) async throws -> Document {
        let connection = try await session.cluster.next(for: writable ? .writable : .basic)
        let reply = try await connection.execute(command, namespace: session.cluster[database].commandNamespace)
        let document = try reply.getDocument()
        guard number(document["ok"]) == 1 || (document["ok"] as? Int32) == 1 || (document["ok"] as? Int) == 1 else {
            throw SwiftEngineError.failure(document["errmsg"] as? String ?? String(localized: "commande refusée", bundle: .module))
        }
        return document
    }

    private static func message(for error: Error) -> String {
        ErrorMessages.shortMessage(for: error)
    }
}

// MARK: - Agents (MCP)

extension SwiftEngine {
    /// Whether `id` is an open connection.
    public func isConnected(_ id: String) -> Bool {
        lock.withLock { sessions[id] != nil }
    }

    /// A command built by `AgentGate`, and only such a command: read on a `.basic` connection, never on the writable
    /// one, tagged so that `cancelAgentQueries` can kill it on the server. A cursor left open is closed.
    func agentCommand(_ id: String, _ database: String, _ command: Document) async throws -> Document {
        guard let name = command.keys.first, AgentGate.commandNames.contains(name) else {
            throw AgentRefusal(String(localized: "commande non autorisée pour un agent", bundle: .module))
        }
        let tag = "lucarne-mcp:" + UUID().uuidString
        // Rebuilt rather than assigned: the command name must stay the first key.
        var tagged = Document()
        for pair in command.pairs {
            if name == "explain", pair.key == "explain", var inner = pair.value as? Document {
                inner["comment"] = tag
                tagged[pair.key] = inner
            } else {
                tagged[pair.key] = pair.value
            }
        }
        if name != "explain" { tagged["comment"] = tag }
        let command = tagged
        let query = RunningQuery(tag: tag, completion: { _ in })
        lock.withLock { agentQueries[tag] = query }
        defer {
            lock.withLock {
                query.finished = true
                agentQueries[tag] = nil
            }
        }
        let sent = command
        return try await reconnecting(id) { session in
            try self.attach(query, to: session)
            let reply = try await Self.command(session, database, sent, writable: false)
            if let cursor = reply["cursor"] as? Document, let cursorId = cursor["id"] as? Int, cursorId != 0,
               let collection = sent[name] as? String {
                _ = try? await Self.command(
                    session, database, ["killCursors": collection, "cursors": [cursorId] as Document], writable: false
                )
            }
            return reply
        }
    }

    /// Kills on the server every command agents are running: the MCP server is stopping.
    /// An agent's write, through the same journaled paths as the user's: `documents.updateMany`,
    /// `documents.deleteMany`, or `insert` (journaled as an operation whose restore deletes what it added).
    /// `author` goes to the journal.
    func agentWrite(_ id: String, _ method: String, _ params: [String: Any], author: String) async throws -> [String: Any] {
        var params = params
        params["connection"] = id
        params["author"] = author
        if method == "insert" {
            return try await agentInsert(params)
        }
        guard ["documents.updateMany", "documents.deleteMany"].contains(method) else {
            throw SwiftEngineError.failure("unsupported agent write \(method)")
        }
        let sent = params
        return try await withCheckedThrowingContinuation { continuation in
            request(method: method, params: sent) { result in
                continuation.resume(with: result.map { $0 as? [String: Any] ?? [:] })
            }
        }
    }

    private func agentInsert(_ params: [String: Any]) async throws -> [String: Any] {
        let id = try Self.required(params, "connection")
        let database = try Self.required(params, "database")
        let collection = try Self.collectionName(params, "collection")
        guard let values = params["documents"] as? [Any], !values.isEmpty else {
            throw SwiftEngineError.failure("documents manquants")
        }
        let newId = try await reconnecting(id) { try await Self.idMaker($0, database, collection) }
        let documents: [Document] = try values.map { value in
            var document: Document
            if let ordered = value as? OrderedObject {
                document = try EJSON.document(from: ordered)
            } else if let object = value as? [String: Any] {
                document = try EJSON.document(from: object)
            } else {
                throw SwiftEngineError.failure("document illisible")
            }
            document = Self.withId(document, newId)
            return document
        }
        let (session, entry) = try await beforeWrite(id) { _ -> JournalEntry? in
            guard let journal = try self.journal() else { return nil }
            let operation = try journal.record(
                connection: id, database: database, collection: collection, kind: "insert",
                filter: ["_id": ["$in": Self.idArray(documents)] as Document], documents: documents,
                author: params["author"] as? String
            )
            return JournalEntry(journal: journal, operation: operation)
        }
        var inserted = 0
        var failure: String?
        _ = try await Self.write(entry, applied: { (_: Int) in failure == nil }) {
            for batch in Self.insertBatches(documents) {
                let reply = try await Self.insertDocuments(batch, session, database, collection)
                inserted += reply.inserted
                if let reply = reply.failure { failure = reply; break }
            }
            return inserted
        }
        if let failure {
            throw SwiftEngineError.failure("insertion interrompue après \(inserted) documents : \(failure)")
        }
        return ["inserted": inserted]
    }

    public func cancelAgentQueries() async {
        let running = lock.withLock { Array(agentQueries.values) }
        for query in running {
            _ = await killOperations(of: query)
        }
    }
}

private struct DocumentAggregateStage: AggregateBuilderStage {
    let stage: Document
    var minimalVersionRequired: WireVersion?
}

public enum SwiftEngineError: LocalizedError {
    case unknownMethod(String)
    case failure(String)
    /// A host key that differs from the accepted one: the app shows the message in full.
    case hostKeyChanged(String)
    /// A write whose connection died after it was sent: the app offers to reconnect, the write is not sent again.
    case connectionLost(String)
    /// `queries.cancel` ended the request: not a failure to show.
    case cancelled
    /// A bulk write matched more documents than the journal cap: the app warns, then sends it again with
    /// `overrideJournalLimit`.
    case overJournalLimit(count: Int, limit: Int)

    public var errorDescription: String? {
        switch self {
        case .unknownMethod(let method):
            return "Unknown method: \(method)"
        case .failure(let message), .hostKeyChanged(let message), .connectionLost(let message):
            return message
        case .overJournalLimit(let count, let limit):
            return String(localized: "\(count) documents concernés, au-delà du plafond du journal (\(limit)) : écriture refusée", bundle: .module)
        case .cancelled:
            return String(localized: "Requête annulée", bundle: .module)
        }
    }
}

/// Pending queries fail with this when the local connection to the tunnel closes.
struct TunnelClosed: LocalizedError {
    var errorDescription: String? { String(localized: "tunnel SSH fermé", bundle: .module) }
}
