import AppKit
import Engine

// MARK: - Parsing

/// A console statement, as mongosh writes it.
enum ConsoleStatement {
    case showDatabases
    case showCollections
    case use(String)
    case runCommand(Any)
    case dropDatabase
    /// `db.coll.method(args)` followed by chained calls (`.sort(…).limit(…)`).
    case collection(name: String, method: String, args: [Any], chain: [(name: String, args: [Any])])
}

struct ConsoleError: Error {
    let message: String
}

enum ConsoleParser {
    /// The statements of a text with where each sits: split at `;`, and at line ends outside brackets unless the
    /// next line goes on with `.` (a chained call). `//` comments are left out.
    static func statements(in text: String) -> [(range: NSRange, text: String)] {
        let characters = Array(text.utf16)
        var result: [(NSRange, String)] = []
        var depth = 0
        var quote: UInt16?
        var escaped = false
        var start = 0
        var index = 0
        func flush(_ end: Int) {
            let range = NSRange(location: start, length: end - start)
            let piece = (text as NSString).substring(with: range)
            let cleaned = piece.split(separator: "\n", omittingEmptySubsequences: false)
                .map { line -> Substring in
                    let trimmed = line.drop { $0 == " " || $0 == "\t" }
                    return trimmed.hasPrefix("//") ? "" : line
                }
                .joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleaned.isEmpty { result.append((range, cleaned)) }
            start = end + 1
        }
        while index < characters.count {
            let c = characters[index]
            if let open = quote {
                if escaped { escaped = false } else if c == 0x5C { escaped = true } else if c == open { quote = nil }
            } else {
                switch c {
                case 0x22, 0x27, 0x60: quote = c                       // " ' `
                case 0x28, 0x5B, 0x7B: depth += 1                     // ( [ {
                case 0x29, 0x5D, 0x7D: depth = max(0, depth - 1)       // ) ] }
                case 0x3B where depth == 0: flush(index)              // ;
                case 0x0A where depth == 0:                           // new line
                    var next = index + 1
                    while next < characters.count, [0x20, 0x09, 0x0A, 0x0D].contains(characters[next]) { next += 1 }
                    if next >= characters.count || characters[next] != 0x2E { flush(index) }   // not a `.` going on
                default: break
                }
            }
            index += 1
        }
        flush(characters.count)
        return result
    }

    static func parse(_ raw: String) throws -> ConsoleStatement {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while text.hasSuffix(";") { text = String(text.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines) }
        let words = text.split(whereSeparator: \.isWhitespace).map(String.init)
        if words.first == "show", words.count == 2 {
            switch words[1] {
            case "dbs", "databases": return .showDatabases
            case "collections", "tables": return .showCollections
            default: throw ConsoleError(message: String(localized: "show \(words[1]) : inconnu (show dbs, show collections)"))
            }
        }
        if words.first == "use", words.count == 2 { return .use(words[1]) }
        guard text.hasPrefix("db.") || text.hasPrefix("db[") else {
            throw ConsoleError(message: String(localized: "commande inconnue : elle commence par db., show ou use"))
        }
        let chars = Array(text)
        var index = 2
        let collection: String
        if chars[index] == "[" {
            guard let close = chars[index...].firstIndex(of: "]") else { throw ConsoleError(message: String(localized: "crochet non fermé")) }
            collection = try stringArgument(String(chars[(index + 1)..<close]))
            index = close + 1
        } else {
            index += 1
            var name = ""
            while index < chars.count, chars[index] != ".", chars[index] != "(" {
                name.append(chars[index])
                index += 1
            }
            if index < chars.count, chars[index] == "(" {
                // A method of db itself: runCommand, getCollection, dropDatabase, getCollectionNames.
                let (args, next) = try callArguments(chars, from: index)
                switch name {
                case "runCommand", "adminCommand":
                    guard let command = args.first else { throw ConsoleError(message: String(localized: "runCommand : une commande { … } attendue")) }
                    return .runCommand(command)
                case "getCollectionNames": return .showCollections
                case "dropDatabase": return .dropDatabase
                case "getCollection":
                    guard let name = args.first as? String else { throw ConsoleError(message: String(localized: "getCollection : un nom attendu")) }
                    return try collectionCalls(name, chars, from: next)
                default:
                    throw ConsoleError(message: String(localized: "db.\(name)() n’est pas pris en charge"))
                }
            }
            collection = name
        }
        return try collectionCalls(collection, chars, from: index)
    }

