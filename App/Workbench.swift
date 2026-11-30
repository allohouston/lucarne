import AppKit

struct ResultTab {
    var title: String = String(localized: "Résultat")
    var connectionId: String?
    var database: String?
    var collection: String?
    var documents: [[String: Any]] = []
    /// The documents' field order, for the columns.
    var fields: [String] = []
    var filter = "{}"
    var projection = ""
    var sort = ""
    var limit = "50"
    var pipeline = ""
    var page = 1
    var tree = false
    /// Opened by a double-click in the sidebar: a single click on another collection never replaces it.
    var pinned = false
}

struct SavedQuery: Codable, Equatable {
    var kind: String
    var connection: String
    var database: String
    var collection: String
    var filter: String
    var projection: String
    var sort: String
    var limit: String
    var pipeline: String
    var name: String?

    enum CodingKeys: String, CodingKey {
        case kind, connection, database, collection, filter, projection, sort, limit, pipeline, name
    }

    init(
        kind: String,
        connection: String = "",
        database: String,
        collection: String,
        filter: String,
        projection: String,
        sort: String,
        limit: String,
        pipeline: String,
        name: String? = nil
    ) {
        self.kind = kind
        self.connection = connection
        self.database = database
        self.collection = collection
        self.filter = filter
        self.projection = projection
        self.sort = sort
        self.limit = limit
        self.pipeline = pipeline
        self.name = name
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        kind = try container.decode(String.self, forKey: .kind)
        connection = try container.decodeIfPresent(String.self, forKey: .connection) ?? ""
        database = try container.decode(String.self, forKey: .database)
        collection = try container.decode(String.self, forKey: .collection)
        filter = try container.decode(String.self, forKey: .filter)
        projection = try container.decode(String.self, forKey: .projection)
        sort = try container.decode(String.self, forKey: .sort)
        limit = try container.decode(String.self, forKey: .limit)
        pipeline = try container.decode(String.self, forKey: .pipeline)
        name = try container.decodeIfPresent(String.self, forKey: .name)
    }
}

final class QueryLog {
    private let url: URL
    private(set) var items: [SavedQuery] = []

    init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let directory = base.appendingPathComponent("Lucarne", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        url = directory.appendingPathComponent("queries.json")
        if let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode([SavedQuery].self, from: data) {
            items = decoded
        }
    }

    func remember(_ query: SavedQuery) {
        var entry = query
        entry.name = nil
        items.removeAll { $0 == entry }
        items.insert(entry, at: 0)
        persist()
    }

    func saveNamed(_ query: SavedQuery, name: String) {
        var entry = query
        entry.name = name
        items.removeAll {
            $0.name == name
                && $0.connection == entry.connection
                && $0.database == entry.database
                && $0.collection == entry.collection
        }
        items.removeAll { $0 == entry }
        items.insert(entry, at: 0)
        persist()
    }

    func scoped(connection: String, database: String, collection: String) -> [SavedQuery] {
        items.filter { query in
            (query.connection.isEmpty || query.connection == connection)
                && query.database == database
                && query.collection == collection
        }
    }

    private func persist() {
        if items.count > 100 { items = Array(items.prefix(100)) }
        guard let data = try? JSONEncoder().encode(items) else { return }
        try? data.write(to: url, options: .atomic)
    }
}

final class JsonSheetController: NSObject, NSTextViewDelegate {
    private var panel: NSPanel?
    private var textView: NSTextView?
    private var onCommit: ((String) -> Void)?
    private var accepts: ((String) -> String?)?
    private var errorLabel: NSTextField?
    private var coloring = false

