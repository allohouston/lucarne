import AppKit
import Engine

/// What « Copier la requête » writes; the last one chosen is remembered.
enum QueryCopyFormat: String, CaseIterable {
    /// The filter alone, indented.
    case filter
    /// `db.c.find(…).sort(…).limit(n)`, with the projection, sort and limit of the form.
    case mongosh
    case extendedJSON
    /// The filter on one line.
    case compact

    var title: String {
        switch self {
        case .filter: return String(localized: "Filtre seul")
        case .mongosh: return String(localized: "Commande mongosh")
        case .extendedJSON: return String(localized: "Extended JSON")
        case .compact: return String(localized: "Ligne compacte")
        }
    }

    private static let key = "Lucarne.queryCopyFormat"

    static var remembered: QueryCopyFormat {
        get { UserDefaults.standard.string(forKey: key).flatMap(QueryCopyFormat.init(rawValue:)) ?? .filter }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: key) }
    }
}

struct QueryFieldError: Error {
    let message: String
}

/// The four fields of the query form (filter, projection, sort, limit), read and written as one query.
final class QueryFields {
    let filter: NSTextField
    let projection: NSTextField
    let sort: NSTextField
    let limit: NSTextField
    /// A `db.c.find(…)` pasted in the filter field was spread over the four fields.
    var onSpread: (() -> Void)?
    /// The collection open in the window: a pasted chain on another one is spread all the same, and said so.
    var currentCollection: (() -> String?)?
    /// A message for the status line: « collection « c » ignorée ».
    var onNote: ((String) -> Void)?

    init(filter: NSTextField, projection: NSTextField, sort: NSTextField, limit: NSTextField) {
        self.filter = filter
        self.projection = projection
        self.sort = sort
        self.limit = limit
        NotificationCenter.default.addObserver(
            self, selector: #selector(filterTextChanged(_:)), name: NSControl.textDidChangeNotification, object: filter
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(filterEditingEnded(_:)), name: NSControl.textDidEndEditingNotification, object: filter
        )
    }

    /// The filter field read as the app runs it: shell syntax or JSON, a bare 24-hex id meaning `{ _id: ObjectId(…) }`,
    /// a bare Meteor id (17 characters, quoted or not) meaning `{ _id: "…" }`.
    func filterObject() throws -> MongoObject {
        try Self.filterObject(filter.stringValue)
    }

    /// `{ _id: "…" }` for a Meteor id typed or pasted alone in the filter, quoted or not; nil for anything else.
    static func meteorIdFilter(_ text: String) -> String? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let quoted = text.count == 19 && (text.first == "\"" || text.first == "'") && text.last == text.first
        let id = quoted ? String(text.dropFirst().dropLast()) : text
        return MeteorId.isValid(id) ? "{ _id: \"\(id)\" }" : nil
    }

    static func filterObject(_ text: String) throws -> MongoObject {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let isBareHex = text.count == 24 && text.allSatisfy(\.isHexDigit)
        let source = isBareHex ? "ObjectId(\"\(text)\")" : meteorIdFilter(text) ?? text
        let query = try read(source, label: String(localized: "filtre"))
        guard !query.hasOptions else { throw QueryFieldError(message: String(localized: "filtre invalide : un objet { … } attendu")) }
        return query.filter
    }

    /// The whole query of the form; projection and sort only when written, the limit only when a number.
    func query() throws -> MongoQuery {
        var query = MongoQuery(filter: try filterObject())
        query.projection = try Self.optionalObject(projection.stringValue, label: String(localized: "projection"))
        query.sort = try Self.optionalObject(sort.stringValue, label: String(localized: "tri"))
        query.limit = Int(limit.stringValue.trimmingCharacters(in: .whitespaces))
        return query
    }

    func copyText(_ format: QueryCopyFormat, collection: String) throws -> String {
        switch format {
        case .filter: return MongoQueryText.format(try filterObject(), style: .shell)
        case .compact: return MongoQueryText.format(try filterObject(), style: .shellCompact)
        case .extendedJSON: return MongoQueryText.format(try filterObject(), style: .extendedJSON)
        case .mongosh: return MongoQueryText.format(try query(), style: .mongosh(collection: collection))
        }
    }

    /// Puts the query on the clipboard in `format`; the status line to show, and whether it worked.
    func copy(_ format: QueryCopyFormat, collection: String?) -> (status: String, ok: Bool) {
        do {
            let text = try copyText(format, collection: collection ?? "collection")
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            return (String(localized: "copié · \(format.title)"), true)
        } catch let error as QueryFieldError {
            return (error.message, false)
        } catch {
            return (error.localizedDescription, false)
        }
    }

    /// Writes the parts of `query` in their fields: the projection and sort it lacks are emptied, the limit kept.
    func write(_ query: MongoQuery) {
        filter.stringValue = MongoQueryText.format(query.filter, style: .shellCompact)
        projection.stringValue = query.projection.map { MongoQueryText.format($0, style: .shellCompact) } ?? ""
        sort.stringValue = query.sort.map { MongoQueryText.format($0, style: .shellCompact) } ?? ""
        if let value = query.limit { limit.stringValue = String(value) }
    }

    /// A `db.x.find(…)` (or `find(…)`) pasted in the filter field goes to the filter, projection, sort and limit
    /// fields; typed, it goes there when the editing ends, never while it is typed. Anything else stays as written.
    @objc private func filterTextChanged(_ notification: Notification) {
        // A key typed (⌘V aside) is typing: a chain half typed could read, and be spread under the caret.
        if let event = NSApp.currentEvent, event.type == .keyDown, !event.modifierFlags.contains(.command) { return }
        spread()
    }

    @objc private func filterEditingEnded(_ notification: Notification) {
        spread()
    }

    private func spread() {
        let text = filter.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.hasPrefix("db.") || text.hasPrefix("find("), let query = try? MongoQueryText.parse(text) else { return }
        let named = Self.collection(inChain: text)
        write(query)
        // The field editor still holds the pasted text: put the caret at the end of the new one.
        if let editor = filter.currentEditor() {
            editor.string = filter.stringValue
            editor.selectedRange = NSRange(location: (filter.stringValue as NSString).length, length: 0)
        }
        onSpread?()
        if let named, let open = currentCollection?(), named != open {
            onNote?(String(localized: "collection « \(named) » ignorée"))
        }
    }

    /// The collection a chain names: `db.c.find`, `db["c"].find`, `db.getCollection("c").find`; nil for `find(…)`.
    static func collection(inChain text: String) -> String? {
        guard text.hasPrefix("db") else { return nil }
        var rest = Substring(text.dropFirst(2))
        func quoted(_ body: Substring) -> String? {
            guard let quote = body.first, quote == "\"" || quote == "'" else { return nil }
            let inner = body.dropFirst()
            guard let end = inner.firstIndex(of: quote) else { return nil }
            return String(inner[..<end])
        }
        if rest.hasPrefix(".getCollection(") {
            return quoted(rest.dropFirst(".getCollection(".count).drop { $0 == " " })
        }
        if rest.hasPrefix("[") {
            return quoted(rest.dropFirst().drop { $0 == " " })
        }
        guard rest.hasPrefix(".") else { return nil }
        rest = rest.dropFirst()
        let name = rest.prefix { $0 != "." && $0 != "(" && $0 != " " }
        return name.isEmpty || name == "find" ? nil : String(name)
    }

    private static func read(_ text: String, label: String) throws -> MongoQuery {
        do {
            return try MongoQueryText.parse(text)
        } catch MongoQueryText.Error.syntax(let message) {
            throw QueryFieldError(message: String(localized: "\(label) invalide : \(message)"))
        }
    }

    static func optionalObject(_ text: String, label: String) throws -> MongoObject? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return nil }
        let query = try read(trimmed, label: label)
        guard !query.hasOptions else { throw QueryFieldError(message: String(localized: "\(label) invalide : un objet { … } attendu")) }
        return query.filter
    }
}

