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
    /// The documents shown on a map instead of the table or the tree.
    var map = false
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

    /// The queries run on a collection of the same name in another database or connection: one per query text,
    /// the most recent first. They are offered on this collection too.
    func sameName(connection: String, database: String, collection: String) -> [SavedQuery] {
        var seen = Set<String>()
        return items.filter { query in
            guard query.collection == collection,
                  !((query.connection.isEmpty || query.connection == connection) && query.database == database) else { return false }
            let key = [query.kind, query.filter, query.projection, query.sort, query.pipeline, query.name ?? ""].joined(separator: "\u{1f}")
            return seen.insert(key).inserted
        }
    }

    private func persist() {
        // Kept on this Mac, across sessions: enough for every collection one works on.
        if items.count > 500 { items = Array(items.prefix(500)) }
        guard let data = try? JSONEncoder().encode(items) else { return }
        try? data.write(to: url, options: .atomic)
    }
}

/// The query a collection opens with, set by the user: filter, projection and sort, for example a sort on
/// `{createdAt: -1}`. One per collection of a connection, kept on this Mac.
struct DefaultQuery: Codable, Equatable {
    var filter: String
    var projection: String
    var sort: String

    /// `{}` and nothing else: the collection opens as it would without a default query.
    var isEmpty: Bool {
        let filter = filter.trimmingCharacters(in: .whitespacesAndNewlines)
        return (filter.isEmpty || filter == "{}")
            && projection.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && sort.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

final class DefaultQueries {
    private let url: URL
    private var items: [String: DefaultQuery] = [:]

    init(directory: URL? = nil) {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let folder = directory ?? base.appendingPathComponent("Lucarne", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        url = folder.appendingPathComponent("default-queries.json")
        if let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode([String: DefaultQuery].self, from: data) {
            items = decoded
        }
    }

    func query(connection: String, database: String, collection: String) -> DefaultQuery? {
        items[Self.key(connection, database, collection)]
    }

    /// `nil`, or an empty query, removes the default query of the collection.
    func set(_ query: DefaultQuery?, connection: String, database: String, collection: String) {
        let key = Self.key(connection, database, collection)
        if let query, !query.isEmpty { items[key] = query } else { items[key] = nil }
        guard let data = try? JSONEncoder().encode(items) else { return }
        try? data.write(to: url, options: .atomic)
    }

    private static func key(_ connection: String, _ database: String, _ collection: String) -> String {
        [connection, database, collection].joined(separator: "\u{1f}")
    }
}

/// Opens JSON editors, as sheets or as windows of their own. Each editor is a session with its own panel, text
/// and callbacks: several can be open at once, each writes its own text. A session is kept here while it shows.
final class JsonSheetController: NSObject {
    private var sessions: [JsonEditorSession] = []

    /// For `accepts`: the text must be a JSON object `{…}` (a new or duplicated document).
    static let objectValidator: (String) -> String? = { jsonObjectError($0) }
    /// For `accepts`: the text must be one JSON value (a field's value).
    static let valueValidator: (String) -> String? = { jsonValueError($0) }

    /// `accepts` returns why the text cannot be committed; the editor then stays open and says it.
    /// `context`: where the text goes; the editor then opens on its title and the connection › database ›
    /// collection path, under a band of the connection's color.
    func show(
        on window: NSWindow,
        title: String,
        body: String,
        commitTitle: String?,
        windowed: Bool = false,
        accepts: ((String) -> String?)? = nil,
        context: (favorite: Favorite, database: String, collection: String)? = nil,
        onCommit: ((String) -> Void)?
    ) {
        let session = JsonEditorSession(
            title: title, body: body, commitTitle: commitTitle, windowed: windowed, accepts: accepts, context: context, onCommit: onCommit
        )
        session.onClose = { [weak self, weak session] in
            self?.sessions.removeAll { $0 === session }
        }
        // A new window steps down from the last one still open instead of covering it.
        let previous = sessions.last { $0.windowed }?.panel
        sessions.append(session)
        session.present(on: window, after: previous)
    }
}

/// One JSON editor: its panel, its text, what it does when committed.
private final class JsonEditorSession: NSObject, NSTextViewDelegate, NSWindowDelegate {
    let panel: ReturnSheetPanel
    let windowed: Bool
    var onClose: (() -> Void)?
    private let textView: NSTextView
    private let errorLabel = NSTextField(labelWithString: "")
    private var onCommit: ((String) -> Void)?
    private var accepts: ((String) -> String?)?
    private var coloring = false
    private var closed = false

    init(
        title: String, body: String, commitTitle: String?, windowed: Bool, accepts: ((String) -> String?)?,
        context: (favorite: Favorite, database: String, collection: String)?, onCommit: ((String) -> Void)?
    ) {
        self.windowed = windowed
        self.onCommit = onCommit
        self.accepts = accepts
        // The header (title and path) takes its own room above the text.
        let extra: CGFloat = context == nil ? 0 : 72
        let size = windowed ? NSSize(width: 760, height: 560 + extra) : NSSize(width: 640, height: 480 + extra)
        let view = NSTextView(frame: NSRect(x: 0, y: 0, width: size.width - 24, height: size.height - 60))
        view.font = jsonFont
        // Plain text: ⌘C copies the JSON without its colors, ⌘V takes only the text, whatever its source.
        view.isRichText = false
        view.importsGraphics = false
        view.isEditable = commitTitle != nil
        view.isSelectable = true
        view.allowsUndo = true
        // None of the prose helpers: they would add spaces around a paste or rewrite quotes and dashes.
        view.smartInsertDeleteEnabled = false
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.isAutomaticTextReplacementEnabled = false
        view.isAutomaticSpellingCorrectionEnabled = false
        view.isContinuousSpellCheckingEnabled = false
        view.isAutomaticLinkDetectionEnabled = false
        view.isAutomaticDataDetectionEnabled = false
        // ⌘F opens the find bar over the text, ⌘G and ⇧⌘G go to the next and previous match.
        view.usesFindBar = true
        view.isIncrementalSearchingEnabled = true
        view.isVerticallyResizable = true
        view.isHorizontallyResizable = false
        view.autoresizingMask = [.width]
        view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        view.textContainer?.widthTracksTextView = true
        view.textContainer?.containerSize = NSSize(width: size.width - 24, height: CGFloat.greatestFiniteMagnitude)
        view.string = body
        textView = view
        panel = ReturnSheetPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        super.init()
        view.delegate = self
        highlightJSON(view)

        let scroll = NSScrollView(frame: NSRect(x: 12, y: 48, width: size.width - 24, height: size.height - 60))
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.documentView = view

        panel.title = title
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        if let content = panel.contentView {
            content.addSubview(scroll)
            scroll.translatesAutoresizingMaskIntoConstraints = false
            var top = content.topAnchor
            if let context {
                // As on the paste sheet: a band of the connection's color, the title, then where the text goes.
                let accent = favoriteColor(context.favorite.color)
                let band = NSView()
                band.wantsLayer = true
                band.layer?.backgroundColor = (accent ?? .clear).cgColor
                band.isHidden = accent == nil
                band.translatesAutoresizingMaskIntoConstraints = false
                let heading = NSTextField(labelWithString: title)
                heading.font = .systemFont(ofSize: 15, weight: .semibold)
                heading.textColor = .labelColor
                heading.lineBreakMode = .byTruncatingTail
                heading.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
                heading.setAccessibilityRole(.staticText)
                let path = connectionPathView(
                    context.favorite, database: context.database, collection: context.collection,
                    title: String(localized: "Destination")
                )
                let header = NSStackView(views: [heading, path])
                header.orientation = .vertical
                header.alignment = .leading
                header.spacing = 8
                header.translatesAutoresizingMaskIntoConstraints = false
                content.addSubview(band)
                content.addSubview(header)
                NSLayoutConstraint.activate([
                    band.topAnchor.constraint(equalTo: content.topAnchor),
                    band.leadingAnchor.constraint(equalTo: content.leadingAnchor),
                    band.trailingAnchor.constraint(equalTo: content.trailingAnchor),
                    band.heightAnchor.constraint(equalToConstant: 3),
                    header.topAnchor.constraint(equalTo: content.topAnchor, constant: 16),
                    header.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
                    header.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor, constant: -12),
                    path.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor, constant: -12),
                ])
                top = header.bottomAnchor
            }
            NSLayoutConstraint.activate([
                scroll.topAnchor.constraint(equalTo: top, constant: 12),
                scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
                scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
                scroll.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -48),
            ])
        }

        // Each button as wide as its title: « Appliquer et exécuter » must not be cut.
        func fit(_ button: NSButton, minimum: CGFloat) -> CGFloat {
            button.sizeToFit()
            return max(minimum, ceil(button.frame.width) + 8)
        }
        // As macOS lays them out: the action (default) at the right edge, Annuler on its left.
        let cancel = NSButton(title: String(localized: "Annuler"), target: self, action: #selector(cancel(_:)))
        if commitTitle == nil { cancel.title = String(localized: "Fermer") }
        let cancelWidth = fit(cancel, minimum: 88)
        var left = size.width - 12
        if let commitTitle {
            let commit = NSButton(title: commitTitle, target: self, action: #selector(commit(_:)))
            commit.keyEquivalent = "\r"
            commit.keyEquivalentModifierMask = .command
            commit.toolTip = "⌘↩"
            let commitWidth = fit(commit, minimum: 100)
            commit.frame = NSRect(x: left - commitWidth, y: 12, width: commitWidth, height: 28)
            commit.autoresizingMask = [.minXMargin]
            panel.contentView?.addSubview(commit)
            left = commit.frame.minX - 8
            cancel.frame = NSRect(x: left - cancelWidth, y: 12, width: cancelWidth, height: 28)
            cancel.autoresizingMask = [.minXMargin]
            panel.contentView?.addSubview(cancel)
            left = cancel.frame.minX
            // Editable: Return writes a new line, ⌘↩ commits, Escape cancels.
            panel.returnButton = commit
            panel.returnNeedsCommand = true
            panel.cancelButton = cancel
        } else {
            cancel.frame = NSRect(x: left - cancelWidth, y: 12, width: cancelWidth, height: 28)
            cancel.autoresizingMask = [.minXMargin]
            panel.contentView?.addSubview(cancel)
            left = cancel.frame.minX
            // Read only: Return and Escape close.
            panel.returnButton = cancel
            panel.cancelButton = cancel
        }
        errorLabel.textColor = .systemRed
        errorLabel.font = .systemFont(ofSize: 12, weight: .regular)
        errorLabel.lineBreakMode = .byTruncatingTail
        errorLabel.frame = NSRect(x: 12, y: 16, width: max(80, left - 20), height: 18)
        errorLabel.autoresizingMask = [.width]
        panel.contentView?.addSubview(errorLabel)
    }

    func present(on window: NSWindow, after previous: NSWindow?) {
        if windowed {
            panel.hidesOnDeactivate = false
            panel.center()
            if let previous {
                panel.setFrameTopLeftPoint(previous.cascadeTopLeft(from: NSPoint(x: previous.frame.minX, y: previous.frame.maxY)))
            }
            panel.makeKeyAndOrderFront(nil)
            panel.makeFirstResponder(textView)
        } else {
            panel.initialFirstResponder = textView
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
        let text = textView.string
        if let message = accepts?(text) {
            showIssue(message)
            NSSound.beep()
            return
        }
        let callback = onCommit
        close()
        callback?(text)
    }

    @objc private func cancel(_ sender: Any?) {
        close()
    }

    /// The close box of a windowed editor.
    func windowWillClose(_ notification: Notification) {
        finish()
    }

    private func close() {
        guard !closed else { return }
        // Closing hands the session back to the controller, which lets it go: kept alive until the end of this call.
        withExtendedLifetime(self) {
            if let parent = panel.sheetParent {
                parent.endSheet(panel)
                finish()
            } else {
                panel.close()
                finish()
            }
        }
    }

    private func finish() {
        guard !closed else { return }
        closed = true
        onCommit = nil
        accepts = nil
        let done = onClose
        onClose = nil
        done?()
    }

    private func showIssue(_ message: String?) {
        errorLabel.stringValue = message ?? ""
        errorLabel.isHidden = message == nil
    }
}

private let jsonFont = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)

let jsonStringColor = NSColor(name: nil, dynamicProvider: { appearance in
    if appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua {
        return NSColor(srgbRed: 0.62, green: 0.72, blue: 0.60, alpha: 1)
    }
    return NSColor(srgbRed: 0.09, green: 0.34, blue: 0.20, alpha: 1)
})

func highlightJSON(_ view: NSTextView) {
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

/// One value as compact JSON: an object or an array, and a lone string, number, boolean or null too
/// (`"Paris"` → `"\"Paris\""`, `3` → `3`). A value JSON cannot hold gives `{}` for a dictionary, `null` otherwise.
func compactJSON(_ value: Any) -> String {
    // Checked inside an array: `isValidJSONObject` refuses a lone fragment, and serialising an invalid value raises.
    guard JSONSerialization.isValidJSONObject([value]),
          let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .fragmentsAllowed, .withoutEscapingSlashes]),
          let text = String(data: data, encoding: .utf8) else { return value is [String: Any] ? "{}" : "null" }
    return text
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

/// The label in front of a query field: right-aligned in a fixed column, readable at a glance.
func formLabel(_ text: String, width: CGFloat = 78) -> NSTextField {
    let label = NSTextField(labelWithString: text)
    label.font = .systemFont(ofSize: 12.5, weight: .semibold)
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

/// The panel behind the query form: a soft tint that sets the question apart from its results.
final class QueryPanel: NSView {
    override func draw(_ dirtyRect: NSRect) {
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        (dark ? NSColor(white: 1, alpha: 0.03) : NSColor(srgbRed: 0.96, green: 0.97, blue: 0.985, alpha: 1)).setFill()
        bounds.fill()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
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
    field.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
    field.controlSize = .large
    // One line that scrolls sideways: a long query must not wrap inside the field.
    field.cell?.usesSingleLineMode = true
    field.cell?.isScrollable = true
    field.cell?.wraps = false
    field.lineBreakMode = .byClipping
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

/// Why the text is not one JSON value, nil when it is.
func jsonValueError(_ text: String) -> String? {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty { return String(localized: "JSON vide.") }
    return parseJSONValue(trimmed) == nil ? String(localized: "JSON invalide.") : nil
}

func parseJSONValue(_ text: String) -> Any? {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let data = trimmed.data(using: .utf8) else { return nil }
    return try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
}
