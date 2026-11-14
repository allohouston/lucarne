import AppKit
import Engine

/// What to export: the collection of the main window, with its current filter, projection and sort.
struct ExportRequest {
    var connection: String
    var database: String
    var collection: String
    var filter: [String: Any]
    var filterText: String
    var projection: OrderedObject?
    var sort: OrderedObject?
    /// The documents on screen, to offer their fields as CSV columns.
    var shown: [[String: Any]]
}

/// Export to a file chosen by the user: options, save panel, then a progress sheet that can cancel.
/// Documents are streamed by the engine and written as they come.
final class ExportController: NSObject {
    private let rpc: AppEngine
    private let request: ExportRequest
    private weak var parent: NSWindow?
    private var onFinish: ((String?, Bool) -> Void)?

    private let scopePopup = NSPopUpButton()
    private let formatPopup = NSPopUpButton()
    private var fieldBoxes: [NSButton] = []
    private let fieldsScroll = NSScrollView()

    private var progressWindow: NSWindow?
    private let progressBar = NSProgressIndicator()
    private let progressLabel = NSTextField(labelWithString: "")
    private var requestId: String?
    private var cancelled = false

    init(rpc: AppEngine, request: ExportRequest, parent: NSWindow) {
        self.rpc = rpc
        self.request = request
        self.parent = parent
    }

    /// `done` gets the message to show in the main window (nil when the user gave up before it started),
    /// and whether it is good news.
    func start(done: @escaping (String?, Bool) -> Void) {
        onFinish = done
        askOptions()
    }

    // MARK: - Options

