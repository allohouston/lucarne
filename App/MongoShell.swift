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
    /// Documents to show in the results table, with a summary and, for a find, its query as shell text.
    var onDocuments: (([[String: Any]], String, String?) -> Void)?
    var onDatabaseChange: ((String) -> Void)?
    var onWrote: ((String, String) -> Void)?
    /// Asks the user on the main thread; answers whether to go on.
    var confirm: ((_ message: String, _ requireName: Bool, _ database: String, _ answer: @escaping (Bool) -> Void) -> Void)?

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

    init(rpc: AppEngine, favorite: Favorite, database: String) {
        self.rpc = rpc
        self.favorite = favorite
        self.database = database
    }

    /// Stops the run: a loop of pure JavaScript within a quarter of a second, a call to the database at once.
    func cancel() {
        stopFlag.set(true)
    }

    func run(_ code: String, done: @escaping () -> Void) {
        queue.async { [weak self] in
            guard let self else { return }
            self.stopFlag.set(false)
            self.productionConfirmed = []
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
        let showDocuments: @convention(block) (String, String, String) -> Void = { [weak self] json, summary, query in
            let documents = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [[String: Any]] ?? []
            DispatchQueue.main.async { self?.onDocuments?(documents, summary, query.isEmpty ? nil : query) }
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
            for (key, value) in object.pairs { params[key] = value }
        } catch {
            return encode(["error": String(localized: "paramètres illisibles : \(error.localizedDescription)")])
        }
        final class Box { var outcome: Result<Any, Error> = .failure(ConsoleError(message: "")) }
        let semaphore = DispatchSemaphore(value: 0)
        let box = Box()
        rpc.request(method: method, params: params) { result in
            box.outcome = result
            semaphore.signal()
        }
        // A stop does not wait for the server's answer: it is dropped when it comes.
        while semaphore.wait(timeout: .now() + 0.2) == .timedOut {
            if cancelled { return encode(["error": String(localized: "exécution interrompue")]) }
        }
        switch box.outcome {
        case .success(let value): return encode(["ok": value])
        case .failure(let error): return encode(["error": error.localizedDescription])
        }
    }

    private func encode(_ value: [String: Any]) -> String {
        guard JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed]) else {
            return #"{"error":"réponse illisible"}"#
        }
        return String(decoding: data, as: UTF8.self)
    }

    /// Before a write on `target` (the database the write goes to, not always the console's): a read-only
    /// connection refuses at once; production asks for the target database's name once per database per run, and
    /// at each write on a whole collection; a drop needs the Settings' consent and always asks for the name; elsewhere
    /// an `updateMany`/`deleteMany` without filter asks a simple confirmation. Empty answer: go on; else the reason.
    ///
    /// `kind`: `write`, `all` (a write on every document of a collection) or `destroy`.
    private func permit(kind: String, message: String, database target: String, collection: String) -> String {
        if favorite.readOnly {
            return String(localized: "connexion en lecture seule : écriture refusée")
        }
        let target = target.isEmpty ? database : target
        let destroying = kind == "destroy"
        let wholeCollection = kind == "all"
        if destroying, !AppSettings.allowDestructive {
            return String(localized: "opération destructive désactivée dans les Réglages")
        }
        let question: String
        let requireName: Bool
        if destroying {
            question = message
            requireName = true
        } else if favorite.production {
            guard wholeCollection || !productionConfirmed.contains(target) else { return "" }
            question = wholeCollection
                ? String(localized: "Ce script écrit sur la production « \(favorite.name) » (\(message)), sur tous les documents de « \(collection) ». Continuer ?")
                : String(localized: "Ce script écrit sur la production « \(favorite.name) » (\(message)). Continuer ?")
            requireName = true
        } else if wholeCollection {
            question = String(localized: "\(message) sans filtre : tous les documents de « \(collection) » sont concernés. Continuer ?")
            requireName = false
        } else {
            return ""
        }
        let semaphore = DispatchSemaphore(value: 0)
        final class Answer { var allowed = false }
        let answer = Answer()
        DispatchQueue.main.async { [weak self] in
            guard let confirm = self?.confirm else {
                semaphore.signal()
                return
            }
            confirm(question, requireName, target) { allowed in
                answer.allowed = allowed
                semaphore.signal()
            }
        }
        semaphore.wait()
        if answer.allowed, favorite.production, !destroying { productionConfirmed.insert(target) }
        return answer.allowed ? "" : String(localized: "écriture annulée")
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
            queryText(this._c._name, this._filter, this._projection, this._sort, this._limit));
        }
      }

      class AggregationCursor {
        constructor(collection, pipeline) { this._c = collection; this._pipeline = pipeline; this._buffer = null; this._position = 0; }
        toArray() { return call('aggregate.run', { database: this._c._db, collection: this._c._name, pipeline: this._pipeline }).documents; }
        forEach(f) { this.toArray().forEach(f); }
        map(f) { return this.toArray().map(f); }
        _fill() { if (!this._buffer) this._buffer = this.toArray(); }
        hasNext() { this._fill(); return this._position < this._buffer.length; }
        next() { this._fill(); return this._buffer[this._position++]; }
        itcount() { return this.toArray().length; }
        pretty() { return this; }
        __display() {
          const documents = this.toArray();
          const writes = this._pipeline.some(function (s) { return s && (s.$out !== undefined || s.$merge !== undefined); });
          if (writes) L.wrote(this._c._db, this._c._name);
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
          pipeline.push({ $group: { _id: '$' + field } });
          pipeline.push({ $sort: { _id: 1 } });
          return new AggregationCursor(this, pipeline).toArray().map(function (d) { return d._id; });
        }
        aggregate(pipeline) {
          const stages = Array.isArray(pipeline) ? pipeline : Array.prototype.slice.call(arguments).filter(function (s) { return s && Object.keys(s).some(function (k) { return k[0] === '$'; }); });
          if (stages.some(function (s) { return s && (s.$out !== undefined || s.$merge !== undefined); })) permit('write', this._name + ' : $out / $merge', this._db, this._name);
          return new AggregationCursor(this, stages);
        }
        insertOne(document) {
          permit('write', this._name + '.insertOne', this._db, this._name);
          if (document._id === undefined) document._id = new ObjectId();
          call('documents.insert', this._p({ document: document }));
          L.wrote(this._db, this._name);
          return { acknowledged: true, insertedId: document._id };
        }
        insertMany(documents) {
          permit('write', this._name + '.insertMany', this._db, this._name);
          const ids = {};
          documents.forEach(function (d, i) { if (d._id === undefined) d._id = new ObjectId(); ids[i] = d._id; });
          const r = call('documents.import', this._p({ text: JSON.stringify(toEJ(documents)), mode: 'skip' }));
          L.wrote(this._db, this._name);
          return { acknowledged: true, insertedCount: r.inserted, skippedCount: r.skipped, insertedIds: ids };
        }
        insert(d) { return Array.isArray(d) ? this.insertMany(d) : this.insertOne(d); }
        updateMany(filter, update) {
          permit(isEmptyFilter(filter) ? 'all' : 'write', this._name + '.updateMany', this._db, this._name);
          const r = call('documents.updateMany', this._p({ filter: filter || {}, update: update }));
          L.wrote(this._db, this._name);
          return { acknowledged: true, matchedCount: r.matchedCount, modifiedCount: r.modifiedCount };
        }
        updateOne(filter, update) {
          const d = this.findOne(filter, { _id: 1 });
          if (!d) return { acknowledged: true, matchedCount: 0, modifiedCount: 0 };
          return this.updateMany({ _id: d._id }, update);
        }
        replaceOne(filter, document) {
          permit('write', this._name + '.replaceOne', this._db, this._name);
          const d = this.findOne(filter, { _id: 1 });
          if (!d) return { acknowledged: true, matchedCount: 0, modifiedCount: 0 };
          call('documents.replace', this._p({ id: d._id, document: document }));
          L.wrote(this._db, this._name);
          return { acknowledged: true, matchedCount: 1, modifiedCount: 1 };
        }
        deleteMany(filter) {
          permit(isEmptyFilter(filter) ? 'all' : 'write', this._name + '.deleteMany', this._db, this._name);
          const r = call('documents.deleteMany', this._p({ filter: filter || {} }));
          L.wrote(this._db, this._name);
          return { acknowledged: true, deletedCount: r.deletedCount };
        }
        remove(filter, justOne) {
          const one = justOne === true || justOne === 1 || !!(justOne && justOne.justOne);
          return one ? this.deleteOne(filter) : this.deleteMany(filter);
        }
        deleteOne(filter) {
          const d = this.findOne(filter, { _id: 1 });
          if (!d) return { acknowledged: true, deletedCount: 0 };
          return this.deleteMany({ _id: d._id });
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
          permit('destroy', L.t('dropCollection', this._name), this._db, this._name);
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

