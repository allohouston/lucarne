import AppKit
import Darwin
import Engine
import JavaScriptCore

/// A JavaScript shell in the spirit of mongosh, on JavaScriptCore: `db`, collections, cursors, `ObjectId`, `ISODate`,
/// `print`, `printjson`, variables and functions that last between runs. Every call goes through the app's engine,
/// so writes are journaled and production asks before the first write of a run. Runs off the main thread.
final class MongoShell {
    enum OutputStyle { case result, note, error }

    /// Text for the output.
    var onPrint: ((String, OutputStyle) -> Void)?
    /// Documents to show in the results table, with a summary and, for a find, where it ran and its query.
    var onDocuments: (([[String: Any]], String, ShownFind?) -> Void)?

    /// A find whose documents are shown: its database and collection, its query as shell text
    /// (`db.getCollection("c").find(…).sort(…).limit(n)`), and how many documents it skips.
    struct ShownFind {
        let database: String
        let collection: String
        let query: String
        let skip: Int
    }
    var onDatabaseChange: ((String) -> Void)?
    var onWrote: ((String, String) -> Void)?
    /// Asks the user on the main thread; answers whether to go on.
    var confirm: ((_ request: ConfirmRequest, _ answer: @escaping (Bool) -> Void) -> Void)?

    /// A question before a write: on what, whether a name must be typed, whether the write is journaled.
    struct ConfirmRequest {
        var message: String
        /// The database written to, and the collection when there is one.
        var database: String
        var collection: String
        /// The name to type to confirm (the database's, or for a dropped collection the collection's); nil: a
        /// simple confirmation.
        var typedName: String?
        /// The name to type is the collection's.
        var typesCollection = false
        var journaled: Bool
    }

    private let rpc: AppEngine
    private let favorite: Favorite
    private var database: String
    private let queue = DispatchQueue(label: "app.lucarne.shell", qos: .userInitiated)
    private var context: JSContext?
    /// Set by `cancel()` on the main thread, read by the run at each call to the database.
    private let stopFlag = StopFlag()
    private var cancelled: Bool { stopFlag.isSet }
    /// The databases whose name was typed in this run (production asks once per database per run).
    private var productionConfirmed: Set<String> = []
    /// What `permit` allowed in this run: an engine call that writes needs one. A `write` lasts for the run (it
    /// asked what a write asks); the others (`all`, `destroy`, `output`) are used up by the call they were for.
    private var grants: Set<Grant> = []

    private struct Grant: Hashable {
        let kind: String
        let database: String
        let collection: String
    }

    init(rpc: AppEngine, favorite: Favorite, database: String) {
        self.rpc = rpc
        self.favorite = favorite
        self.database = database
    }

    /// Stops the run at its next call to the database (a call waiting for the server is given up at once). A loop
    /// of pure JavaScript that calls nothing is not interrupted.
    func cancel() {
        stopFlag.set(true)
    }

    func run(_ code: String, done: @escaping () -> Void) {
        queue.async { [weak self] in
            guard let self else { return }
            self.stopFlag.set(false)
            self.productionConfirmed = []
            self.grants = []
            let context = self.context ?? self.makeContext()
            self.context = context
            let script = Self.translateShellLines(code)
            let value = context.evaluateScript(script, withSourceURL: URL(string: "console"))
            if let exception = context.exception {
                context.exception = nil
                // Stopped at a call to the database: the shell's own exception says nothing to the user.
                if self.cancelled {
                    self.emit(String(localized: "exécution interrompue"), .error)
                } else {
                    self.report(exception)
                }
            } else if let value, !value.isUndefined {
                let display = context.objectForKeyedSubscript("__display")
                _ = display?.call(withArguments: [value])
                if let exception = context.exception {
                    context.exception = nil
                    self.report(exception)
                }
            }
            DispatchQueue.main.async { done() }
        }
    }

    private func report(_ exception: JSValue) {
        var message = exception.objectForKeyedSubscript("message")?.toString() ?? exception.toString() ?? ""
        if message == "undefined" || message.isEmpty { message = exception.toString() ?? "" }
        // A line number only for the user's own script, not for the shell's code it called.
        if let line = exception.objectForKeyedSubscript("line"), line.isNumber,
           exception.objectForKeyedSubscript("sourceURL")?.toString() == "console" {
            message += String(localized: " (ligne \(line.toInt32()))")
        }
        emit(message, .error)
    }

    private func emit(_ text: String, _ style: OutputStyle) {
        DispatchQueue.main.async { [weak self] in self?.onPrint?(text, style) }
    }

    private static func quoted(_ text: String) -> String {
        let data = try? JSONSerialization.data(withJSONObject: text, options: [.fragmentsAllowed])
        return data.map { String(decoding: $0, as: UTF8.self) } ?? "\"\""
    }

