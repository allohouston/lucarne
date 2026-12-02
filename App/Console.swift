import AppKit
import Engine

// MARK: - Parsing

struct ConsoleError: Error {
    let message: String
}

enum ConsoleParser {
    /// The statements of a text with where each sits: split at `;`, and at line ends outside brackets unless the
    /// statement plainly goes on (the next line starts with `.`, or the line ends with `=`, `,`, `.`, `&&`, `||`,
    /// `?` or `:`). Strings (`'` `"` `` ` ``, with their escapes), `//` and `/* */` comments and regular expressions
    /// (`/…/flags`) are read as such: a `;`, a bracket or an apostrophe inside them splits nothing. A statement's
    /// range runs from its first character of code to its last, comments around it left out; a piece made only of
    /// comments is no statement.
    static func statements(in text: String) -> [(range: NSRange, text: String)] {
        let characters = Array(text.utf16)
        let count = characters.count
        var result: [(NSRange, String)] = []
        enum State { case code, quote(UInt16), lineComment, blockComment, regex(inClass: Bool) }
        var state = State.code
        var depth = 0
        var escaped = false
        /// The first and past-the-last characters of code of the statement being read.
        var codeStart: Int?
        var codeEnd = 0
        /// The last character of code (not a space, not a comment) and the word it ends, to tell a regex from a division.
        var lastCode: UInt16?
        var lastWord = ""
        func isSpace(_ c: UInt16) -> Bool { c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D }
        func isWordCharacter(_ c: UInt16) -> Bool {
            (0x30...0x39).contains(c) || (0x41...0x5A).contains(c) || (0x61...0x7A).contains(c) || c == 0x5F || c == 0x24
        }
        func code(_ index: Int) {
            if codeStart == nil { codeStart = index }
            codeEnd = index + 1
        }
        func flush() {
            if let start = codeStart {
                let range = NSRange(location: start, length: codeEnd - start)
                result.append((range, (text as NSString).substring(with: range)))
            }
            codeStart = nil
            lastCode = nil
            lastWord = ""
        }
        /// After these, a `/` starts a regular expression; after a value (a name, a number, `)` or `]`), it divides.
        func regexMayStart() -> Bool {
            guard let last = lastCode else { return true }
            if isWordCharacter(last) { return ["return", "typeof", "case", "do", "else", "in", "of", "void", "yield", "delete", "throw", "new"].contains(lastWord) }
            return !(last == 0x29 || last == 0x5D)   // ) ]
        }
        var index = 0
        while index < count {
            let c = characters[index]
            let next = index + 1 < count ? characters[index + 1] : 0
            switch state {
            case .quote(let open):
                code(index)
                if escaped {
                    escaped = false
                } else if c == 0x5C {
                    escaped = true
                } else if c == open {
                    state = .code
                    lastCode = c
                    lastWord = ""
                } else if c == 0x0A, open != 0x60 {
                    // A quote left open ends with its line: it does not swallow the statements after it.
                    state = .code
                    codeEnd = index
                    continue   // the new line is read again, as code
                }
            case .lineComment:
                if c == 0x0A {
                    state = .code
                    continue
                }
            case .blockComment:
                if c == 0x2A, next == 0x2F {   // */
                    state = .code
                    index += 1
                }
            case .regex(let inClass):
                code(index)
                if escaped {
                    escaped = false
                } else if c == 0x5C {
                    escaped = true
                } else if c == 0x0A {
                    // No regular expression spans lines: it was a division after all.
                    state = .code
                    codeEnd = index
                    continue
                } else if inClass {
                    if c == 0x5D { state = .regex(inClass: false) }
                } else if c == 0x5B {
                    state = .regex(inClass: true)
                } else if c == 0x2F {
                    state = .code
                    lastCode = c
                    lastWord = ""
                }
            case .code:
                if c == 0x2F, next == 0x2F {                       // //
                    state = .lineComment
                    index += 1
                } else if c == 0x2F, next == 0x2A {                // /*
                    state = .blockComment
                    index += 1
                } else if c == 0x2F, regexMayStart() {             // /…/
                    code(index)
                    state = .regex(inClass: false)
                } else if c == 0x22 || c == 0x27 || c == 0x60 {   // " ' `
                    code(index)
                    state = .quote(c)
                } else if c == 0x3B, depth == 0 {                  // ;
                    flush()
                } else if c == 0x0A, depth == 0 {                  // new line
                    var ahead = index + 1
                    while ahead < count, isSpace(characters[ahead]) { ahead += 1 }
                    let chained = ahead < count && characters[ahead] == 0x2E                                  // `.` going on
                    let unfinished = lastCode.map { [0x3D, 0x2C, 0x2E, 0x26, 0x7C, 0x3F, 0x3A].contains($0) } ?? false   // = , . & | ? :
                    if !chained, !unfinished { flush() }
                } else if !isSpace(c) {
                    code(index)
                    switch c {
                    case 0x28, 0x5B, 0x7B: depth += 1                 // ( [ {
                    case 0x29, 0x5D, 0x7D: depth = max(0, depth - 1)   // ) ] }
                    default: break
                    }
                    if isWordCharacter(c) {
                        lastWord = lastCode.map(isWordCharacter) == true ? lastWord + String(UnicodeScalar(UInt8(c))) : String(UnicodeScalar(UInt8(c)))
                    } else {
                        lastWord = ""
                    }
                    lastCode = c
                }
            }
            index += 1
        }
        flush()
        return result
    }