    private static func collectionCalls(_ collection: String, _ chars: [Character], from start: Int) throws -> ConsoleStatement {
        var calls: [(String, [Any])] = []
        var index = start
        while index < chars.count {
            while index < chars.count, chars[index].isWhitespace { index += 1 }
            guard index < chars.count else { break }
            guard chars[index] == "." else { throw ConsoleError(message: String(localized: "un appel .méthode(…) attendu")) }
            index += 1
            var name = ""
            while index < chars.count, chars[index] != "(", !chars[index].isWhitespace {
                name.append(chars[index])
                index += 1
            }
            while index < chars.count, chars[index].isWhitespace { index += 1 }
            guard index < chars.count, chars[index] == "(" else {
                throw ConsoleError(message: String(localized: "\(name) : des parenthèses attendues"))
            }
            let (args, next) = try callArguments(chars, from: index)
            calls.append((name, args))
            index = next
        }
        guard let first = calls.first else { throw ConsoleError(message: String(localized: "db.\(collection) : une méthode attendue (find, aggregate…)")) }
        return .collection(name: collection, method: first.0, args: first.1, chain: Array(calls.dropFirst()))
    }

    /// The arguments between the parentheses at `start`, read as the shell does, and the index after `)`.
    private static func callArguments(_ chars: [Character], from start: Int) throws -> ([Any], Int) {
        var depth = 0
        var quote: Character?
        var escaped = false
        var index = start
        while index < chars.count {
            let c = chars[index]
            if let open = quote {
                if escaped { escaped = false } else if c == "\\" { escaped = true } else if c == open { quote = nil }
            } else if c == "\"" || c == "'" {
                quote = c
            } else if c == "(" || c == "[" || c == "{" {
                depth += 1
            } else if c == ")" || c == "]" || c == "}" {
                depth -= 1
                if depth == 0, c == ")" {
                    let inside = String(chars[(start + 1)..<index]).trimmingCharacters(in: .whitespacesAndNewlines)
                    let args = inside.isEmpty ? [] : try array("[" + inside + "]")
                    return (args, index + 1)
                }
            }
            index += 1
        }
        throw ConsoleError(message: String(localized: "parenthèse non fermée"))
    }

    private static func array(_ text: String) throws -> [Any] {
        do {
            return try ShellSyntax.parseArray(text)
        } catch ShellSyntax.Error.syntax(let message, let position) {
            throw ConsoleError(message: String(localized: "\(message) (position \(position))"))
        }
    }

    private static func stringArgument(_ text: String) throws -> String {
        guard let value = try array("[" + text + "]").first as? String else { throw ConsoleError(message: String(localized: "un nom de collection attendu")) }
        return value
    }
}

// MARK: - Window

/// A console on a database: mongosh's everyday commands, run through the app's engine, with its journal and its
/// production confirmations. ⌘↩ runs the statement at the cursor (or the selection), ⇧⌘↩ all of them.
final class ConsoleController: NSWindowController, NSWindowDelegate {
    /// Opens a find of the console in the main window's table: database, collection and query.
    var onOpenInTable: ((String, String, MongoQuery) -> Void)?
    /// A write ran: the window reloads what it shows of this database.
    var onWrote: ((String, String) -> Void)?
    var onClose: (() -> Void)?

    private let rpc: AppEngine
    private let favorite: Favorite
    private var database: String
    private let editor = ConsoleEditor()
    private let output = NSTextView()
    private let placeLabel = NSTextField(labelWithString: "")
    private let openButton = NSButton(title: String(localized: "Ouvrir dans la table"), target: nil, action: nil)
    private let spinner = NSProgressIndicator()
    private var lastFind: (collection: String, query: MongoQuery)?
    private var queue: [String] = []
    private var running = false
    private var history: [String]
    private var historyIndex: Int?
    private var productionGate: BulkProductionGate?

    private static let historyKey = "Lucarne.consoleHistory"
    private static let shownLimit = 50