    func show(
        on window: NSWindow,
        title: String,
        body: String,
        commitTitle: String?,
        windowed: Bool = false,
        accepts: ((String) -> String?)? = nil,
        onCommit: ((String) -> Void)?
    ) {
        self.onCommit = onCommit
        self.accepts = accepts
        let size = windowed ? NSSize(width: 760, height: 560) : NSSize(width: 640, height: 480)
        let view = NSTextView(frame: NSRect(x: 0, y: 0, width: size.width - 24, height: size.height - 60))
        view.font = jsonFont
        view.isRichText = true
        view.isEditable = commitTitle != nil
        view.isSelectable = true
        view.allowsUndo = true
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.isVerticallyResizable = true
        view.isHorizontallyResizable = false
        view.autoresizingMask = [.width]
        view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        view.textContainer?.widthTracksTextView = true
        view.textContainer?.containerSize = NSSize(width: size.width - 24, height: CGFloat.greatestFiniteMagnitude)
        view.delegate = self
        view.string = body
        textView = view
        highlightJSON(view)

        let scroll = NSScrollView(frame: NSRect(x: 12, y: 48, width: size.width - 24, height: size.height - 60))
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.autoresizingMask = [.width, .height]
        scroll.documentView = view

        let panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        panel.title = title
        panel.contentView?.addSubview(scroll)

        let cancel = NSButton(title: String(localized: "Annuler"), target: self, action: #selector(cancel(_:)))
        cancel.keyEquivalent = "\u{1b}"
        cancel.frame = NSRect(x: size.width - 100, y: 12, width: 88, height: 28)
        cancel.autoresizingMask = [.minXMargin]
        panel.contentView?.addSubview(cancel)
        let error = NSTextField(labelWithString: "")
        error.textColor = .systemRed
        error.font = .systemFont(ofSize: 12, weight: .regular)
        error.lineBreakMode = .byTruncatingTail
        error.frame = NSRect(x: 12, y: 16, width: max(120, size.width - 270), height: 18)
        error.autoresizingMask = [.width]
        panel.contentView?.addSubview(error)
        errorLabel = error
        if let commitTitle {
            let commit = NSButton(title: commitTitle, target: self, action: #selector(commit(_:)))
            commit.keyEquivalent = "\r"
            commit.keyEquivalentModifierMask = .command
            commit.frame = NSRect(x: size.width - 230, y: 12, width: 120, height: 28)
            commit.autoresizingMask = [.minXMargin]
            panel.contentView?.addSubview(commit)
        }
        self.panel = panel
        if windowed {
            panel.hidesOnDeactivate = false
            panel.center()
            panel.makeKeyAndOrderFront(nil)
            panel.makeFirstResponder(view)
        } else {
            window.beginSheet(panel, completionHandler: nil)
        }
    }

    func textDidChange(_ notification: Notification) {
        guard !coloring, let view = notification.object as? NSTextView else { return }
        coloring = true
        highlightJSON(view)
        coloring = false
        showIssue(accepts?(view.string))
    }

    @objc private func commit(_ sender: Any?) {
        let text = textView?.string ?? ""
        if let message = accepts?(text) {
            showIssue(message)
            return
        }
        let callback = onCommit
        close()
        callback?(text)
    }

    @objc private func cancel(_ sender: Any?) {
        close()
    }

    private func close() {
        guard let panel else { return }
        if let parent = panel.sheetParent {
            parent.endSheet(panel)
        } else {
            panel.close()
        }
        self.panel = nil
        errorLabel = nil
        onCommit = nil
        accepts = nil
    }

    private func showIssue(_ message: String?) {
        errorLabel?.stringValue = message ?? ""
        errorLabel?.isHidden = message == nil
    }
}

private let jsonFont = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)

private let jsonStringColor = NSColor(name: nil, dynamicProvider: { appearance in
    if appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua {
        return NSColor(srgbRed: 0.62, green: 0.72, blue: 0.60, alpha: 1)
    }
    return NSColor(srgbRed: 0.09, green: 0.34, blue: 0.20, alpha: 1)
})

private func highlightJSON(_ view: NSTextView) {
    guard let storage = view.textStorage else { return }
    let text = storage.string as NSString
    let full = NSRange(location: 0, length: text.length)
    storage.beginEditing()
    storage.setAttributes([
        .font: jsonFont,
        .foregroundColor: NSColor.labelColor,
    ], range: full)
    var index = 0
    while index < text.length {
        let scalar = character(text, index)
        if scalar == "\"" {
            let start = index
            index += 1
            while index < text.length {
                let current = character(text, index)
                index += 1
                if current == "\\" , index < text.length {
                    index += 1
                    continue
                }
                if current == "\"" { break }
            }
            var look = index
            while look < text.length, character(text, look).isWhitespace { look += 1 }
            let isKey = look < text.length && character(text, look) == ":"
            storage.addAttribute(
                .foregroundColor,
                value: isKey ? NSColor.systemBlue : jsonStringColor,
                range: NSRange(location: start, length: index - start)
            )
            continue
        }
        if scalar == "-" || scalar.isNumber {
            let start = index
            index += 1
            while index < text.length, "0123456789eE+-.".contains(character(text, index)) {
                index += 1
            }
            if scalar != "-" || index > start + 1 {
                storage.addAttribute(
                    .foregroundColor,
                    value: NSColor.systemPurple,
                    range: NSRange(location: start, length: index - start)
                )
            }
            continue
        }
        if let length = jsonWord(text, index) {
            storage.addAttribute(
                .foregroundColor,
                value: NSColor.systemOrange,
                range: NSRange(location: index, length: length)
            )
            index += length
            continue
        }
        if "{}[],:".contains(scalar) {
            storage.addAttribute(
                .foregroundColor,
                value: NSColor.secondaryLabelColor,
                range: NSRange(location: index, length: 1)
            )
        }
        index += 1
    }
    storage.endEditing()
}

private func character(_ text: NSString, _ index: Int) -> Character {
    guard let scalar = UnicodeScalar(text.character(at: index)) else { return " " }
    return Character(scalar)
}

private func jsonWord(_ text: NSString, _ index: Int) -> Int? {
    for word in ["true", "false", "null"] {
        let length = (word as NSString).length
        guard index + length <= text.length, text.substring(with: NSRange(location: index, length: length)) == word else { continue }
        let before = index > 0 ? character(text, index - 1) : " "
        let after = index + length < text.length ? character(text, index + length) : " "
        if before.isLetter || before.isNumber || after.isLetter || after.isNumber { continue }
        return length
    }
    return nil
}

let fieldDragType = NSPasteboard.PasteboardType("app.lucarne.field")

func fieldPasteboardItem(key: String, value: Any) -> NSPasteboardItem? {
    guard JSONSerialization.isValidJSONObject(["key": key, "value": value]),
          let data = try? JSONSerialization.data(withJSONObject: ["key": key, "value": value]) else { return nil }
    let item = NSPasteboardItem()
    item.setData(data, forType: fieldDragType)
    return item
}

func fieldDrag(from pasteboard: NSPasteboard) -> (key: String, value: Any)? {
    guard let data = pasteboard.data(forType: fieldDragType),
          let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let key = object["key"] as? String, !key.isEmpty else { return nil }
    return (key, object["value"] ?? NSNull())
}

func fieldDragImage(_ text: String) -> NSImage {
    let font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
    let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.labelColor]
    let width = min(320, max(96, (text as NSString).size(withAttributes: attributes).width + 16))
    let size = NSSize(width: width, height: 22)
    return NSImage(size: size, flipped: false) { _ in
        NSColor.windowBackgroundColor.setFill()
        NSBezierPath(roundedRect: NSRect(origin: .zero, size: size), xRadius: 4, yRadius: 4).fill()
        (text as NSString).draw(at: NSPoint(x: 8, y: 4), withAttributes: attributes)
        return true
    }
}