    /// The statement ⌘↩ runs for a caret at `caret`: the one it is in (or just after), else the last one before it,
    /// else the first.
    static func statement(at caret: Int, in statements: [(range: NSRange, text: String)]) -> (range: NSRange, text: String)? {
        if let inside = statements.first(where: { $0.range.location <= caret && caret <= NSMaxRange($0.range) }) { return inside }
        return statements.last { $0.range.location <= caret } ?? statements.first
    }
}

// MARK: - Window

/// A console on a database: mongosh's everyday commands, run through the app's engine, with its journal and its
/// production confirmations. ⌘↩ runs the statement at the cursor (or the selection), ⇧⌘↩ all of them.
final class ConsoleController: NSWindowController, NSWindowDelegate {
    /// Opens a find of the console in the main window's table: database, collection and query.
    var onOpenInTable: ((String, String, MongoQuery) -> Void)?
    /// The same with the find's `.skip(n)`, which `MongoQuery` does not hold: used rather than `onOpenInTable`
    /// when set.
    var onOpenInTableSkipping: ((_ database: String, _ collection: String, _ query: MongoQuery, _ skip: Int) -> Void)?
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
    private lazy var stopButton: NSButton = {
        let button = symbolButton("stop.fill", title: String(localized: "Arrêter"), tip: String(localized: "Arrêter le script en cours (⌘. ou Échap)"), target: self, action: #selector(stopRun(_:)))
        button.contentTintColor = .systemRed
        button.keyEquivalent = "."
        button.keyEquivalentModifierMask = .command
        button.isHidden = true
        return button
    }()
    private var lastFind: (database: String, collection: String, query: MongoQuery, skip: Int)?
    private var queue: [String] = []
    private var running = false
    private var history: [String]
    private var historyIndex: Int?
    /// What the editor held when ⌥↑ began going through the history: back past the newest entry.
    private var historyDraft: String?
    private var productionGate: BulkProductionGate?
    private var shellIfMade: MongoShell?

    /// Before each connection had its own history: read when a connection has none yet.
    private static let legacyHistoryKey = "Lucarne.consoleHistory"
    private static let shownLimit = 50

    /// The history of this connection's consoles.
    private var historyKey: String { Self.legacyHistoryKey + "." + favorite.id }

    init(rpc: AppEngine, favorite: Favorite, database: String, initial: String? = nil) {
        self.rpc = rpc
        self.favorite = favorite
        self.database = database
        history = UserDefaults.standard.stringArray(forKey: Self.legacyHistoryKey + "." + favorite.id)
            ?? UserDefaults.standard.stringArray(forKey: Self.legacyHistoryKey) ?? []
        let window = EscapeWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 640),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.minSize = NSSize(width: 560, height: 360)
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
        // Escape stops a running script; otherwise it does what it does in the editor.
        window.onEscape = { [weak self] in
            guard let self, self.running else { return false }
            self.stopRun(nil)
            return true
        }
        build(initial: initial)
        updatePlace()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func windowWillClose(_ notification: Notification) {
        // A script still running stops with its window, and what was queued is dropped.
        queue.removeAll()
        shellIfMade?.cancel()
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
        let toolbar = NSStackView(views: [icon, placeLabel, toolbarDivider(), run, runAll, toolbarDivider(), openButton, clear, NSView(), stopButton, spinner])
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
        editor.highlight()
        editor.onRun = { [weak self] all in all ? self?.runAll(nil) : self?.runCurrent(nil) }
        editor.onHistory = { [weak self] step in self?.browseHistory(step) ?? false }
        editor.setAccessibilityLabel(String(localized: "Éditeur de commandes"))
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
        outputTabs.setAccessibilityLabel(String(localized: "Affichage du résultat"))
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
        output.setAccessibilityLabel(String(localized: "Sortie de la console"))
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
        print(String(localized: "Shell JavaScript à la mongosh : variables, fonctions, boucles, find(…).forEach(…), aggregate([…]).toArray(), print, printjson, ObjectId, ISODate, use <base>, show collections. Les variables restent d’une exécution à l’autre."), style: .note)
        if favorite.readOnly {
            print(String(localized: "Lecture seule : toute écriture est refusée."), style: .warning)
        } else if favorite.production {
            print(String(localized: "Production : à chaque exécution, la première écriture sur une base demande de taper son nom ; une écriture sur toute une collection le demande à chaque fois."), style: .warning)
        } else {
            print(String(localized: "updateMany et deleteMany sans filtre (ou avec $expr), $out et $merge demandent confirmation."), style: .note)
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

    /// The output, the summary and the documents of the table.
    @objc private func clearOutput(_ sender: Any?) {
        output.string = ""
        resultSummary.stringValue = ""
        resultSummary.textColor = .secondaryLabelColor
        resultsTable.show(documents: [], fields: [])
    }

    // MARK: Running

    @objc private func runCurrent(_ sender: Any?) {
        let range = editor.selectedRange()
        let text = editor.string
        if range.length > 0 {
            // The selection runs as one script: its variables and functions see each other.
            enqueue([(text as NSString).substring(with: range)])
            return
        }
        let statements = ConsoleParser.statements(in: text)
        // The statement under the cursor, or the last one before it.
        let current = ConsoleParser.statement(at: range.location, in: statements)
        enqueue(current.map { [$0.text] } ?? [])
    }

    @objc private func runAll(_ sender: Any?) {
        let script = editor.string.trimmingCharacters(in: .whitespacesAndNewlines)
        if !script.isEmpty { enqueue([script]) }
    }

    private func enqueue(_ statements: [String]) {
        guard !statements.isEmpty else { return }
        queue.append(contentsOf: statements)
        for statement in statements where history.last != statement {
            history.append(statement)
        }
        history = Array(history.suffix(200))
        UserDefaults.standard.set(history, forKey: historyKey)
        historyIndex = nil
        historyDraft = nil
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

    /// ⌥↑ on the first line, ⌥↓ on the last: the previous or next command of the history; past the newest, the
    /// text that was there before. False elsewhere: the keys move the caret as usual.
    private func browseHistory(_ step: Int) -> Bool {
        let text = editor.string as NSString
        let selection = editor.selectedRange()
        if step < 0 {
            guard text.range(of: "\n", range: NSRange(location: 0, length: selection.location)).location == NSNotFound else { return false }
        } else {
            let end = NSMaxRange(selection)
            guard text.range(of: "\n", range: NSRange(location: end, length: text.length - end)).location == NSNotFound else { return false }
        }
        guard !history.isEmpty else { return true }
        let replacement: String
        if let current = historyIndex {
            let index = current + step
            if index >= history.count {
                replacement = historyDraft ?? ""
                historyIndex = nil
                historyDraft = nil
            } else {
                historyIndex = max(0, index)
                replacement = history[max(0, index)]
            }
        } else {
            guard step < 0 else { return true }
            historyDraft = editor.string
            historyIndex = history.count - 1
            replacement = history[history.count - 1]
        }
        guard replacement != editor.string else { return true }
        // Through the text system: ⌘Z brings back what was replaced.
        editor.insertText(replacement, replacementRange: NSRange(location: 0, length: text.length))
        editor.setSelectedRange(NSRange(location: (editor.string as NSString).length, length: 0))
        editor.scrollRangeToVisible(editor.selectedRange())
        return true
    }

    @objc private func openInTable(_ sender: Any?) {
        guard let lastFind else { return }
        // The database the find ran on (`db.getSiblingDB("x")…`, `use x`), not the one the console is on now.
        if let onOpenInTableSkipping {
            onOpenInTableSkipping(lastFind.database, lastFind.collection, lastFind.query, lastFind.skip)
        } else {
            onOpenInTable?(lastFind.database, lastFind.collection, lastFind.query)
        }
    }

    private var shell: MongoShell {
        if let shellIfMade { return shellIfMade }
        let shell = makeShell()
        shellIfMade = shell
        return shell
    }

    private func makeShell() -> MongoShell {
        let shell = MongoShell(rpc: rpc, favorite: favorite, database: database)
        shell.onPrint = { [weak self] text, style in
            switch style {
            case .result: self?.print(text, style: .result)
            case .note: self?.print(text, style: .note)
            case .error: self?.print(text, style: .error)
            }
        }
        shell.onDocuments = { [weak self] documents, summary, find in
            guard let self else { return }
            self.print(summary, style: .note)
            self.showDocuments(documents, fields: columnKeys(in: documents), summary: summary)
            if let find, let parsed = try? MongoQueryText.parse(find.query) {
                self.lastFind = (find.database, find.collection, parsed, find.skip)
                self.openButton.isEnabled = true
            }
        }
        shell.onDatabaseChange = { [weak self] name in
            self?.database = name
            self?.updatePlace()
        }
        shell.onWrote = { [weak self] database, collection in self?.onWrote?(database, collection) }
        shell.confirm = { [weak self] request, answer in
            guard let self else { return answer(false) }
            self.confirm(request, then: answer)
        }
        return shell
    }

    private func execute(_ text: String, done: @escaping () -> Void) {
        stopButton.isHidden = false
        shell.run(text) { [weak self] in
            self?.stopButton.isHidden = true
            done()
        }
    }

    @objc private func stopRun(_ sender: Any?) {
        guard running else { return }
        shell.cancel()
        queue.removeAll()
        print(String(localized: "arrêt demandé"), style: .warning)
    }


    /// Asks before a write: with a name to type (the database's, or a dropped collection's), the button waits for it.
    private func confirm(_ request: MongoShell.ConfirmRequest, then: @escaping (Bool) -> Void) {
        guard let window else { return then(false) }
        let database = request.database
        let alert = NSAlert()
        alert.alertStyle = request.typedName != nil ? .critical : .warning
        alert.messageText = request.message
        if let name = request.typedName {
            alert.informativeText = request.typesCollection
                ? String(localized: "\(favorite.name) › \(database) › \(name). Tapez le nom de la collection pour confirmer.")
                : String(localized: "\(favorite.name) › \(database). Tapez le nom de la base pour confirmer.")
        } else {
            alert.informativeText = request.journaled
                ? String(localized: "\(favorite.name) › \(database). Les documents sont journalisés avant l’écriture.")
                : String(localized: "\(favorite.name) › \(database). Cette écriture n’est pas journalisée : elle ne pourra pas être annulée depuis l’historique.")
        }
        alert.addButton(withTitle: String(localized: "Exécuter"))
        alert.addButton(withTitle: String(localized: "Annuler"))
        var field: NSTextField?
        if let name = request.typedName {
            let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
            input.placeholderString = name
            alert.accessoryView = input
            alert.window.initialFirstResponder = input
            productionGate = BulkProductionGate(expected: name, confirmButton: alert.buttons[0])
            input.delegate = productionGate
            field = input
        }
        alert.beginSheetModal(for: window) { [weak self] response in
            self?.productionGate = nil
            then(response == .alertFirstButtonReturn && (request.typedName == nil || field?.stringValue == request.typedName))
        }
    }
}

/// The console's editor: ⌘↩ runs, ⇧⌘↩ runs all, ⌥↑ ⌥↓ go through the history.
final class ConsoleEditor: NSTextView {
    var onRun: ((Bool) -> Void)?
    /// ⌥↑ (-1) or ⌥↓ (1); true when the history took the keys.
    var onHistory: ((Int) -> Bool)?

    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if event.keyCode == 36 || event.keyCode == 76, flags.contains(.command) {
            onRun?(flags.contains(.shift))
            return
        }
        if flags.contains(.option), !flags.contains(.shift), event.keyCode == 126 || event.keyCode == 125,
           onHistory?(event.keyCode == 126 ? -1 : 1) == true {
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

    // MARK: Colors

    private static let rules: [(NSRegularExpression, NSColor)] = {
        func color(light: UInt32, dark: UInt32) -> NSColor {
            NSColor(name: nil) { appearance in
                let hex = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
                return NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
            }
        }
        let patterns: [(String, NSColor)] = [
            (#"\b(const|let|var|function|return|if|else|for|while|do|of|in|new|this|typeof|instanceof|break|continue|throw|try|catch|finally|switch|case|default|class|async|await)\b"#, color(light: 0xAD3DA4, dark: 0xFF7AB2)),
            (#"\b(db|ObjectId|ISODate|NumberLong|NumberInt|NumberDecimal|Long|Decimal128|print|printjson|use|show)\b"#, color(light: 0x3E6FB0, dark: 0x6BB8FF)),
            (#"\$[A-Za-z_]+"#, color(light: 0x7A4BC2, dark: 0xD0A8FF)),
            (#"\b(true|false|null|undefined)\b|\b-?\d+(\.\d+)?\b"#, color(light: 0x1C59C9, dark: 0xD9C97C)),
            (#""(?:[^"\\\n]|\\.)*"|'(?:[^'\\\n]|\\.)*'|`(?:[^`\\]|\\.)*`"#, color(light: 0xC41A16, dark: 0xFC6A5D)),
            (#"//[^\n]*"#, color(light: 0x707F8C, dark: 0x7F8C98)),
        ]
        return patterns.compactMap { pattern, color in (try? NSRegularExpression(pattern: pattern)).map { ($0, color) } }
    }()

    override func didChangeText() {
        super.didChangeText()
        highlight()
    }

    /// Keywords, the shell's names, operators, numbers, strings and comments, as temporary colors (not in the undo).
    func highlight() {
        guard let layout = layoutManager else { return }
        let text = string
        let whole = NSRange(location: 0, length: (text as NSString).length)
        layout.removeTemporaryAttribute(.foregroundColor, forCharacterRange: whole)
        for (expression, color) in Self.rules {
            for match in expression.matches(in: text, range: whole) {
                layout.addTemporaryAttribute(.foregroundColor, value: color, forCharacterRange: match.range)
            }
        }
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