/// « Copier la requête » (⇧⌘C) and its menu of formats. In the results table ⇧⌘C keeps copying the cell's value.
final class QueryCopyControl: NSStackView {
    var onCopy: ((QueryCopyFormat) -> Void)?
    private let button = KeyEquivalentButton()
    private let formats = NSPopUpButton(frame: .zero, pullsDown: true)

    /// `keyEquivalent`: ⇧⌘C; one control of the window has it.
    init(keyEquivalent: Bool = true) {
        super.init(frame: .zero)
        orientation = .horizontal
        spacing = 0
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.required, for: .horizontal)

        let tip = String(localized: "Copier la requête (⇧⌘C)")
        button.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: tip)
        button.imagePosition = .imageOnly
        button.bezelStyle = .accessoryBarAction
        button.showsBorderOnlyWhileMouseInside = true
        button.symbolConfiguration = .init(pointSize: 12, weight: .medium)
        button.toolTip = tip
        button.setAccessibilityLabel(tip)
        if keyEquivalent {
            button.keyEquivalent = "c"
            button.keyEquivalentModifierMask = [.command, .shift]
        } else {
            button.toolTip = String(localized: "Copier la requête")
        }
        button.target = self
        button.action = #selector(copyClicked(_:))

        formats.bezelStyle = .accessoryBarAction
        formats.showsBorderOnlyWhileMouseInside = true
        formats.toolTip = String(localized: "Format de copie")
        formats.setAccessibilityLabel(String(localized: "Format de copie"))
        (formats.cell as? NSPopUpButtonCell)?.arrowPosition = .noArrow
        formats.imagePosition = .imageOnly
        formats.widthAnchor.constraint(equalToConstant: 18).isActive = true
        fillMenu()

        addArrangedSubview(button)
        addArrangedSubview(formats)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// The same menu of formats, for the preview's Copy button.
    static func formatMenu(target: AnyObject, action: Selector) -> NSMenu {
        let menu = NSMenu()
        for format in QueryCopyFormat.allCases {
            let item = NSMenuItem(title: format.title, action: action, keyEquivalent: "")
            item.target = target
            item.representedObject = format.rawValue
            item.state = format == QueryCopyFormat.remembered ? .on : .off
            menu.addItem(item)
        }
        return menu
    }

    private func fillMenu() {
        let menu = Self.formatMenu(target: self, action: #selector(formatChosen(_:)))
        // A pull-down shows its first item as its title: a chevron.
        let title = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        title.image = NSImage(systemSymbolName: "chevron.down", accessibilityDescription: String(localized: "Format de copie"))?
            .withSymbolConfiguration(.init(pointSize: 8, weight: .semibold))
        menu.insertItem(title, at: 0)
        formats.menu = menu
    }

    @objc private func copyClicked(_ sender: Any?) {
        onCopy?(QueryCopyFormat.remembered)
    }

    @objc private func formatChosen(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let format = QueryCopyFormat(rawValue: raw) else { return }
        QueryCopyFormat.remembered = format
        fillMenu()
        onCopy?(format)
    }
}

/// Answers its key equivalent only outside the results table, whose ⇧⌘C copies a cell's value.
private final class KeyEquivalentButton: NSButton {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        var responder = window?.firstResponder as? NSView
        while let view = responder {
            if view is ResultsTable { return false }
            responder = view.superview
        }
        return super.performKeyEquivalent(with: event)
    }
}