    /// `use base` and `show …`, which are not JavaScript, become calls.
    static func translateShellLines(_ code: String) -> String {
        code.split(separator: "\n", omittingEmptySubsequences: false).map { line -> String in
            let trimmed = line.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: ";"))
            let words = trimmed.split(separator: " ", omittingEmptySubsequences: true)
            if words.count == 2, words[0] == "use" { return "use(\(quoted(String(words[1]))));" }
            if words.count == 2, words[0] == "show" { return "show(\(quoted(String(words[1]))));" }
            if trimmed == "it" { return "undefined;" }
            return String(line)
        }.joined(separator: "\n")
    }

    // MARK: - Stopping a loop

    /// A flag shared between threads.
    private final class StopFlag {
        private let lock = NSLock()
        private var value = false

        var isSet: Bool {
            lock.lock()
            defer { lock.unlock() }
            return value
        }

        func set(_ newValue: Bool) {
            lock.lock()
            value = newValue
            lock.unlock()
        }
    }

    // MARK: - Bridge

    private func makeContext() -> JSContext {
        let context = JSContext()!
        context.name = "Lucarne"
        let bridge = JSValue(newObjectIn: context)!

        let call: @convention(block) (String, String) -> String = { [weak self] method, paramsText in
            guard let self else {
                let data = try? JSONSerialization.data(withJSONObject: ["error": String(localized: "console fermée")])
                return data.map { String(decoding: $0, as: UTF8.self) } ?? "{}"
            }
            return self.call(method, paramsText)
        }
        let printText: @convention(block) (String, String) -> Void = { [weak self] text, style in
            self?.emit(text, style == "note" ? .note : .result)
        }
        let showDocuments: @convention(block) (String, String, String) -> Void = { [weak self] json, summary, findJSON in
            let documents = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [[String: Any]] ?? []
            let find = (try? JSONSerialization.jsonObject(with: Data(findJSON.utf8))) as? [String: Any]
            let shown = find.flatMap { find -> ShownFind? in
                guard let database = find["database"] as? String, let collection = find["collection"] as? String,
                      let query = find["query"] as? String else { return nil }
                return ShownFind(database: database, collection: collection, query: query, skip: (find["skip"] as? NSNumber)?.intValue ?? 0)
            }
            DispatchQueue.main.async { self?.onDocuments?(documents, summary, shown) }
        }
        let permit: @convention(block) (String, String, String, String) -> String = { [weak self] kind, message, database, collection in
            self?.permit(kind: kind, message: message, database: database, collection: collection) ?? String(localized: "console fermée")
        }
        let localized: @convention(block) (String, JSValue, JSValue) -> String = { key, first, second in
            func text(_ value: JSValue) -> String { value.isUndefined || value.isNull ? "" : value.toString() ?? "" }
            return Self.text(key, text(first), text(second))
        }
        let setDatabase: @convention(block) (String) -> Void = { [weak self] name in
            guard let self else { return }
            self.database = name
            DispatchQueue.main.async { self.onDatabaseChange?(name) }
        }
        let currentDatabase: @convention(block) () -> String = { [weak self] in self?.database ?? "test" }
        let wrote: @convention(block) (String, String) -> Void = { [weak self] database, collection in
            DispatchQueue.main.async { self?.onWrote?(database, collection) }
        }
        let checkCancel: @convention(block) () -> Bool = { [weak self] in self?.cancelled ?? true }
        let newObjectId: @convention(block) () -> String = { Self.newObjectIdHex() }
        bridge.setObject(call, forKeyedSubscript: "call" as NSString)
        bridge.setObject(printText, forKeyedSubscript: "print" as NSString)
        bridge.setObject(showDocuments, forKeyedSubscript: "showDocuments" as NSString)
        bridge.setObject(permit, forKeyedSubscript: "permit" as NSString)
        bridge.setObject(setDatabase, forKeyedSubscript: "setDatabase" as NSString)
        bridge.setObject(currentDatabase, forKeyedSubscript: "database" as NSString)
        bridge.setObject(wrote, forKeyedSubscript: "wrote" as NSString)
        bridge.setObject(checkCancel, forKeyedSubscript: "cancelled" as NSString)
        bridge.setObject(newObjectId, forKeyedSubscript: "newObjectId" as NSString)
        bridge.setObject(localized, forKeyedSubscript: "t" as NSString)
        context.setObject(bridge, forKeyedSubscript: "__lucarne" as NSString)
        context.evaluateScript(Self.prelude, withSourceURL: URL(string: "lucarne-shell"))
        if let exception = context.exception {
            context.exception = nil
            report(exception)
        }
        return context
    }

    /// One engine call, waited for: JSON in (parameters), JSON out (`{"ok": …}` or `{"error": "…"}`).
    private func call(_ method: String, _ paramsText: String) -> String {
        if cancelled { return encode(["error": String(localized: "exécution interrompue")]) }
        var params: [String: Any] = ["connection": favorite.id]
        do {
            let object = try ShellSyntax.parseOrdered(paramsText)
            // Only the shell lifts the journal's cap or goes without it, after asking: never the script.
            for (key, value) in object.pairs where !["overrideJournalLimit", "unjournaled"].contains(key) { params[key] = value }
        } catch {
            return encode(["error": String(localized: "paramètres illisibles : \(error.localizedDescription)")])
        }
        if let refusal = authorize(method, params) { return encode(["error": refusal]) }
        var outcome = send(method, params)
        // Past the journal's cap the engine refuses; like the query bar, the user may write all the same (every
        // document is still journaled first).
        if case .failure(SwiftEngineError.overJournalLimit(let count, let limit)) = outcome {
            let collection = params["collection"] as? String ?? ""
            let target = params["database"] as? String ?? database
            // Past the cap, journaling every document would be long and heavy: the user may write without it.
            let unjournaled = method == "documents.updateMany" || method == "documents.deleteMany"
            let request = ConfirmRequest(
                message: unjournaled
                    ? String(localized: "\(grouped(count)) documents concernés, au-delà du plafond du journal (\(grouped(limit))). Écrire sans journal ? L’écriture ne pourra pas être annulée depuis l’historique.")
                    : String(localized: "\(grouped(count)) documents concernés, au-delà du plafond du journal (\(grouped(limit))). L’image de chaque document sera quand même enregistrée dans le journal avant l’écriture : cela peut être long et occuper de l’espace disque. Écrire quand même ?"),
                database: target, collection: collection, typedName: favorite.production ? target : nil, journaled: !unjournaled
            )
            guard ask(request) else { return encode(["error": String(localized: "écriture annulée")]) }
            if cancelled { return encode(["error": String(localized: "exécution interrompue")]) }
            params[unjournaled ? "unjournaled" : "overrideJournalLimit"] = true
            outcome = send(method, params)
        }
        switch outcome {
        case .success(let value): return encode(["ok": value])
        case .failure(let error): return encode(["error": error.localizedDescription])
        }
    }

    /// One engine call, waited for on the shell's queue; a stop drops the answer.
    private func send(_ method: String, _ params: [String: Any]) -> Result<Any, Error> {
        final class Box { var outcome: Result<Any, Error> = .failure(ConsoleError(message: "")) }
        let semaphore = DispatchSemaphore(value: 0)
        let box = Box()
        rpc.request(method: method, params: params) { result in
            box.outcome = result
            semaphore.signal()
        }
        // A stop does not wait for the server's answer: it is dropped when it comes.
        while semaphore.wait(timeout: .now() + 0.2) == .timedOut {
            if cancelled { return .failure(ConsoleError(message: String(localized: "exécution interrompue"))) }
        }
        return box.outcome
    }

    /// Asks the user on the main thread and waits for the answer (on the shell's queue).
    private func ask(_ request: ConfirmRequest) -> Bool {
        let semaphore = DispatchSemaphore(value: 0)
        final class Answer { var allowed = false }
        let answer = Answer()
        DispatchQueue.main.async { [weak self] in
            guard let confirm = self?.confirm else {
                semaphore.signal()
                return
            }
            confirm(request) { allowed in
                answer.allowed = allowed
                semaphore.signal()
            }
        }
        semaphore.wait()
        return answer.allowed
    }

    private func encode(_ value: [String: Any]) -> String {
        guard JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed]) else {
            return #"{"error":"réponse illisible"}"#
        }
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: - Permissions

    /// The engine calls that only read: the shell's JavaScript, the user's included, reaches them freely.
    private static let readMethods: Set<String> = [
        "documents.find", "documents.count", "collections.list", "databases.list", "database.command", "indexes.list",
        "indexes.stats", "collections.stats", "explain.find", "schema.sample", "schema.analyze", "documents.newIds",
    ]

    /// Whether this engine call may go: a read always, a write only after `permit` allowed it (so `__lucarne.call`
    /// called by hand writes nothing it was not asked about). Nil: go on; else the reason.
    private func authorize(_ method: String, _ params: [String: Any]) -> String? {
        if Self.readMethods.contains(method) { return nil }
        let target = params["database"] as? String ?? database
        let collection = params["collection"] as? String ?? ""
        let refused = String(localized: "écriture non autorisée sans confirmation : \(method)")
        func has(_ kind: String, _ collection: String) -> Bool { grants.contains(Grant(kind: kind, database: target, collection: collection)) }
        func use(_ kinds: [String], _ collection: String) -> Bool {
            for kind in kinds where has(kind, collection) {
                grants.remove(Grant(kind: kind, database: target, collection: collection))
                return true
            }
            return false
        }
        switch method {
        case "aggregate.run":
            guard let output = Self.outputTarget(of: params["pipeline"], database: target) else { return nil }
            return grants.remove(Grant(kind: "output", database: output.database, collection: output.collection)) != nil ? nil : refused
        case "documents.insert", "documents.import", "documents.replace", "indexes.create", "collections.create":
            return has("write", collection) ? nil : refused
        case "documents.updateMany", "documents.deleteMany":
            if Self.mayTouchAll(params["filter"]) { return use(["all", "wide"], collection) ? nil : refused }
            return has("write", collection) ? nil : refused
        case "collections.drop", "indexes.drop":
            return use(["destroy"], collection) ? nil : refused
        case "databases.drop":
            return use(["destroy"], "") ? nil : refused
        default:
            return String(localized: "méthode non disponible dans la console : \(method)")
        }
    }

    /// The pairs of an object from the bridge (ordered or not).
    private static func pairs(_ value: Any?) -> [(key: String, value: Any)]? {
        if let object = value as? OrderedObject { return object.pairs }
        if let object = value as? [String: Any] { return object.map { ($0.key, $0.value) } }
        return nil
    }

    /// A filter that may match every document: empty, or with `$expr` or `$where` (in it or in its `$and`, `$or`,
    /// `$nor`) and not pinned to one `_id`.
    static func mayTouchAll(_ filter: Any?) -> Bool {
        guard let pairs = pairs(filter) else { return filter == nil }
        if pairs.isEmpty { return true }
        func pinned(_ pairs: [(key: String, value: Any)]) -> Bool {
            if let id = pairs.first(where: { $0.key == "_id" })?.value {
                // `{ _id: value }`, not `{ _id: { $gt: … } }` (a type wrapper such as `$oid` is a value).
                guard let inner = Self.pairs(id) else { return true }
                return !inner.contains { ["$gt", "$gte", "$lt", "$lte", "$ne", "$nin", "$exists", "$not", "$type", "$regex", "$in"].contains($0.key) }
            }
            if let clauses = pairs.first(where: { $0.key == "$and" })?.value as? [Any] {
                return clauses.contains { Self.pairs($0).map(pinned) ?? false }
            }
            return false
        }
        func expression(_ pairs: [(key: String, value: Any)]) -> Bool {
            pairs.contains { pair in
                if pair.key == "$expr" || pair.key == "$where" { return true }
                guard ["$and", "$or", "$nor"].contains(pair.key), let clauses = pair.value as? [Any] else { return false }
                return clauses.contains { Self.pairs($0).map(expression) ?? false }
            }
        }
        return !pinned(pairs) && expression(pairs)
    }

    /// Where a pipeline's `$out` or `$merge` writes: `"c"`, `{ db, coll }`, `{ into: "c" | { db, coll } }`.
    static func outputTarget(of pipeline: Any?, database: String) -> (database: String, collection: String, merge: Bool)? {
        for stage in (pipeline as? [Any] ?? []).reversed() {
            guard let pairs = pairs(stage) else { continue }
            for pair in pairs where pair.key == "$out" || pair.key == "$merge" {
                var spec: Any? = pair.value
                if pair.key == "$merge", let inner = Self.pairs(spec), let into = inner.first(where: { $0.key == "into" })?.value { spec = into }
                if let name = spec as? String { return (database, name, pair.key == "$merge") }
                if let inner = Self.pairs(spec) {
                    let db = inner.first { $0.key == "db" }?.value as? String ?? database
                    let coll = inner.first { $0.key == "coll" }?.value as? String ?? ""
                    return (db, coll, pair.key == "$merge")
                }
                return (database, "", pair.key == "$merge")
            }
        }
        return nil
    }

    /// Before a write on `target` (the database the write goes to, not always the console's): a read-only
    /// connection refuses at once; production asks for the target database's name once per database per run, and
    /// at each write on a whole collection; a drop needs the Settings' consent and always asks for a name (the
    /// collection's for a dropped collection, else the database's); an aggregation's `$out` / `$merge`, which is not
    /// journaled, always asks (the target database's name in production); elsewhere an `updateMany`/`deleteMany`
    /// that may touch every document asks a simple confirmation. Empty answer: go on; else the reason.
    ///
    /// `kind`: `write`, `all` (a write without filter on a collection), `wide` (a filter with `$expr`/`$where`,
    /// which may match everything), `destroy`, `destroyCollection`, or `output` (`message`: `$out` or `$merge`).
    private func permit(kind: String, message: String, database target: String, collection: String) -> String {
        if favorite.readOnly {
            return String(localized: "connexion en lecture seule : écriture refusée")
        }
        let target = target.isEmpty ? database : target
        let destroying = kind == "destroy" || kind == "destroyCollection"
        let wholeCollection = kind == "all" || kind == "wide"
        guard destroying || wholeCollection || kind == "write" || kind == "output" else { return String(localized: "écriture annulée") }
        if destroying, !AppSettings.allowDestructive {
            return String(localized: "opération destructive désactivée dans les Réglages")
        }
        var request = ConfirmRequest(message: "", database: target, collection: collection, typedName: nil, journaled: true)
        if destroying {
            request.message = message
            request.typedName = kind == "destroyCollection" ? collection : target
            request.typesCollection = kind == "destroyCollection"
            request.journaled = false
        } else if kind == "output" {
            let place = collection.isEmpty ? target : "\(target).\(collection)"
            request.message = message == "$merge"
                ? String(localized: "Cette agrégation fusionne son résultat dans la collection « \(place) » ($merge). Continuer ?")
                : String(localized: "Cette agrégation remplace la collection « \(place) » par son résultat ($out). Continuer ?")
            request.typedName = favorite.production ? target : nil
            request.journaled = false
        } else if favorite.production {
            if !wholeCollection, productionConfirmed.contains(target) {
                grants.insert(Grant(kind: "write", database: target, collection: collection))
                return ""
            }
            request.message = wholeCollection
                ? String(localized: "Ce script écrit sur la production « \(favorite.name) » (\(message)), sur tous les documents de « \(collection) ». Continuer ?")
                : String(localized: "Ce script écrit sur la production « \(favorite.name) » (\(message)). Continuer ?")
            request.typedName = target
        } else if kind == "all" {
            request.message = String(localized: "\(message) sans filtre : tous les documents de « \(collection) » sont concernés. Continuer ?")
        } else if kind == "wide" {
            request.message = String(localized: "\(message) avec un filtre $expr ou $where : il peut concerner tous les documents de « \(collection) ». Continuer ?")
        } else {
            grants.insert(Grant(kind: "write", database: target, collection: collection))
            return ""
        }
        guard ask(request) else { return String(localized: "écriture annulée") }
        if favorite.production, kind == "write" || wholeCollection { productionConfirmed.insert(target) }
        let granted = kind == "destroyCollection" ? "destroy" : kind
        grants.insert(Grant(kind: granted, database: target, collection: collection))
        // A write allowed on a whole collection is a write allowed: the one call it was for may read and write.
        if wholeCollection { grants.insert(Grant(kind: "write", database: target, collection: collection)) }
        return ""
    }

    /// The shell's texts, localized here and handed to its JavaScript.
    private static func text(_ key: String, _ first: String, _ second: String) -> String {
        switch key {
        case "interrupted": return String(localized: "exécution interrompue")
        case "firstFifty": return String(localized: " (50 premiers : .limit(n) pour plus)")
        case "documents": return String(localized: "\(first) documents")
        case "dropIndex": return String(localized: "Supprimer l’index « \(first) » de « \(second) » ?")
        case "dropCollection": return String(localized: "Supprimer la collection « \(first) » ?")
        case "dropDatabase": return String(localized: "Supprimer la base « \(first) » ?")
        case "currentDatabase": return String(localized: "base courante : \(first)")
        case "unknownShow": return String(localized: "show \(first) : inconnu (show dbs, show collections)")
        case "anonymous": return String(localized: "anonyme")
        case "cursor": return String(localized: "[Curseur]")
        case "badOptions": return String(localized: "\(first) : les options doivent être un objet")
        case "unsupportedOption": return String(localized: "option « \(first) » non prise en charge par \(second) dans la console")
        case "upsertOperators": return String(localized: "upsert : l’update doit n’avoir que des opérateurs ($set, $inc…)")
        case "replaceOperators": return String(localized: "replaceOne : le document de remplacement ne peut pas contenir d’opérateur $")
        default: return key
        }
    }

    private static var counter = UInt32.random(in: 0..<0xFFFFFF)

    /// A new ObjectId as the drivers make it: seconds, 5 random bytes, a counter.
    static func newObjectIdHex() -> String {
        counter = (counter + 1) & 0xFFFFFF
        let seconds = UInt32(Date().timeIntervalSince1970)
        let random = (0..<5).map { _ in UInt8.random(in: 0...255) }
        return String(format: "%08x", seconds) + random.map { String(format: "%02x", $0) }.joined() + String(format: "%06x", counter)
    }

    // MARK: - JavaScript

    private static let prelude = #"""
    (function (global) {
      const L = global.__lucarne;

      function ObjectId(hex) {
        if (!(this instanceof ObjectId)) return new ObjectId(hex);
        this.$oid = hex === undefined ? L.newObjectId() : String(hex);
      }
      ObjectId.prototype.toString = function () { return 'ObjectId("' + this.$oid + '")'; };
      ObjectId.prototype.toHexString = function () { return this.$oid; };
      ObjectId.prototype.equals = function (o) { return !!o && o.$oid === this.$oid; };
      ObjectId.prototype.getTimestamp = function () { return new Date(parseInt(this.$oid.slice(0, 8), 16) * 1000); };
      ObjectId.prototype.toJSON = function () { return { $oid: this.$oid }; };
      function NumberLong(v) { if (!(this instanceof NumberLong)) return new NumberLong(v); this.$numberLong = String(v); }
      NumberLong.prototype.valueOf = function () { return Number(this.$numberLong); };
      NumberLong.prototype.toString = function () { return this.$numberLong; };
      function NumberDecimal(v) { if (!(this instanceof NumberDecimal)) return new NumberDecimal(v); this.$numberDecimal = String(v); }
      NumberDecimal.prototype.toString = function () { return this.$numberDecimal; };
      function NumberInt(v) { return Number(v) | 0; }
      function ISODate(s) { return s === undefined ? new Date() : new Date(s); }

      function toEJ(v) {
        if (v === null || v === undefined) return null;
        if (v instanceof Date) return { $date: v.toISOString() };
        if (v instanceof ObjectId) return { $oid: v.$oid };
        if (v instanceof NumberLong) return { $numberLong: v.$numberLong };
        if (v instanceof NumberDecimal) return { $numberDecimal: v.$numberDecimal };
        if (v instanceof RegExp) return { $regularExpression: { pattern: v.source, options: v.flags.replace(/[gyu]/g, '') } };
        if (Array.isArray(v)) return v.map(toEJ);
        if (typeof v === 'object') {
          const o = {};
          for (const k of Object.keys(v)) {
            if (v[k] !== undefined && typeof v[k] !== 'function') o[k] = toEJ(v[k]);
          }
          return o;
        }
        if (typeof v === 'function') return null;
        return v;
      }

      function fromEJ(v) {
        if (Array.isArray(v)) return v.map(fromEJ);
        if (v && typeof v === 'object') {
          const keys = Object.keys(v);
          if (keys.length === 1) {
            const k = keys[0];
            if (k === '$oid') return new ObjectId(v.$oid);
            if (k === '$date') { const d = v.$date; return new Date(typeof d === 'object' && d && d.$numberLong ? Number(d.$numberLong) : d); }
            if (k === '$numberLong') return new NumberLong(v.$numberLong);
            if (k === '$numberDecimal') return new NumberDecimal(v.$numberDecimal);
            if (k === '$numberDouble' || k === '$numberInt') return Number(v[k]);
          }
          const o = {};
          for (const k of keys) o[k] = fromEJ(v[k]);
          return o;
        }
        return v;
      }

      function call(method, params) {
        if (L.cancelled()) throw new Error(L.t('interrupted'));
        const r = JSON.parse(L.call(method, JSON.stringify(toEJ(params || {}))));
        if (r.error !== undefined) throw new Error(r.error);
        return fromEJ(r.ok);
      }

      function permit(kind, message, database, collection) {
        const reason = L.permit(kind, message, database || '', collection || '');
        if (reason) throw new Error(reason);
      }

      function isEmptyFilter(f) {
        return !f || (typeof f === 'object' && !Array.isArray(f) && Object.keys(f).length === 0);
      }

      // A filter with $expr or $where (in it or its $and, $or, $nor) may match every document.
      function hasExpression(f) {
        if (!f || typeof f !== 'object' || Array.isArray(f)) return false;
        return Object.keys(f).some(function (k) {
          if (k === '$expr' || k === '$where') return true;
          return (k === '$and' || k === '$or' || k === '$nor') && Array.isArray(f[k]) && f[k].some(hasExpression);
        });
      }
      function breadth(f) { return isEmptyFilter(f) ? 'all' : hasExpression(f) ? 'wide' : 'write'; }

      // Where a pipeline's $out or $merge writes: { db, coll, merge }, or null.
      function outputTarget(stages, database) {
        for (let i = stages.length - 1; i >= 0; i--) {
          const s = stages[i];
          if (!s || typeof s !== 'object') continue;
          const merge = s.$merge !== undefined;
          if (s.$out === undefined && !merge) continue;
          let spec = merge ? s.$merge : s.$out;
          if (merge && spec && typeof spec === 'object' && spec.into !== undefined) spec = spec.into;
          if (typeof spec === 'string') return { db: database, coll: spec, merge: merge };
          if (spec && typeof spec === 'object') return { db: typeof spec.db === 'string' ? spec.db : database, coll: typeof spec.coll === 'string' ? spec.coll : '', merge: merge };
          return { db: database, coll: '', merge: merge };
        }
        return null;
      }

      // The options a write honours: any other is refused rather than ignored.
      function checkOptions(options, allowed, method) {
        if (options === undefined || options === null) return {};
        if (typeof options !== 'object') throw new Error(L.t('badOptions', method));
        for (const k of Object.keys(options)) {
          if (options[k] === undefined) continue;
          if (allowed.indexOf(k) < 0) throw new Error(L.t('unsupportedOption', k, method));
        }
        return options;
      }

      function isPlainObject(v) {
        return v && typeof v === 'object' && !Array.isArray(v) && !(v instanceof Date) && !(v instanceof ObjectId) &&
          !(v instanceof RegExp) && !(v instanceof NumberLong) && !(v instanceof NumberDecimal);
      }

      // The document an upsert inserts, as Mongo builds it: the equalities of the filter (top level, $and, $eq),
      // dotted paths as sub-documents.
      function upsertSeed(filter) {
        const seed = {};
        function set(path, value) {
          const keys = path.split('.');
          let o = seed;
          for (let i = 0; i < keys.length - 1; i++) {
            if (!isPlainObject(o[keys[i]])) o[keys[i]] = {};
            o = o[keys[i]];
          }
          o[keys[keys.length - 1]] = value;
        }
        function visit(f) {
          if (!isPlainObject(f)) return;
          for (const k of Object.keys(f)) {
            const v = f[k];
            if (k === '$and' && Array.isArray(v)) { v.forEach(visit); continue; }
            if (k === '$or' && Array.isArray(v) && v.length === 1) { visit(v[0]); continue; }
            if (k[0] === '$') continue;
            if (v instanceof RegExp) continue;
            if (isPlainObject(v)) {
              const ops = Object.keys(v).filter(function (x) { return x[0] === '$'; });
              if (ops.length) { if (ops.length === 1 && ops[0] === '$eq') set(k, v.$eq); continue; }
            }
            set(k, v);
          }
        }
        visit(filter);
        return seed;
      }

      function isKey(k) { return /^[A-Za-z_$][\w$]*$/.test(k); }
      function format(v, indent) {
        indent = indent || '';
        const next = indent + '  ';
        if (v === null) return 'null';
        if (v === undefined) return 'undefined';
        if (v instanceof ObjectId) return 'ObjectId("' + v.$oid + '")';
        if (v instanceof Date) return isNaN(v) ? 'Invalid Date' : 'ISODate("' + v.toISOString() + '")';
        if (v instanceof NumberLong) return 'Long("' + v.$numberLong + '")';
        if (v instanceof NumberDecimal) return 'Decimal128("' + v.$numberDecimal + '")';
        if (v instanceof RegExp) return String(v);
        if (typeof v === 'string') return JSON.stringify(v);
        if (typeof v === 'function') return '[Function ' + (v.name || L.t('anonymous')) + ']';
        if (typeof v !== 'object') return String(v);
        if (v instanceof Cursor || v instanceof AggregationCursor) return L.t('cursor');
        if (Array.isArray(v)) {
          if (!v.length) return '[]';
          const parts = v.map(function (x) { return format(x, next); });
          if (parts.join(', ').length < 72 && parts.every(function (p) { return p.indexOf('\n') < 0; })) return '[ ' + parts.join(', ') + ' ]';
          return '[\n' + parts.map(function (p) { return next + p; }).join(',\n') + '\n' + indent + ']';
        }
        const keys = Object.keys(v);
        if (!keys.length) return '{}';
        const parts = keys.map(function (k) { return (isKey(k) ? k : JSON.stringify(k)) + ': ' + format(v[k], next); });
        if (parts.join(', ').length < 72 && parts.every(function (p) { return p.indexOf('\n') < 0; })) return '{ ' + parts.join(', ') + ' }';
        return '{\n' + parts.map(function (p) { return next + p; }).join(',\n') + '\n' + indent + '}';
      }

      function findDescription(c, filter, projection, sort, limit, skip) {
        return JSON.stringify({ database: c._db, collection: c._name, query: queryText(c._name, filter, projection, sort, limit), skip: skip || 0 });
      }

      function queryText(collection, filter, projection, sort, limit) {
        let text = 'db.getCollection(' + JSON.stringify(collection) + ').find(' + JSON.stringify(toEJ(filter || {}));
        if (projection) text += ', ' + JSON.stringify(toEJ(projection));
        text += ')';
        if (sort) text += '.sort(' + JSON.stringify(toEJ(sort)) + ')';
        if (limit) text += '.limit(' + limit + ')';
        return text;
      }

      class Cursor {
        constructor(collection, filter, projection) {
          this._c = collection; this._filter = filter || {}; this._projection = projection;
          this._sort = undefined; this._limit = 0; this._skip = 0; this._buffer = null; this._position = 0;
        }
        sort(s) { this._sort = s; return this; }
        limit(n) { this._limit = n; return this; }
        skip(n) { this._skip = n; return this; }
        projection(p) { this._projection = p; return this; }
        project(p) { return this.projection(p); }
        batchSize() { return this; } hint() { return this; } maxTimeMS() { return this; } collation() { return this; }
        allowDiskUse() { return this; } pretty() { return this; } readPref() { return this; } comment() { return this; } noCursorTimeout() { return this; }
        _params(skip, limit) {
          const p = { database: this._c._db, collection: this._c._name, filter: this._filter, skip: skip, limit: limit };
          if (this._projection) p.projection = this._projection;
          if (this._sort) p.sort = this._sort;
          return p;
        }
        _batch(skip, limit) { return call('documents.find', this._params(skip, limit)).documents; }
        _each(f) {
          let skip = this._skip, left = this._limit > 0 ? this._limit : Infinity;
          while (left > 0) {
            const size = Math.min(1000, left);
            const batch = this._batch(skip, size);
            for (const d of batch) f(d);
            if (batch.length < size) break;
            skip += batch.length; left -= batch.length;
          }
        }
        toArray() { const out = []; this._each(function (d) { out.push(d); }); return out; }
        forEach(f) { this._each(f); }
        map(f) { return this.toArray().map(f); }
        _fill() { if (!this._buffer) this._buffer = this.toArray(); }
        hasNext() { this._fill(); return this._position < this._buffer.length; }
        next() { this._fill(); return this._buffer[this._position++]; }
        tryNext() { return this.hasNext() ? this.next() : null; }
        count() { return call('documents.count', { database: this._c._db, collection: this._c._name, filter: this._filter }).count; }
        size() { return this.itcount(); }
        itcount() { return this.toArray().length; }
        explain() { return call('explain.find', { database: this._c._db, collection: this._c._name, filter: this._filter, sort: this._sort, limit: this._limit || undefined }); }
        __display() {
          const limit = this._limit > 0 ? this._limit : 50;
          const documents = this._batch(this._skip, limit);
          const more = this._limit === 0 && documents.length === 50 ? L.t('firstFifty') : '';
          L.showDocuments(JSON.stringify(toEJ(documents)), this._c._name + ' · ' + L.t('documents', String(documents.length)) + more,
            findDescription(this._c, this._filter, this._projection, this._sort, this._limit, this._skip));
        }
      }

      class AggregationCursor {
        constructor(collection, pipeline) {
          this._c = collection; this._pipeline = pipeline; this._buffer = null; this._position = 0;
          this._output = outputTarget(pipeline, collection._db);
        }
        toArray() {
          // $out and $merge write where their stage says, without journal: asked before each run.
          const out = this._output;
          if (out) permit('output', out.merge ? '$merge' : '$out', out.db, out.coll);
          const documents = call('aggregate.run', { database: this._c._db, collection: this._c._name, pipeline: this._pipeline }).documents;
          if (out) L.wrote(out.db, out.coll);
          return documents;
        }
        forEach(f) { this.toArray().forEach(f); }
        map(f) { return this.toArray().map(f); }
        _fill() { if (!this._buffer) this._buffer = this.toArray(); }
        hasNext() { this._fill(); return this._position < this._buffer.length; }
        next() { this._fill(); return this._buffer[this._position++]; }
        itcount() { return this.toArray().length; }
        pretty() { return this; }
        __display() {
          const documents = this.toArray();
          L.showDocuments(JSON.stringify(toEJ(documents)), this._c._name + ' · aggregate · ' + L.t('documents', String(documents.length)), '');
        }
      }

      class Collection {
        constructor(database, name) { this._db = database; this._name = name; }
        getName() { return this._name; }
        getFullName() { return this._db + '.' + this._name; }
        toString() { return this._db + '.' + this._name; }
        _p(extra) { return Object.assign({ database: this._db, collection: this._name }, extra || {}); }
        find(filter, projection) { return new Cursor(this, filter, projection); }
        findOne(filter, projection) { const d = new Cursor(this, filter, projection).limit(1).toArray(); return d.length ? d[0] : null; }
        countDocuments(filter) { return call('documents.count', this._p({ filter: filter || {} })).count; }
        count(filter) { return this.countDocuments(filter); }
        estimatedDocumentCount() { return this.countDocuments({}); }
        distinct(field, filter) {
          const pipeline = [];
          if (filter) pipeline.push({ $match: filter });
          // As mongosh: an array gives each of its values.
          pipeline.push({ $unwind: { path: '$' + field, preserveNullAndEmptyArrays: true } });
          pipeline.push({ $group: { _id: '$' + field } });
          pipeline.push({ $sort: { _id: 1 } });
          return new AggregationCursor(this, pipeline).toArray().map(function (d) { return d._id; });
        }
        aggregate(pipeline) {
          const stages = Array.isArray(pipeline) ? pipeline : Array.prototype.slice.call(arguments).filter(function (s) { return s && Object.keys(s).some(function (k) { return k[0] === '$'; }); });
          return new AggregationCursor(this, stages);
        }
        // New _ids as the app makes them: a Meteor id in a collection of Meteor ids, else an ObjectId.
        _newIds(count) { return call('documents.newIds', this._p({ count: count })).ids; }
        insertOne(document) {
          permit('write', this._name + '.insertOne', this._db, this._name);
          if (document._id === undefined) document._id = this._newIds(1)[0];
          call('documents.insert', this._p({ document: document }));
          L.wrote(this._db, this._name);
          return { acknowledged: true, insertedId: document._id };
        }
        insertMany(documents) {
          permit('write', this._name + '.insertMany', this._db, this._name);
          const ids = {};
          const missing = documents.filter(function (d) { return d._id === undefined; }).length;
          const fresh = missing ? this._newIds(missing) : [];
          documents.forEach(function (d, i) { if (d._id === undefined) d._id = fresh.shift(); ids[i] = d._id; });
          const r = call('documents.import', this._p({ text: JSON.stringify(toEJ(documents)), mode: 'skip' }));
          L.wrote(this._db, this._name);
          return { acknowledged: true, insertedCount: r.inserted, skippedCount: r.skipped, insertedIds: ids };
        }
        insert(d) { return Array.isArray(d) ? this.insertMany(d) : this.insertOne(d); }
        // One engine call: `filter` as the user wrote it (narrowed to an _id by the one-document writes, so that
        // the positional `$` still finds its array element).
        _updateMany(filter, update) {
          const r = call('documents.updateMany', this._p({ filter: filter || {}, update: update }));
          L.wrote(this._db, this._name);
          return r;
        }
        // An upsert that matched nothing: the filter's equalities and the update, inserted (then updated by _id,
        // $setOnInsert applied as a $set), or the replacement with the filter's _id.
        _upsert(filter, update, replacement) {
          let document;
          if (replacement) {
            document = Object.assign({}, update);
            if (document._id === undefined) { const seed = upsertSeed(filter); if (seed._id !== undefined) document._id = seed._id; }
          } else {
            if (!isPlainObject(update) || !Object.keys(update).length || !Object.keys(update).every(function (k) { return k[0] === '$'; })) {
              throw new Error(L.t('upsertOperators'));
            }
            document = upsertSeed(filter);
          }
          if (document._id === undefined) document._id = this._newIds(1)[0];
          call('documents.insert', this._p({ document: document }));
          L.wrote(this._db, this._name);
          if (!replacement) {
            const then = {};
            for (const k of Object.keys(update)) {
              if (k === '$setOnInsert') then.$set = Object.assign({}, then.$set || {}, update[k]);
              else if (k === '$set') then.$set = Object.assign({}, update[k], then.$set || {});
              else then[k] = update[k];
            }
            if (Object.keys(then).length) {
              try {
                this._updateMany({ _id: document._id }, then);
              } catch (e) {
                // The update refused: the document inserted for it goes away again.
                try { call('documents.deleteMany', this._p({ filter: { _id: document._id } })); } catch (ignored) {}
                throw e;
              }
            }
          }
          return document._id;
        }
        updateMany(filter, update, options) {
          const o = checkOptions(options, ['upsert'], 'updateMany');
          permit(breadth(filter), this._name + '.updateMany', this._db, this._name);
          const r = this._updateMany(filter, update);
          if (o.upsert && !r.matchedCount) {
            const id = this._upsert(filter, update, false);
            return { acknowledged: true, matchedCount: 0, modifiedCount: 0, upsertedCount: 1, upsertedId: id };
          }
          return { acknowledged: true, matchedCount: r.matchedCount, modifiedCount: r.modifiedCount };
        }
        updateOne(filter, update, options) {
          const o = checkOptions(options, ['upsert'], 'updateOne');
          permit('write', this._name + '.updateOne', this._db, this._name);
          const d = this.findOne(filter, { _id: 1 });
          if (!d) {
            if (!o.upsert) return { acknowledged: true, matchedCount: 0, modifiedCount: 0 };
            const id = this._upsert(filter, update, false);
            return { acknowledged: true, matchedCount: 0, modifiedCount: 0, upsertedCount: 1, upsertedId: id };
          }
          const r = this._updateMany({ $and: [filter || {}, { _id: d._id }] }, update);
          return { acknowledged: true, matchedCount: r.matchedCount, modifiedCount: r.modifiedCount };
        }
        replaceOne(filter, document, options) {
          const o = checkOptions(options, ['upsert'], 'replaceOne');
          if (!isPlainObject(document) || Object.keys(document).some(function (k) { return k[0] === '$'; })) throw new Error(L.t('replaceOperators'));
          permit('write', this._name + '.replaceOne', this._db, this._name);
          const d = this.findOne(filter, { _id: 1 });
          if (!d) {
            if (!o.upsert) return { acknowledged: true, matchedCount: 0, modifiedCount: 0 };
            const id = this._upsert(filter, document, true);
            return { acknowledged: true, matchedCount: 0, modifiedCount: 0, upsertedCount: 1, upsertedId: id };
          }
          const r = call('documents.replace', this._p({ id: d._id, document: document }));
          L.wrote(this._db, this._name);
          return { acknowledged: true, matchedCount: r.matchedCount, modifiedCount: r.modifiedCount };
        }
        deleteMany(filter, options) {
          checkOptions(options, [], 'deleteMany');
          permit(breadth(filter), this._name + '.deleteMany', this._db, this._name);
          const r = call('documents.deleteMany', this._p({ filter: filter || {} }));
          L.wrote(this._db, this._name);
          return { acknowledged: true, deletedCount: r.deletedCount };
        }
        remove(filter, justOne) {
          const one = justOne === true || justOne === 1 || !!(justOne && justOne.justOne);
          return one ? this.deleteOne(filter) : this.deleteMany(filter);
        }
        deleteOne(filter, options) {
          checkOptions(options, [], 'deleteOne');
          permit('write', this._name + '.deleteOne', this._db, this._name);
          const d = this.findOne(filter, { _id: 1 });
          if (!d) return { acknowledged: true, deletedCount: 0 };
          const r = call('documents.deleteMany', this._p({ filter: { $and: [filter || {}, { _id: d._id }] } }));
          L.wrote(this._db, this._name);
          return { acknowledged: true, deletedCount: r.deletedCount };
        }
        createIndex(keys, options) {
          permit('write', this._name + '.createIndex', this._db, this._name);
          const p = this._p(Object.assign({}, options || {}, { keys: Object.keys(keys).map(function (k) { return [k, keys[k]]; }) }));
          const name = call('indexes.create', p).name;
          L.wrote(this._db, this._name);
          return name;
        }
        getIndexes() { return call('indexes.list', this._p()).indexes.map(function (i) { delete i.keys; return i; }); }
        dropIndex(name) {
          permit('destroy', L.t('dropIndex', name, this._name), this._db, this._name);
          call('indexes.drop', this._p({ name: name }));
          L.wrote(this._db, this._name);
          return { ok: 1 };
        }
        drop() {
          permit('destroyCollection', L.t('dropCollection', this._name), this._db, this._name);
          call('collections.drop', this._p());
          L.wrote(this._db, this._name);
          return true;
        }
        stats() { return database(this._db).runCommand({ collStats: this._name }); }
      }

      function database(name) {
        const base = {
          getName: function () { return name; },
          toString: function () { return name; },
          getCollection: function (c) { return new Collection(name, c); },
          getSiblingDB: function (n) { return database(n); },
          getCollectionNames: function () { return call('collections.list', { database: name }); },
          runCommand: function (command) { return call('database.command', { database: name, command: command }).result; },
          adminCommand: function (command) { return database('admin').runCommand(command); },
          stats: function () { return this.runCommand({ dbStats: 1 }); },
          serverStatus: function () { return this.runCommand({ serverStatus: 1 }); },
          version: function () { return this.runCommand({ buildInfo: 1 }).version; },
          createCollection: function (c) { permit('write', 'createCollection', name, c); call('collections.create', { database: name, collection: c }); L.wrote(name, c); return { ok: 1 }; },
          dropDatabase: function () { permit('destroy', L.t('dropDatabase', name), name, ''); call('databases.drop', { database: name }); L.wrote(name, ''); return { ok: 1, dropped: name }; },
        };
        return new Proxy(base, {
          get: function (target, property) {
            if (property in target) return target[property];
            if (typeof property !== 'string' || property === 'then' || property === 'toJSON') return undefined;
            return new Collection(name, property);
          },
        });
      }

      global.ObjectId = ObjectId; global.NumberLong = NumberLong; global.Long = NumberLong;
      global.NumberDecimal = NumberDecimal; global.Decimal128 = NumberDecimal; global.NumberInt = NumberInt; global.Int32 = NumberInt;
      global.ISODate = ISODate;
      global.db = database(L.database());
      global.use = function (n) { L.setDatabase(n); global.db = database(n); return L.t('currentDatabase', n); };
      global.show = function (what) {
        if (what === 'dbs' || what === 'databases') return call('databases.list', {}).join('\n');
        if (what === 'collections' || what === 'tables') return global.db.getCollectionNames().join('\n');
        throw new Error(L.t('unknownShow', String(what)));
      };
      global.print = function () { L.print(Array.prototype.map.call(arguments, function (x) { return typeof x === 'string' ? x : format(x); }).join(' '), 'result'); };
      global.printjson = function (x) { L.print(format(x), 'result'); };
      global.console = { log: global.print, info: global.print, warn: global.print, error: global.print };
      global.sleep = function () {};
      global.__display = function (v) {
        if (v === undefined) return;
        if (v instanceof Cursor || v instanceof AggregationCursor) return v.__display();
        if (Array.isArray(v) && v.length && v.every(function (x) { return x && typeof x === 'object' && !Array.isArray(x) && !(x instanceof Date) && !(x instanceof ObjectId); })) {
          return L.showDocuments(JSON.stringify(toEJ(v)), L.t('documents', String(v.length)), '');
        }
        L.print(typeof v === 'string' ? v : format(v), 'result');
      };
    })(this);
    """#
}

