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
    private let outputScroll = NSScrollView()
    private let outputTabs = NSSegmentedControl()
    private let resultSummary = NSTextField(labelWithString: "")
    private let resultsTable = ResultsTable()
    private let split = NSSplitView()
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

        // Toolbar: where the console runs, then its actions.
        let icon = NSImageView(image: NSImage(systemSymbolName: "terminal.fill", accessibilityDescription: nil) ?? NSImage())
        icon.symbolConfiguration = .init(pointSize: 13, weight: .semibold)
        icon.contentTintColor = accent
        placeLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        placeLabel.lineBreakMode = .byTruncatingMiddle
        placeLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let run = toolbarButton("play.fill", String(localized: "Exécuter"), String(localized: "Exécuter la commande sous le curseur, ou la sélection (⌘↩)"), #selector(runCurrent(_:)))
        run.contentTintColor = .systemGreen
        let runAll = toolbarButton("forward.end.fill", String(localized: "Tout exécuter"), String(localized: "Exécuter toutes les commandes, dans l’ordre (⇧⌘↩)"), #selector(runAll(_:)))
        runAll.contentTintColor = .systemGreen
        openButton.image = NSImage(systemSymbolName: "tablecells", accessibilityDescription: nil)
        openButton.imagePosition = .imageLeading
        openButton.bezelStyle = .accessoryBarAction
        openButton.target = self
        openButton.action = #selector(openInTable(_:))
        openButton.isEnabled = false
        openButton.toolTip = String(localized: "Ouvrir le dernier find dans la table de la fenêtre principale")
        let clear = toolbarButton("trash", String(localized: "Effacer"), String(localized: "Effacer la sortie (⌘K)"), #selector(clearOutput(_:)))
        clear.keyEquivalent = "k"
        clear.keyEquivalentModifierMask = .command
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        let toolbar = NSStackView(views: [icon, placeLabel, toolbarDivider(), run, runAll, toolbarDivider(), openButton, clear, NSView(), spinner])
        toolbar.spacing = 6
        toolbar.alignment = .centerY
        toolbar.edgeInsets = NSEdgeInsets(top: 0, left: 12, bottom: 0, right: 12)
        let toolbarBand = ToolbarBand()
        toolbarBand.translatesAutoresizingMaskIntoConstraints = false
        toolbar.translatesAutoresizingMaskIntoConstraints = false
        toolbarBand.addSubview(toolbar)

        // Editor, with line numbers.
        editor.font = .monospacedSystemFont(ofSize: 13.5, weight: .regular)
        editor.isRichText = false
        editor.allowsUndo = true
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.isAutomaticTextReplacementEnabled = false
        editor.isAutomaticSpellingCorrectionEnabled = false
        editor.textContainerInset = NSSize(width: 6, height: 8)
        editor.isVerticallyResizable = true
        editor.autoresizingMask = [.width]
        editor.textContainer?.widthTracksTextView = true
        editor.string = initial ?? ""
        editor.onRun = { [weak self] all in all ? self?.runAll(nil) : self?.runCurrent(nil) }
        editor.onHistory = { [weak self] step in self?.browseHistory(step) }
        let editorScroll = NSScrollView()
        editorScroll.hasVerticalScroller = true
        editorScroll.documentView = editor
        editorScroll.hasVerticalRuler = true
        editorScroll.verticalRulerView = LineNumberRuler(textView: editor)
        editorScroll.rulersVisible = true

        // Below: the documents in a table, or the raw output.
        outputTabs.segmentStyle = .automatic
        outputTabs.segmentCount = 2
        outputTabs.setLabel(String(localized: "Résultats"), forSegment: 0)
        outputTabs.setLabel(String(localized: "Sortie"), forSegment: 1)
        outputTabs.setImage(NSImage(systemSymbolName: "tablecells", accessibilityDescription: nil), forSegment: 0)
        outputTabs.setImage(NSImage(systemSymbolName: "text.alignleft", accessibilityDescription: nil), forSegment: 1)
        outputTabs.selectedSegment = 1
        outputTabs.target = self
        outputTabs.action = #selector(outputTabChanged(_:))
        outputTabs.controlSize = .small
        resultSummary.font = .systemFont(ofSize: 12, weight: .medium)
        resultSummary.textColor = .secondaryLabelColor
        resultSummary.lineBreakMode = .byTruncatingTail
        resultSummary.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let outputBar = NSStackView(views: [outputTabs, resultSummary])
        outputBar.spacing = 10
        outputBar.alignment = .centerY
        outputBar.edgeInsets = NSEdgeInsets(top: 0, left: 10, bottom: 0, right: 10)
        let outputBand = ToolbarBand()
        outputBand.translatesAutoresizingMaskIntoConstraints = false
        outputBar.translatesAutoresizingMaskIntoConstraints = false
        outputBand.addSubview(outputBar)

        output.isEditable = false
        output.isSelectable = true
        output.font = .monospacedSystemFont(ofSize: 12.5, weight: .regular)
        output.textContainerInset = NSSize(width: 8, height: 8)
        output.isVerticallyResizable = true
        output.autoresizingMask = [.width]
        output.textContainer?.widthTracksTextView = true
        output.backgroundColor = NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? NSColor(white: 0.1, alpha: 1) : NSColor(white: 0.975, alpha: 1)
        }
        outputScroll.hasVerticalScroller = true
        outputScroll.documentView = output
        outputScroll.translatesAutoresizingMaskIntoConstraints = false
        resultsTable.translatesAutoresizingMaskIntoConstraints = false
        resultsTable.isHidden = true

        let bottom = NSView()
        for view in [outputBand, outputScroll, resultsTable] { bottom.addSubview(view) }
        NSLayoutConstraint.activate([
            outputBand.topAnchor.constraint(equalTo: bottom.topAnchor),
            outputBand.leadingAnchor.constraint(equalTo: bottom.leadingAnchor),
            outputBand.trailingAnchor.constraint(equalTo: bottom.trailingAnchor),
            outputBand.heightAnchor.constraint(equalToConstant: 32),
            outputBar.leadingAnchor.constraint(equalTo: outputBand.leadingAnchor),
            outputBar.trailingAnchor.constraint(equalTo: outputBand.trailingAnchor),
            outputBar.centerYAnchor.constraint(equalTo: outputBand.centerYAnchor),
            outputScroll.topAnchor.constraint(equalTo: outputBand.bottomAnchor),
            outputScroll.leadingAnchor.constraint(equalTo: bottom.leadingAnchor),
            outputScroll.trailingAnchor.constraint(equalTo: bottom.trailingAnchor),
            outputScroll.bottomAnchor.constraint(equalTo: bottom.bottomAnchor),
            resultsTable.topAnchor.constraint(equalTo: outputBand.bottomAnchor),
            resultsTable.leadingAnchor.constraint(equalTo: bottom.leadingAnchor),
            resultsTable.trailingAnchor.constraint(equalTo: bottom.trailingAnchor),
            resultsTable.bottomAnchor.constraint(equalTo: bottom.bottomAnchor),
        ])

        split.isVertical = false
        split.dividerStyle = .paneSplitter
        split.addArrangedSubview(editorScroll)
        split.addArrangedSubview(bottom)
        split.setHoldingPriority(.init(260), forSubviewAt: 0)
        split.setHoldingPriority(.init(250), forSubviewAt: 1)
        split.translatesAutoresizingMaskIntoConstraints = false
        editorScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 80).isActive = true
        bottom.heightAnchor.constraint(greaterThanOrEqualToConstant: 120).isActive = true

        let content = NSView()
        content.addSubview(toolbarBand)
        content.addSubview(split)
        window.contentView = content
        NSLayoutConstraint.activate([
            toolbarBand.topAnchor.constraint(equalTo: content.topAnchor),
            toolbarBand.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            toolbarBand.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            toolbarBand.heightAnchor.constraint(equalToConstant: 40),
            toolbar.leadingAnchor.constraint(equalTo: toolbarBand.leadingAnchor),
            toolbar.trailingAnchor.constraint(equalTo: toolbarBand.trailingAnchor),
            toolbar.centerYAnchor.constraint(equalTo: toolbarBand.centerYAnchor),
            split.topAnchor.constraint(equalTo: toolbarBand.bottomAnchor),
            split.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            split.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            split.bottomAnchor.constraint(equalTo: content.bottomAnchor),
        ])
        window.initialFirstResponder = editor
        print(String(localized: "Console sur \(favorite.name) › \(database)."), style: .note)
        print(String(localized: "⌘↩ exécute la commande sous le curseur (ou la sélection), ⇧⌘↩ tout le script, ⌥↑ ⌥↓ l’historique."), style: .note)
        print(String(localized: "find, findOne, aggregate, distinct, countDocuments, insertOne/Many, updateOne/Many, deleteOne/Many, createIndex, getIndexes, stats, db.runCommand({…}), show dbs, show collections, use <base>."), style: .note)
        if favorite.production {
            print(String(localized: "Production : chaque écriture demande le nom de la base."), style: .warning)
        }
    }

    override func showWindow(_ sender: Any?) {
        super.showWindow(sender)
        // Once laid out: the editor gets about a third of the height, the results the rest.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.split.setPosition(max(140, self.split.bounds.height * 0.34), ofDividerAt: 0)
        }
    }

    private func toolbarButton(_ symbol: String, _ title: String, _ tip: String, _ action: Selector) -> NSButton {
        let button = symbolButton(symbol, title: title, tip: tip, target: self, action: action)
        button.font = .systemFont(ofSize: 12.5, weight: .medium)
        return button
    }

    @objc private func outputTabChanged(_ sender: NSSegmentedControl) {
        showTab(sender.selectedSegment)
    }

    /// 0: the documents in a table; 1: the raw output.
    private func showTab(_ index: Int) {
        outputTabs.selectedSegment = index
        resultsTable.isHidden = index != 0
        outputScroll.isHidden = index != 0 ? false : true
    }

    /// Documents a command returned: in the table, the tab brought to the front.
    private func showDocuments(_ documents: [[String: Any]], fields: [String], summary: String) {
        resultSummary.textColor = .secondaryLabelColor
        resultsTable.rootTitle = String(localized: "Résultats")
        resultsTable.show(documents: documents, fields: fields.isEmpty ? columnKeys(in: documents) : fields)
        resultSummary.stringValue = summary
        showTab(0)
    }

    /// A count or a message: in the raw output, and in the bar.
    private func showMessage(_ summary: String) {
        resultSummary.stringValue = summary
        showTab(1)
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
        // A count, a write's outcome or an error: shown in the bar too, the raw output in front.
        if style == .result || style == .error {
            let line = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? text
            resultSummary.stringValue = String(line.prefix(160))
            resultSummary.textColor = style == .error ? .systemRed : .secondaryLabelColor
            showTab(1)
        }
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
                    let shown = countText(documents.count, one: String(localized: "document"), many: String(localized: "documents"))
                    let summary = limit == nil && documents.count >= Self.shownLimit
                        ? String(localized: "\(shown) affichés : .limit(n) pour en voir plus, ou « Ouvrir dans la table »") : shown
                    self.print(summary, style: .note)
                    self.showDocuments(documents, fields: fieldList(value), summary: "\(name) · \(summary)")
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
                        let summary = countText(documents.count, one: String(localized: "document"), many: String(localized: "documents"))
                        self.print(summary, style: .note)
                        self.showDocuments(documents, fields: fieldList(value), summary: "\(name) · aggregate · \(summary)")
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

    // A word is letters, digits, `_` and `$`: `db.coll.find` is three words, so a double-click on `find` selects
    // `find` and ⌥← ⌥→ stop at each dot and bracket.
    private static func isWordCharacter(_ unit: unichar) -> Bool {
        guard let scalar = Unicode.Scalar(unit) else { return false }
        return CharacterSet.alphanumerics.contains(scalar) || unit == 0x5F || unit == 0x24
    }

    override func selectionRange(forProposedRange proposedCharRange: NSRange, granularity: NSSelectionGranularity) -> NSRange {
        guard granularity == .selectByWord else {
            return super.selectionRange(forProposedRange: proposedCharRange, granularity: granularity)
        }
        let text = string as NSString
        guard text.length > 0 else { return proposedCharRange }
        var start = min(proposedCharRange.location, text.length - 1)
        var end = max(start, NSMaxRange(proposedCharRange))
        // On a word: grow it both ways. Elsewhere (a dot, a bracket, a space): that one character.
        if !Self.isWordCharacter(text.character(at: start)) {
            if start > 0, Self.isWordCharacter(text.character(at: start - 1)), proposedCharRange.length == 0 {
                start -= 1
            } else {
                return NSRange(location: start, length: 1)
            }
        }
        while start > 0, Self.isWordCharacter(text.character(at: start - 1)) { start -= 1 }
        while end < text.length, Self.isWordCharacter(text.character(at: end)) { end += 1 }
        return NSRange(location: start, length: end - start)
    }

    /// Where ⌥→ lands: past the next word; ⌥← : at the start of the previous one.
    private func wordBoundary(from location: Int, forward: Bool) -> Int {
        let text = string as NSString
        var index = location
        if forward {
            while index < text.length, !Self.isWordCharacter(text.character(at: index)) { index += 1 }
            while index < text.length, Self.isWordCharacter(text.character(at: index)) { index += 1 }
        } else {
            while index > 0, !Self.isWordCharacter(text.character(at: index - 1)) { index -= 1 }
            while index > 0, Self.isWordCharacter(text.character(at: index - 1)) { index -= 1 }
        }
        return index
    }

    private var anchor: Int?

    private func moveWord(forward: Bool, extending: Bool) {
        let range = selectedRange()
        if !extending {
            let from = forward ? NSMaxRange(range) : range.location
            let to = wordBoundary(from: range.length > 0 ? from : from, forward: forward)
            anchor = nil
            setSelectedRange(NSRange(location: to, length: 0))
            scrollRangeToVisible(NSRange(location: to, length: 0))
            return
        }
        // Extending: the anchor stays, the moving end goes by words.
        let fixed = anchor ?? (forward ? range.location : NSMaxRange(range))
        let moving = fixed == range.location ? NSMaxRange(range) : range.location
        let to = wordBoundary(from: moving, forward: forward)
        anchor = fixed
        setSelectedRange(NSRange(location: min(fixed, to), length: abs(to - fixed)))
        scrollRangeToVisible(NSRange(location: to, length: 0))
    }

    override func moveWordRight(_ sender: Any?) { moveWord(forward: true, extending: false) }
    override func moveWordLeft(_ sender: Any?) { moveWord(forward: false, extending: false) }
    override func moveWordForward(_ sender: Any?) { moveWord(forward: true, extending: false) }
    override func moveWordBackward(_ sender: Any?) { moveWord(forward: false, extending: false) }
    override func moveWordRightAndModifySelection(_ sender: Any?) { moveWord(forward: true, extending: true) }
    override func moveWordLeftAndModifySelection(_ sender: Any?) { moveWord(forward: false, extending: true) }
    override func moveWordForwardAndModifySelection(_ sender: Any?) { moveWord(forward: true, extending: true) }
    override func moveWordBackwardAndModifySelection(_ sender: Any?) { moveWord(forward: false, extending: true) }

    override func deleteWordBackward(_ sender: Any?) {
        let range = selectedRange()
        guard range.length == 0 else { return super.deleteWordBackward(sender) }
        let start = wordBoundary(from: range.location, forward: false)
        guard start < range.location else { return }
        insertText("", replacementRange: NSRange(location: start, length: range.location - start))
    }

    override func deleteWordForward(_ sender: Any?) {
        let range = selectedRange()
        guard range.length == 0 else { return super.deleteWordForward(sender) }
        let end = wordBoundary(from: range.location, forward: true)
        guard end > range.location else { return }
        insertText("", replacementRange: NSRange(location: range.location, length: end - range.location))
    }

    override func mouseDown(with event: NSEvent) {
        anchor = nil
        super.mouseDown(with: event)
    }
}