func compactJSON(_ value: Any) -> String {
    guard JSONSerialization.isValidJSONObject(value),
          let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]),
          let text = String(data: data, encoding: .utf8) else { return "{}" }
    return text
}

final class QueryBuilderView: NSView {
    var onChange: ((String) -> Void)?
    private let placeholder = NSTextField(labelWithString: String(localized: "Déposer un champ"))
    private let chips = NSStackView()
    private var matches: [(key: String, value: Any)] = []

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.borderWidth = 1
        layer?.borderColor = NSColor.separatorColor.cgColor
        layer?.cornerRadius = 6
        clipsToBounds = true
        registerForDraggedTypes([fieldDragType])
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: 34).isActive = true

        placeholder.font = .systemFont(ofSize: 12, weight: .regular)
        placeholder.textColor = .secondaryLabelColor
        placeholder.translatesAutoresizingMaskIntoConstraints = false

        chips.orientation = .horizontal
        chips.spacing = 6
        chips.alignment = .centerY
        chips.translatesAutoresizingMaskIntoConstraints = false

        addSubview(placeholder)
        addSubview(chips)
        NSLayoutConstraint.activate([
            placeholder.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            placeholder.centerYAnchor.constraint(equalTo: centerYAnchor),
            chips.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            chips.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -6),
            chips.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        reload()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func load(text: String) {
        guard let object = parseJSONObject(text), !object.isEmpty else {
            matches = []
            reload()
            return
        }
        matches = object.keys.sorted().map { ($0, object[$0] ?? NSNull()) }
        reload()
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard sender.draggingPasteboard.types?.contains(fieldDragType) == true else { return [] }
        layer?.borderColor = NSColor.controlAccentColor.cgColor
        return .copy
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        sender.draggingPasteboard.types?.contains(fieldDragType) == true ? .copy : []
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        layer?.borderColor = NSColor.separatorColor.cgColor
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        layer?.borderColor = NSColor.separatorColor.cgColor
        guard let drag = fieldDrag(from: sender.draggingPasteboard) else { return false }
        if let index = matches.firstIndex(where: { $0.key == drag.key }) {
            matches[index].value = drag.value
        } else {
            matches.append(drag)
        }
        emit()
        return true
    }

    private func emit() {
        var object: [String: Any] = [:]
        for match in matches {
            object[match.key] = match.value
        }
        reload()
        onChange?(matches.isEmpty ? "{}" : compactJSON(object))
    }

    @objc private func removeChip(_ sender: NSButton) {
        let key = sender.identifier?.rawValue ?? ""
        matches.removeAll { $0.key == key }
        emit()
    }

    private func reload() {
        chips.arrangedSubviews.forEach {
            chips.removeArrangedSubview($0)
            $0.removeFromSuperview()
        }
        placeholder.isHidden = !matches.isEmpty
        for match in matches {
            let label = NSTextField(labelWithString: "\(match.key) = \(cellText(match.value, truncate: true))")
            label.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
            label.lineBreakMode = .byTruncatingTail
            label.preferredMaxLayoutWidth = 220
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            let remove = NSButton(title: "×", target: self, action: #selector(removeChip(_:)))
            remove.identifier = NSUserInterfaceItemIdentifier(match.key)
            remove.isBordered = false
            remove.font = .systemFont(ofSize: 12, weight: .medium)
            remove.setAccessibilityLabel(String(localized: "Retirer le filtre \(match.key)"))
            let chip = NSStackView(views: [label, remove])
            chip.orientation = .horizontal
            chip.spacing = 2
            chip.edgeInsets = NSEdgeInsets(top: 1, left: 8, bottom: 1, right: 2)
            chip.wantsLayer = true
            chip.layer?.backgroundColor = NSColor.quaternaryLabelColor.withAlphaComponent(0.35).cgColor
            chip.layer?.cornerRadius = 8
            chips.addArrangedSubview(chip)
        }
    }
}

func pagerButton(_ title: String) -> NSButton {
    let button = NSButton(title: title, target: nil, action: nil)
    button.bezelStyle = .rounded
    button.font = .systemFont(ofSize: 12, weight: .regular)
    button.translatesAutoresizingMaskIntoConstraints = false
    button.setContentHuggingPriority(.required, for: .horizontal)
    return button
}

/// A flat button with an SF Symbol, bordered only under the mouse, as in the toolbars of Xcode or Finder.
/// Without a title it shows the symbol alone and the tip names it.
func symbolButton(_ symbol: String, title: String? = nil, tip: String, target: AnyObject? = nil, action: Selector? = nil) -> NSButton {
    let image = NSImage(systemSymbolName: symbol, accessibilityDescription: tip) ?? NSImage()
    let button = title.map { NSButton(title: $0, image: image, target: target, action: action) }
        ?? NSButton(image: image, target: target, action: action)
    button.bezelStyle = .accessoryBarAction
    button.showsBorderOnlyWhileMouseInside = true
    button.imagePosition = title == nil ? .imageOnly : .imageLeading
    button.symbolConfiguration = .init(pointSize: 12, weight: .medium)
    button.font = .systemFont(ofSize: 12, weight: .regular)
    button.toolTip = tip
    button.setAccessibilityLabel(tip)
    button.translatesAutoresizingMaskIntoConstraints = false
    button.setContentHuggingPriority(.required, for: .horizontal)
    button.setContentCompressionResistancePriority(.required, for: .horizontal)
    return button
}

/// The label in front of a query field: small, quiet, right-aligned in a fixed column.
func formLabel(_ text: String, width: CGFloat = 72) -> NSTextField {
    let label = NSTextField(labelWithString: text)
    label.font = .systemFont(ofSize: 11, weight: .medium)
    label.textColor = .secondaryLabelColor
    label.alignment = .right
    label.translatesAutoresizingMaskIntoConstraints = false
    label.widthAnchor.constraint(equalToConstant: width).isActive = true
    label.setContentHuggingPriority(.required, for: .horizontal)
    return label
}

/// A thin vertical rule between groups of toolbar buttons.
func toolbarDivider() -> NSView {
    let box = NSBox()
    box.boxType = .separator
    box.translatesAutoresizingMaskIntoConstraints = false
    box.heightAnchor.constraint(equalToConstant: 16).isActive = true
    return box
}

/// The band behind the results toolbar: a shade off the window, with hairlines above and below.
final class ToolbarBand: NSView {
    override func draw(_ dirtyRect: NSRect) {
        NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                ? NSColor(white: 1, alpha: 0.04) : NSColor(white: 0, alpha: 0.035)
        }.setFill()
        bounds.fill()
        NSColor.separatorColor.setFill()
        NSRect(x: 0, y: 0, width: bounds.width, height: 1).fill()
        NSRect(x: 0, y: bounds.height - 1, width: bounds.width, height: 1).fill()
    }
}

func queryField(_ placeholder: String) -> NSTextField {
    let field = NSTextField()
    field.placeholderString = placeholder
    field.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
    field.translatesAutoresizingMaskIntoConstraints = false
    return field
}

func prettyJSON(_ value: Any) -> String {
    if value is String || value is NSNumber || value is NSNull {
        return cellText(value, truncate: false)
    }
    guard JSONSerialization.isValidJSONObject(value),
          let data = try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys]),
          let text = String(data: data, encoding: .utf8) else { return "" }
    return text
}

func parseJSONObject(_ text: String) -> [String: Any]? {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty { return [:] }
    guard let data = trimmed.data(using: .utf8) else { return nil }
    return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
}

func jsonObjectError(_ text: String) -> String? {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty { return String(localized: "JSON vide.") }
    guard let data = trimmed.data(using: .utf8) else { return String(localized: "JSON illisible.") }
    do {
        let value = try JSONSerialization.jsonObject(with: data)
        if value is [String: Any] { return nil }
        return String(localized: "Le JSON doit être un objet {…}.")
    } catch {
        return String(localized: "JSON invalide.")
    }
}

func parseJSONValue(_ text: String) -> Any? {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let data = trimmed.data(using: .utf8) else { return nil }
    return try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
}
