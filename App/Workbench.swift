import AppKit

struct ResultTab {
    var title: String = "Résultat"
    var database: String?
    var collection: String?
    var documents: [[String: Any]] = []
    var filter = "{}"
    var projection = ""
    var sort = ""
    var limit = "50"
    var pipeline = ""
}

struct SavedQuery: Codable, Equatable {
    var kind: String
    var database: String
    var collection: String
    var filter: String
    var projection: String
    var sort: String
    var limit: String
    var pipeline: String
}

final class QueryLog {
    private let url: URL
    private(set) var items: [SavedQuery] = []

    init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let directory = base.appendingPathComponent("MongoExplorer", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        url = directory.appendingPathComponent("queries.json")
        if let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode([SavedQuery].self, from: data) {
            items = decoded
        }
    }

    func remember(_ query: SavedQuery) {
        items.removeAll { $0 == query }
        items.insert(query, at: 0)
        if items.count > 100 { items = Array(items.prefix(100)) }
        guard let data = try? JSONEncoder().encode(items) else { return }
        try? data.write(to: url, options: .atomic)
    }
}

final class JsonSheetController: NSObject {
    private var panel: NSPanel?
    private var textView: NSTextView?
    private var onCommit: ((String) -> Void)?

    func show(
        on window: NSWindow,
        title: String,
        body: String,
        commitTitle: String?,
        onCommit: ((String) -> Void)?
    ) {
        self.onCommit = onCommit
        let view = NSTextView()
        view.string = body
        view.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        view.isRichText = false
        view.isEditable = commitTitle != nil
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.autoresizingMask = [.width]
        textView = view

        let scroll = NSScrollView(frame: NSRect(x: 12, y: 48, width: 616, height: 420))
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.autoresizingMask = [.width, .height]
        scroll.documentView = view

        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        panel.title = title
        panel.contentView?.addSubview(scroll)

        let cancel = NSButton(title: "Annuler", target: self, action: #selector(cancel(_:)))
        cancel.keyEquivalent = "\u{1b}"
        cancel.frame = NSRect(x: 540, y: 12, width: 88, height: 28)
        cancel.autoresizingMask = [.minXMargin]
        panel.contentView?.addSubview(cancel)
        if let commitTitle {
            let commit = NSButton(title: commitTitle, target: self, action: #selector(commit(_:)))
            commit.frame = NSRect(x: 420, y: 12, width: 110, height: 28)
            commit.autoresizingMask = [.minXMargin]
            panel.contentView?.addSubview(commit)
            cancel.frame.origin.x = 540
        }
        self.panel = panel
        window.beginSheet(panel, completionHandler: nil)
    }

    @objc private func commit(_ sender: Any?) {
        let text = textView?.string ?? ""
        let callback = onCommit
        close()
        callback?(text)
    }

    @objc private func cancel(_ sender: Any?) {
        close()
    }

    private func close() {
        guard let panel else { return }
        panel.sheetParent?.endSheet(panel)
        self.panel = nil
        onCommit = nil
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

func parseJSONArray(_ text: String) -> [Any]? {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty { return [] }
    guard let data = trimmed.data(using: .utf8) else { return nil }
    return try? JSONSerialization.jsonObject(with: data) as? [Any]
}

func parseJSONValue(_ text: String) -> Any? {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let data = trimmed.data(using: .utf8) else { return nil }
    return try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
}

func winningIndex(_ value: Any) -> String? {
    guard let root = value as? [String: Any] else { return nil }
    let planner = (root["queryPlanner"] as? [String: Any]) ?? root
    if let plan = planner["winningPlan"] {
        return firstIndexName(plan)
    }
    return firstIndexName(root)
}

private func firstIndexName(_ value: Any) -> String? {
    if let object = value as? [String: Any] {
        if let name = object["indexName"] as? String { return name }
        for child in object.values {
            if let found = firstIndexName(child) { return found }
        }
    } else if let array = value as? [Any] {
        for child in array {
            if let found = firstIndexName(child) { return found }
        }
    }
    return nil
}