/// Line numbers beside the console's editor.
final class LineNumberRuler: NSRulerView {
    private weak var textView: NSTextView?

    init(textView: NSTextView) {
        self.textView = textView
        super.init(scrollView: textView.enclosingScrollView, orientation: .verticalRuler)
        clientView = textView
        ruleThickness = 40
        NotificationCenter.default.addObserver(self, selector: #selector(refresh), name: NSText.didChangeNotification, object: textView)
        NotificationCenter.default.addObserver(
            self, selector: #selector(refresh), name: NSView.boundsDidChangeNotification, object: textView.enclosingScrollView?.contentView
        )
    }

    @available(*, unavailable)
    required init(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    @objc private func refresh() {
        needsDisplay = true
    }

    override func drawHashMarksAndLabels(in rect: NSRect) {
        guard let textView, let layout = textView.layoutManager, let container = textView.textContainer else { return }
        NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? NSColor(white: 0.13, alpha: 1) : NSColor(white: 0.955, alpha: 1)
        }.setFill()
        bounds.fill()
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular), .foregroundColor: NSColor.tertiaryLabelColor,
        ]
        let text = textView.string as NSString
        let visible = textView.visibleRect
        let glyphs = layout.glyphRange(forBoundingRect: visible, in: container)
        let characters = layout.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
        var line = text.substring(to: characters.location).components(separatedBy: "\n").count
        var index = characters.location
        let inset = textView.textContainerInset.height
        func draw(_ number: Int, at y: CGFloat) {
            let label = "\(number)" as NSString
            let size = label.size(withAttributes: attributes)
            let point = convert(NSPoint(x: 0, y: y), from: textView)
            label.draw(at: NSPoint(x: ruleThickness - size.width - 8, y: point.y + 1), withAttributes: attributes)
        }
        while index < NSMaxRange(characters) {
            let lineRange = text.lineRange(for: NSRange(location: index, length: 0))
            let glyph = layout.glyphIndexForCharacter(at: lineRange.location)
            let fragment = layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
            draw(line, at: fragment.minY + inset)
            line += 1
            index = NSMaxRange(lineRange)
        }
        if text.length == 0 || text.hasSuffix("\n") {
            let fragment = layout.extraLineFragmentRect
            draw(line, at: (text.length == 0 ? 0 : fragment.minY) + inset)
        }
    }
}