    init(rpc: AppEngine, favorite: Favorite, database: String, initial: String? = nil) {
        self.rpc = rpc
        self.favorite = favorite
        self.database = database
        history = UserDefaults.standard.stringArray(forKey: Self.historyKey) ?? []
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 640),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.minSize = NSSize(width: 560, height: 360)
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
        build(initial: initial)
        updatePlace()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func windowWillClose(_ notification: Notification) {
        onClose?()
    }

    private func build(initial: String?) {
        guard let window else { return }
        let accent = favoriteColor(favorite.color) ?? .controlAccentColor
        let icon = NSImageView(image: NSImage(systemSymbolName: "terminal.fill", accessibilityDescription: nil) ?? NSImage())
        icon.symbolConfiguration = .init(pointSize: 15, weight: .semibold)
        icon.contentTintColor = accent
        placeLabel.font = .systemFont(ofSize: 14, weight: .semibold)
        placeLabel.lineBreakMode = .byTruncatingMiddle
        placeLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let run = NSButton(title: String(localized: "Exécuter"), target: self, action: #selector(runCurrent(_:)))
        run.image = NSImage(systemSymbolName: "play.fill", accessibilityDescription: nil)
        run.imagePosition = .imageLeading
        run.bezelColor = .controlAccentColor
        run.controlSize = .large
        run.font = .systemFont(ofSize: 13, weight: .semibold)
        run.toolTip = String(localized: "Exécuter la commande sous le curseur, ou la sélection (⌘↩)")
        let runAll = NSButton(title: String(localized: "Tout exécuter"), target: self, action: #selector(runAll(_:)))
        runAll.controlSize = .large
        runAll.toolTip = String(localized: "Exécuter toutes les commandes, dans l’ordre (⇧⌘↩)")
        openButton.target = self
        openButton.action = #selector(openInTable(_:))
        openButton.controlSize = .large
        openButton.isEnabled = false
        openButton.toolTip = String(localized: "Ouvrir le dernier find dans la table de la fenêtre principale")
        let clear = NSButton(image: NSImage(systemSymbolName: "trash", accessibilityDescription: String(localized: "Effacer la sortie")) ?? NSImage(),
                             target: self, action: #selector(clearOutput(_:)))
        clear.bezelStyle = .accessoryBarAction
        clear.toolTip = String(localized: "Effacer la sortie (⌘K)")
        clear.keyEquivalent = "k"
        clear.keyEquivalentModifierMask = .command
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        let header = NSStackView(views: [icon, placeLabel, spinner, NSView(), clear, openButton, runAll, run])
        header.spacing = 8
        header.alignment = .centerY
        header.edgeInsets = NSEdgeInsets(top: 10, left: 14, bottom: 10, right: 14)
        header.translatesAutoresizingMaskIntoConstraints = false

        editor.font = .monospacedSystemFont(ofSize: 13.5, weight: .regular)
        editor.isRichText = false
        editor.allowsUndo = true
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.isAutomaticTextReplacementEnabled = false
        editor.textContainerInset = NSSize(width: 8, height: 10)
        editor.isVerticallyResizable = true
        editor.autoresizingMask = [.width]
        editor.textContainer?.widthTracksTextView = true
        editor.string = initial ?? ""
        editor.onRun = { [weak self] all in all ? self?.runAll(nil) : self?.runCurrent(nil) }
        editor.onHistory = { [weak self] step in self?.browseHistory(step) }
        let editorScroll = NSScrollView()
        editorScroll.hasVerticalScroller = true
        editorScroll.documentView = editor
        let hint = NSTextField(labelWithString: String(localized: "db.coll.find({…}).sort({…}).limit(n) · aggregate([…]) · countDocuments · distinct · insertOne/Many · updateOne/Many · deleteOne/Many · createIndex · getIndexes · db.runCommand({…}) · show collections · use base   —   ⌘↩ exécute · ⌥↑ ⌥↓ historique"))
        hint.font = .systemFont(ofSize: 11)
        hint.textColor = .tertiaryLabelColor
        hint.lineBreakMode = .byTruncatingTail
        let editorBox = NSStackView(views: [editorScroll, hint])
        editorBox.orientation = .vertical
        editorBox.spacing = 4
        editorBox.edgeInsets = NSEdgeInsets(top: 0, left: 0, bottom: 6, right: 0)
        hint.leadingAnchor.constraint(equalTo: editorBox.leadingAnchor, constant: 12).isActive = true
        editorScroll.widthAnchor.constraint(equalTo: editorBox.widthAnchor).isActive = true

        output.isEditable = false
        output.isSelectable = true
        output.font = .monospacedSystemFont(ofSize: 12.5, weight: .regular)
        output.textContainerInset = NSSize(width: 8, height: 10)
        output.isVerticallyResizable = true
        output.autoresizingMask = [.width]
        output.textContainer?.widthTracksTextView = true
        output.backgroundColor = NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? NSColor(white: 0.1, alpha: 1) : NSColor(white: 0.975, alpha: 1)
        }
        let outputScroll = NSScrollView()
        outputScroll.hasVerticalScroller = true
        outputScroll.documentView = output

        let split = NSSplitView()
        split.isVertical = false
        split.dividerStyle = .thin
        split.addArrangedSubview(editorBox)
        split.addArrangedSubview(outputScroll)
        split.translatesAutoresizingMaskIntoConstraints = false
        let rule = NSBox()
        rule.boxType = .separator
        rule.translatesAutoresizingMaskIntoConstraints = false

        let content = NSView()
        content.addSubview(header)
        content.addSubview(rule)
        content.addSubview(split)
        window.contentView = content
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: content.topAnchor),
            header.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            rule.topAnchor.constraint(equalTo: header.bottomAnchor),
            rule.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            rule.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            split.topAnchor.constraint(equalTo: rule.bottomAnchor),
            split.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            split.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            split.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            editorBox.heightAnchor.constraint(greaterThanOrEqualToConstant: 120),
        ])
        content.layoutSubtreeIfNeeded()
        split.setPosition(220, ofDividerAt: 0)
        window.initialFirstResponder = editor
        print(String(localized: "Console sur \(favorite.name) › \(database)."), style: .note)
        if favorite.production {
            print(String(localized: "Production : chaque écriture demande le nom de la base."), style: .warning)
        }
    }

    private func updatePlace() {
        placeLabel.stringValue = "\(favorite.name) › \(database)"
        window?.title = String(localized: "Console · \(favorite.name) › \(database)")
    }

    // MARK: Output

    private enum Style { case command, result, note, warning, error }

    private func print(_ text: String, style: Style) {
        let font: NSFont
        let color: NSColor
        switch style {
        case .command:
            font = .monospacedSystemFont(ofSize: 12.5, weight: .semibold)
            color = .controlAccentColor
        case .result:
            font = .monospacedSystemFont(ofSize: 12.5, weight: .regular)
            color = .labelColor
        case .note:
            font = .systemFont(ofSize: 12, weight: .medium)
            color = .secondaryLabelColor
        case .warning:
            font = .systemFont(ofSize: 12, weight: .semibold)
            color = .systemOrange
        case .error:
            font = .monospacedSystemFont(ofSize: 12.5, weight: .medium)
            color = .systemRed
        }
        let storage = output.textStorage
        storage?.append(NSAttributedString(string: text + "\n", attributes: [.font: font, .foregroundColor: color]))
        output.scrollToEndOfDocument(nil)
    }

    @objc private func clearOutput(_ sender: Any?) {
        output.string = ""
    }

    // MARK: Running

    @objc private func runCurrent(_ sender: Any?) {
        let range = editor.selectedRange()
        let text = editor.string
        if range.length > 0 {
            enqueue(ConsoleParser.statements(in: (text as NSString).substring(with: range)).map(\.text))
            return
        }
        let statements = ConsoleParser.statements(in: text)
        // The statement under the cursor, or the last one before it.
        let caret = range.location
        let current = statements.last { $0.range.location <= caret } ?? statements.first
        enqueue(current.map { [$0.text] } ?? [])
    }

    @objc private func runAll(_ sender: Any?) {
        enqueue(ConsoleParser.statements(in: editor.string).map(\.text))
    }

    private func enqueue(_ statements: [String]) {
        guard !statements.isEmpty else { return }
        queue.append(contentsOf: statements)
        for statement in statements where history.last != statement {
            history.append(statement)
        }
        history = Array(history.suffix(200))
        UserDefaults.standard.set(history, forKey: Self.historyKey)
        historyIndex = nil
        next()
    }

    private func next() {
        guard !running, !queue.isEmpty else {
            if queue.isEmpty { spinner.stopAnimation(nil) }
            return
        }
        let text = queue.removeFirst()
        running = true
        spinner.startAnimation(nil)
        print("› " + text, style: .command)
        let started = Date()
        execute(text) { [weak self] in
            guard let self else { return }
            let seconds = String(format: "%.0f ms", Date().timeIntervalSince(started) * 1000)
            self.print(seconds, style: .note)
            self.running = false
            self.next()
        }
    }

    private func browseHistory(_ step: Int) {
        guard !history.isEmpty else { return }
        let index = max(0, min(history.count - 1, (historyIndex ?? history.count) + step))
        historyIndex = index
        editor.string = history[index]
        editor.setSelectedRange(NSRange(location: (editor.string as NSString).length, length: 0))
    }

    @objc private func openInTable(_ sender: Any?) {
        guard let lastFind else { return }
        onOpenInTable?(database, lastFind.collection, lastFind.query)
    }

    private var base: [String: Any] { ["connection": favorite.id, "database": database] }

    private func request(_ method: String, _ params: [String: Any], done: @escaping (Result<Any, Error>) -> Void) {
        rpc.request(method: method, params: params) { result in
            DispatchQueue.main.async { done(result) }
        }
    }

    private func fail(_ error: Error, _ done: () -> Void) {
        print((error as? ConsoleError)?.message ?? error.localizedDescription, style: .error)
        done()
    }

    private func execute(_ text: String, done: @escaping () -> Void) {
        let statement: ConsoleStatement
        do {
            statement = try ConsoleParser.parse(text)
        } catch {
            return fail(error, done)
        }
        switch statement {
        case .showDatabases:
            request("databases.list", ["connection": favorite.id]) { [weak self] result in
                guard let self else { return }
                switch result {
                case .success(let value): self.print(stringList(value).joined(separator: "\n"), style: .result)
                case .failure(let error): return self.fail(error, done)
                }
                done()
            }
        case .showCollections:
            request("collections.list", base) { [weak self] result in
                guard let self else { return }
                switch result {
                case .success(let value): self.print(stringList(value).joined(separator: "\n"), style: .result)
                case .failure(let error): return self.fail(error, done)
                }
                done()
            }
        case .use(let name):
            database = name
            updatePlace()
            print(String(localized: "base courante : \(name)"), style: .note)
            done()
        case .runCommand(let command):
            request("database.command", base.merging(["command": command]) { $1 }) { [weak self] result in
                guard let self else { return }
                switch result {
                case .success(let value): self.print(prettyJSON((value as? [String: Any])?["result"] ?? value), style: .result)
                case .failure(let error): return self.fail(error, done)
                }
                done()
            }
        case .dropDatabase:
            guard AppSettings.allowDestructive else {
                return fail(ConsoleError(message: String(localized: "dropDatabase : opération destructive désactivée dans les Réglages")), done)
            }
            confirm(String(localized: "Supprimer la base « \(database) » ?"), requireName: true) { [weak self] ok in
                guard let self, ok else { return done() }
                self.write("databases.drop", self.base, done: done) { _ in String(localized: "base supprimée") }
            }
        case .collection(let name, let method, let args, let chain):
            runCollection(name, method, args, chain, text: text, done: done)
        }
    }

    private func object(_ value: Any?) -> Any? {
        value is OrderedObject || value is [String: Any] ? value : nil
    }

    // swiftlint:disable:next function_body_length cyclomatic_complexity
    private func runCollection(_ name: String, _ method: String, _ args: [Any], _ chain: [(name: String, args: [Any])], text: String, done: @escaping () -> Void) {
        var params = base
        params["collection"] = name
        let filter = object(args.first) ?? [String: Any]()
        switch method {
        case "find", "findOne":
            params["filter"] = filter
            if let projection = object(args.dropFirst().first) { params["projection"] = projection }
            var limit: Int? = method == "findOne" ? 1 : nil
            var countOnly = false
            for call in chain {
                switch call.name {
                case "sort": params["sort"] = object(call.args.first)
                case "limit": limit = (call.args.first as? NSNumber)?.intValue
                case "skip": params["skip"] = (call.args.first as? NSNumber)?.intValue
                case "projection": params["projection"] = object(call.args.first)
                case "count", "size", "itcount": countOnly = true
                case "pretty", "toArray": break
                default: return fail(ConsoleError(message: String(localized: ".\(call.name)() n’est pas pris en charge après find")), done)
                }
            }
            if countOnly {
                return count(params, done: done)
            }
            params["limit"] = limit ?? Self.shownLimit
            if method == "find" {
                lastFind = (name, (try? MongoQueryText.parse(text)) ?? MongoQuery())
                openButton.isEnabled = true
            }
            request("documents.find", params) { [weak self] result in
                guard let self else { return }
                switch result {
                case .success(let value):
                    let documents = documentList(value)
                    if method == "findOne" {
                        self.print(documents.first.map(prettyJSON) ?? "null", style: .result)
                    } else {
                        for document in documents { self.print(prettyJSON(document), style: .result) }
                        let shown = countText(documents.count, one: String(localized: "document"), many: String(localized: "documents"))
                        if limit == nil, documents.count >= Self.shownLimit {
                            self.print(String(localized: "\(shown) affichés : .limit(n) pour en voir plus, ou « Ouvrir dans la table »"), style: .note)
                        } else {
                            self.print(shown, style: .note)
                        }
                    }
                case .failure(let error): return self.fail(error, done)
                }
                done()
            }
        case "countDocuments", "count":
            params["filter"] = filter
            count(params, done: done)
        case "estimatedDocumentCount":
            count(params, done: done)
        case "distinct":
            guard let field = args.first as? String else { return fail(ConsoleError(message: String(localized: "distinct : un nom de champ attendu")), done) }
            var pipeline: [Any] = []
            if let match = object(args.dropFirst().first) { pipeline.append(["$match": match]) }
            pipeline.append(["$group": ["_id": "$" + field]])
            pipeline.append(["$sort": ["_id": 1]])
            params["pipeline"] = pipeline
            request("aggregate.run", params) { [weak self] result in
                guard let self else { return }
                switch result {
                case .success(let value):
                    let values = documentList(value).map { $0["_id"] ?? NSNull() }
                    self.print(prettyJSON(values), style: .result)
                    self.print(countText(values.count, one: String(localized: "valeur"), many: String(localized: "valeurs")), style: .note)
                case .failure(let error): return self.fail(error, done)
                }
                done()
            }
        case "aggregate":
            guard let pipeline = args.first as? [Any] else { return fail(ConsoleError(message: String(localized: "aggregate : un pipeline […] attendu")), done) }
            params["pipeline"] = pipeline
            let writes = pipeline.contains { stage in
                let keys: [String] = (stage as? OrderedObject)?.keys ?? (stage as? [String: Any]).map { Array($0.keys) } ?? []
                return keys.contains("$out") || keys.contains("$merge")
            }
            let send = { [weak self] in
                self?.request("aggregate.run", params) { [weak self] result in
                    guard let self else { return }
                    switch result {
                    case .success(let value):
                        let documents = documentList(value)
                        for document in documents.prefix(Self.shownLimit) { self.print(prettyJSON(document), style: .result) }
                        let more = documents.count > Self.shownLimit ? String(localized: " (\(Self.shownLimit) affichés)") : ""
                        self.print(countText(documents.count, one: String(localized: "document"), many: String(localized: "documents")) + more, style: .note)
                        if writes { self.onWrote?(self.database, name) }
                    case .failure(let error): return self.fail(error, done)
                    }
                    done()
                }
            }
            if writes {
                confirm(String(localized: "Ce pipeline écrit ($out ou $merge) dans « \(database) ». Continuer ?"), requireName: favorite.production) { ok in
                    ok ? send() : done()
                }
            } else {
                send()
            }
        case "insertOne":
            guard let document = object(args.first) else { return fail(ConsoleError(message: String(localized: "insertOne : un document { … } attendu")), done) }
            params["document"] = document
            confirmProduction(String(localized: "Insérer un document dans « \(name) » ?")) { [weak self] ok in
                guard let self, ok else { return done() }
                self.write("documents.insert", params, collection: name, done: done) { value in
                    String(localized: "inséré : \(prettyJSON((value as? [String: Any])?["insertedId"] ?? ""))")
                }
            }
        case "insertMany":
            guard let documents = args.first as? [Any], !documents.isEmpty else {
                return fail(ConsoleError(message: String(localized: "insertMany : un tableau de documents attendu")), done)
            }
            params["text"] = "[" + documents.map(Self.shellText).joined(separator: ",") + "]"
            params["mode"] = "skip"
            confirmProduction(String(localized: "Insérer \(documents.count) documents dans « \(name) » ?")) { [weak self] ok in
                guard let self, ok else { return done() }
                self.write("documents.import", params, collection: name, done: done) { value in
                    let object = value as? [String: Any]
                    let inserted = intValue(object?["inserted"]) ?? 0
                    let skipped = intValue(object?["skipped"]) ?? 0
                    return String(localized: "\(inserted) insérés") + (skipped > 0 ? String(localized: ", \(skipped) _id déjà présents ignorés") : "")
                }
            }
        case "updateOne", "updateMany", "deleteOne", "deleteMany":
            let isUpdate = method.hasPrefix("update")
            let many = method.hasSuffix("Many")
            guard object(args.first) != nil else { return fail(ConsoleError(message: String(localized: "\(method) : un filtre { … } attendu")), done) }
            if isUpdate {
                guard let update = object(args.dropFirst().first) else {
                    return fail(ConsoleError(message: String(localized: "\(method) : un update { $set: … } attendu")), done)
                }
                params["update"] = update
            }
            params["filter"] = filter
            // updateOne and deleteOne: the first matching document, by its _id.
            resolveTarget(params, many: many) { [weak self] target in
                guard let self else { return done() }
                guard let target, let count = target.count, count > 0 else {
                    self.print(String(localized: "aucun document ne correspond"), style: .note)
                    return done()
                }
                var params = params
                params["filter"] = target.filter
                let verb = isUpdate ? String(localized: "Modifier") : String(localized: "Supprimer")
                let what = countText(count, one: String(localized: "document"), many: String(localized: "documents"))
                self.confirm(String(localized: "\(verb) \(what) de « \(name) » ?"), requireName: self.favorite.production, always: many) { ok in
                    guard ok else { return done() }
                    self.write(isUpdate ? "documents.updateMany" : "documents.deleteMany", params, collection: name, done: done) { value in
                        let object = value as? [String: Any]
                        if isUpdate {
                            return String(localized: "\(intValue(object?["modifiedCount"]) ?? 0) modifiés sur \(intValue(object?["matchedCount"]) ?? 0) trouvés · journalisé")
                        }
                        return String(localized: "\(intValue(object?["deletedCount"]) ?? 0) supprimés · journalisé")
                    }
                }
            }
        case "createIndex":
            guard let keys = args.first as? OrderedObject else { return fail(ConsoleError(message: String(localized: "createIndex : des clés { champ: 1 } attendues")), done) }
            params["keys"] = keys.pairs.map { [$0.key, $0.value] }
            if let options = args.dropFirst().first as? OrderedObject {
                for (key, value) in options.pairs where ["name", "unique", "sparse", "hidden", "expireAfterSeconds", "partialFilterExpression", "collation"].contains(key) {
                    params[key] = value
                }
            }
            confirmProduction(String(localized: "Créer cet index sur « \(name) » ?")) { [weak self] ok in
                guard let self, ok else { return done() }
                self.write("indexes.create", params, collection: name, done: done) { value in
                    String(localized: "index créé : \((value as? [String: Any])?["name"] as? String ?? "")")
                }
            }
        case "getIndexes":
            request("indexes.list", params) { [weak self] result in
                guard let self else { return }
                switch result {
                case .success(let value): self.print(prettyJSON((value as? [String: Any])?["indexes"] ?? []), style: .result)
                case .failure(let error): return self.fail(error, done)
                }
                done()
            }
        case "stats":
            request("database.command", base.merging(["command": OrderedObject([("collStats", name)])]) { $1 }) { [weak self] result in
                guard let self else { return }
                switch result {
                case .success(let value): self.print(prettyJSON((value as? [String: Any])?["result"] ?? value), style: .result)
                case .failure(let error): return self.fail(error, done)
                }
                done()
            }
        case "drop":
            guard AppSettings.allowDestructive else {
                return fail(ConsoleError(message: String(localized: "drop : opération destructive désactivée dans les Réglages")), done)
            }
            confirm(String(localized: "Supprimer la collection « \(name) » ?"), requireName: true) { [weak self] ok in
                guard let self, ok else { return done() }
                self.write("collections.drop", params, collection: name, done: done) { _ in String(localized: "collection supprimée") }
            }
        default:
            fail(ConsoleError(message: String(localized: ".\(method)() n’est pas pris en charge dans la console")), done)
        }
    }

    private func count(_ params: [String: Any], done: @escaping () -> Void) {
        request("documents.count", params) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let value): self.print(grouped(intValue((value as? [String: Any])?["count"]) ?? 0), style: .result)
            case .failure(let error): return self.fail(error, done)
            }
            done()
        }
    }

    /// The filter a write goes to and how many documents it touches: all those matching, or the first one.
    private func resolveTarget(_ params: [String: Any], many: Bool, done: @escaping ((filter: Any, count: Int?)?) -> Void) {
        if many {
            request("documents.count", params) { result in
                let count = (try? result.get()).flatMap { intValue(($0 as? [String: Any])?["count"]) }
                done(count.map { (params["filter"] ?? [String: Any](), $0) })
            }
            return
        }
        var find = params
        find["limit"] = 1
        find["projection"] = ["_id": 1]
        find["update"] = nil
        request("documents.find", find) { result in
            guard let id = (try? result.get()).flatMap({ documentList($0).first?["_id"] }) else { return done(nil) }
            done((["_id": id], 1))
        }
    }

    private func write(
        _ method: String, _ params: [String: Any], collection: String? = nil, done: @escaping () -> Void, message: @escaping (Any) -> String
    ) {
        request(method, params) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let value):
                self.print(message(value), style: .result)
                self.onWrote?(self.database, collection ?? "")
            case .failure(let error):
                return self.fail(error, done)
            }
            done()
        }
    }

    private func confirmProduction(_ question: String, then: @escaping (Bool) -> Void) {
        guard favorite.production else { return then(true) }
        confirm(question, requireName: true, then: then)
    }

    /// Asks before a write: on production (or for `requireName`), the database name must be typed.
    private func confirm(_ question: String, requireName: Bool, always: Bool = true, then: @escaping (Bool) -> Void) {
        guard let window, always || requireName else { return then(true) }
        let alert = NSAlert()
        alert.alertStyle = requireName ? .critical : .warning
        alert.messageText = question
        alert.informativeText = requireName
            ? String(localized: "\(favorite.name) › \(database). Tapez le nom de la base pour confirmer.")
            : String(localized: "\(favorite.name) › \(database). Les documents sont journalisés avant l’écriture.")
        alert.addButton(withTitle: String(localized: "Exécuter"))
        alert.addButton(withTitle: String(localized: "Annuler"))
        var field: NSTextField?
        if requireName {
            let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
            input.placeholderString = database
            alert.accessoryView = input
            alert.window.initialFirstResponder = input
            productionGate = BulkProductionGate(expected: database, confirmButton: alert.buttons[0])
            input.delegate = productionGate
            field = input
        }
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self else { return }
            self.productionGate = nil
            then(response == .alertFirstButtonReturn && (!requireName || field?.stringValue == self.database))
        }
    }

    /// A parsed value back to shell text, for the engine's paste reader (ordered objects keep their key order).
    private static func shellText(_ value: Any) -> String {
        switch value {
        case let object as OrderedObject:
            return "{" + object.pairs.map { compactJSON($0.key) + ":" + shellText($0.value) }.joined(separator: ",") + "}"
        case let array as [Any]:
            return "[" + array.map(shellText).joined(separator: ",") + "]"
        default:
            return compactJSON(value)
        }
    }
}

/// The console's editor: ⌘↩ runs, ⇧⌘↩ runs all, ⌥↑ ⌥↓ go through the history.
final class ConsoleEditor: NSTextView {
    var onRun: ((Bool) -> Void)?
    var onHistory: ((Int) -> Void)?

    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if event.keyCode == 36 || event.keyCode == 76, flags.contains(.command) {
            onRun?(flags.contains(.shift))
            return
        }
        if flags.contains(.option), event.keyCode == 126 || event.keyCode == 125 {
            onHistory?(event.keyCode == 126 ? -1 : 1)
            return
        }
        super.keyDown(with: event)
    }
}