    private func askOptions() {
        guard let parent else { return }
        let alert = NSAlert()
        alert.messageText = String(localized: "Exporter \(request.database).\(request.collection)")
        alert.informativeText = String(localized: "Les documents sont lus en flux et écrits au fur et à mesure dans le fichier choisi.")
        alert.addButton(withTitle: String(localized: "Choisir le fichier…"))
        alert.addButton(withTitle: String(localized: "Annuler"))

        let filtered = !request.filter.isEmpty
        scopePopup.addItems(withTitles: [String(localized: "Filtre courant : \(request.filterText)"), String(localized: "Toute la collection")])
        scopePopup.selectItem(at: filtered ? 0 : 1)
        scopePopup.item(at: 0)?.isEnabled = filtered
        scopePopup.autoenablesItems = false
        scopePopup.setAccessibilityLabel(String(localized: "Documents à exporter"))
        formatPopup.addItems(withTitles: [String(localized: "JSON (Extended JSON relaxed)"), String(localized: "JSON (Extended JSON canonique)"), "CSV"])
        formatPopup.target = self
        formatPopup.action = #selector(formatChanged(_:))
        formatPopup.setAccessibilityLabel(String(localized: "Format du fichier"))

        let fields = Self.fieldPaths(request.shown)
        let list = NSStackView()
        list.orientation = .vertical
        list.alignment = .leading
        list.spacing = 2
        fieldBoxes = fields.map { field in
            let box = NSButton(checkboxWithTitle: field, target: nil, action: nil)
            box.state = .on
            box.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
            list.addArrangedSubview(box)
            return box
        }
        if fields.isEmpty {
            list.addArrangedSubview(NSTextField(labelWithString: String(localized: "Aucun champ : affichez d’abord des documents.")))
        }
        let flipped = FlippedView()
        flipped.addSubview(list)
        list.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            list.topAnchor.constraint(equalTo: flipped.topAnchor, constant: 4),
            list.leadingAnchor.constraint(equalTo: flipped.leadingAnchor, constant: 4),
            list.trailingAnchor.constraint(lessThanOrEqualTo: flipped.trailingAnchor),
            flipped.bottomAnchor.constraint(equalTo: list.bottomAnchor, constant: 4),
            flipped.widthAnchor.constraint(equalToConstant: 380),
        ])
        fieldsScroll.documentView = flipped
        fieldsScroll.hasVerticalScroller = true
        fieldsScroll.borderType = .bezelBorder

        let width: CGFloat = 400
        let accessory = NSView(frame: NSRect(x: 0, y: 0, width: width, height: 230))
        let fieldsLabel = NSTextField(labelWithString: String(localized: "Colonnes CSV (sous-documents aplatis en a.b) :"))
        fieldsLabel.font = .systemFont(ofSize: 12)
        scopePopup.frame = NSRect(x: 0, y: 204, width: width, height: 26)
        formatPopup.frame = NSRect(x: 0, y: 172, width: width, height: 26)
        fieldsLabel.frame = NSRect(x: 0, y: 146, width: width, height: 18)
        fieldsScroll.frame = NSRect(x: 0, y: 0, width: width, height: 142)
        for view in [scopePopup, formatPopup, fieldsLabel, fieldsScroll] { accessory.addSubview(view) }
        alert.accessoryView = accessory
        formatChanged(nil)

        alert.beginSheetModal(for: parent) { [weak self] response in
            guard let self else { return }
            guard response == .alertFirstButtonReturn else { return self.finish(nil, ok: true) }
            DispatchQueue.main.async { self.chooseFile() }
        }
    }

    @objc private func formatChanged(_ sender: Any?) {
        let csv = formatPopup.indexOfSelectedItem == 2
        fieldBoxes.forEach { $0.isEnabled = csv }
        fieldsScroll.alphaValue = csv ? 1 : 0.5
    }

    private var csvFields: [String] {
        fieldBoxes.filter { $0.state == .on }.map(\.title)
    }

    /// Every path of the shown documents, subdocuments flattened; an array or an Extended JSON value is one column.
    static func fieldPaths(_ documents: [[String: Any]]) -> [String] {
        var seen = Set<String>()
        var paths: [String] = []
        func visit(_ object: [String: Any], prefix: String) {
            for key in object.keys.sorted(by: { ($0 == "_id" ? 0 : 1, $0) < ($1 == "_id" ? 0 : 1, $1) }) {
                let path = prefix.isEmpty ? key : "\(prefix).\(key)"
                if let child = object[key] as? [String: Any], !child.isEmpty, !child.keys.contains(where: { $0.hasPrefix("$") }) {
                    visit(child, prefix: path)
                } else if seen.insert(path).inserted {
                    paths.append(path)
                }
            }
        }
        documents.forEach { visit($0, prefix: "") }
        return paths
    }

    // MARK: - File

    private func chooseFile() {
        guard let parent else { return }
        let csv = formatPopup.indexOfSelectedItem == 2
        if csv, csvFields.isEmpty {
            onFinish?(String(localized: "export : aucune colonne choisie"), false)
            return
        }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(request.collection).\(csv ? "csv" : "json")"
        panel.allowedContentTypes = csv ? [.commaSeparatedText] : [.json]
        panel.canCreateDirectories = true
        panel.beginSheetModal(for: parent) { [weak self] response in
            guard let self else { return }
            guard response == .OK, let url = panel.url else { return self.finish(nil, ok: true) }
            DispatchQueue.main.async { self.count(then: url) }
        }
    }

    // MARK: - Run

    private var filter: [String: Any] {
        scopePopup.indexOfSelectedItem == 0 ? request.filter : [:]
    }

    /// The total, for the progress bar; the export goes on without it if the count fails.
    private func count(then url: URL) {
        showProgress()
        progressLabel.stringValue = String(localized: "comptage…")
        let params: [String: Any] = [
            "connection": request.connection, "database": request.database, "collection": request.collection, "filter": filter,
        ]
        rpc.request(method: "documents.count", params: params) { [weak self] result in
            DispatchQueue.main.async {
                guard let self, !self.cancelled else { return }
                self.run(to: url, total: (try? result.get()).flatMap { intValue(($0 as? [String: Any])?["count"]) })
            }
        }
    }

    private func run(to url: URL, total: Int?) {
        guard FileManager.default.createFile(atPath: url.path, contents: nil),
              let handle = try? FileHandle(forWritingTo: url) else {
            let name = url.lastPathComponent
            finish(String(localized: "export : impossible d’écrire \(name)"), ok: false)
            return
        }
        let requestId = UUID().uuidString
        self.requestId = requestId
        var params: [String: Any] = [
            "connection": request.connection, "database": request.database, "collection": request.collection,
            "filter": filter, "requestId": requestId,
        ]
        if let projection = request.projection { params["projection"] = projection }
        if let sort = request.sort { params["sort"] = sort }
        switch formatPopup.indexOfSelectedItem {
        case 2:
            params["format"] = "csv"
            params["fields"] = csvFields
        case 1:
            params["format"] = "json"
            params["canonical"] = true
        default:
            params["format"] = "json"
        }
        if let total {
            progressBar.isIndeterminate = false
            progressBar.maxValue = Double(max(total, 1))
        }
        progressLabel.stringValue = String(localized: "0 document")
        let started = Date()
        rpc.export(
            params: params,
            write: { try handle.write(contentsOf: $0) },
            onProgress: { [weak self] written in
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.progressBar.doubleValue = Double(written)
                    self.progressLabel.stringValue = total.map {
                        let done = written.formatted()
                        let all = $0.formatted()
                        return String(localized: "\(done) / \(all) documents")
                    } ?? countText(written, one: String(localized: "document"), many: String(localized: "documents"))
                }
            },
            completion: { [weak self] result in
                try? handle.close()
                DispatchQueue.main.async {
                    guard let self else { return }
                    switch result {
                    case .success(let value):
                        let exported = intValue((value as? [String: Any])?["exported"]) ?? 0
                        let seconds = Date().timeIntervalSince(started)
                        let counted = countText(exported, one: String(localized: "document exporté"), many: String(localized: "documents exportés"))
                        let name = url.lastPathComponent
                        let duration = String(format: "%.1f", seconds)
                        self.finish(
                            String(localized: "\(counted) dans \(name) · \(duration) s"),
                            ok: true
                        )
                    case .failure(let error):
                        // A partial file would pass for a complete export.
                        try? FileManager.default.removeItem(at: url)
                        let reason = error.localizedDescription
                        self.finish(self.cancelled ? String(localized: "export annulé") : String(localized: "export interrompu : \(reason)"), ok: self.cancelled)
                    }
                }
            }
        )
    }

    private func showProgress() {
        guard let parent else { return }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 380, height: 110), styleMask: [.titled], backing: .buffered, defer: false)
        let title = NSTextField(labelWithString: String(localized: "Export de \(request.database).\(request.collection)"))
        title.font = .systemFont(ofSize: 13, weight: .semibold)
        progressBar.isIndeterminate = true
        progressBar.style = .bar
        progressBar.startAnimation(nil)
        progressBar.setAccessibilityLabel(String(localized: "Progression de l’export"))
        progressLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        progressLabel.textColor = .secondaryLabelColor
        let cancel = NSButton(title: String(localized: "Annuler"), target: self, action: #selector(cancel(_:)))
        cancel.bezelStyle = .rounded
        cancel.keyEquivalent = "\u{1b}"
        let bottom = NSStackView(views: [progressLabel, NSView(), cancel])
        let stack = NSStackView(views: [title, progressBar, bottom])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.edgeInsets = NSEdgeInsets(top: 16, left: 16, bottom: 12, right: 16)
        stack.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView()
        content.addSubview(stack)
        window.contentView = content
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            progressBar.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -32),
            bottom.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -32),
        ])
        progressWindow = window
        parent.beginSheet(window)
    }

    @objc private func cancel(_ sender: Any?) {
        cancelled = true
        progressLabel.stringValue = String(localized: "annulation…")
        guard let requestId else {
            finish(String(localized: "export annulé"), ok: true)
            return
        }
        rpc.request(method: "queries.cancel", params: ["requestId": requestId]) { _ in }
    }

    private func finish(_ message: String?, ok: Bool) {
        if let progressWindow {
            parent?.endSheet(progressWindow)
            self.progressWindow = nil
        }
        let done = onFinish
        onFinish = nil
        done?(message, ok)
    }
}

private final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}
