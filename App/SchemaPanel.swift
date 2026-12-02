import AppKit

/// The fields of a collection, read on a random sample: how often each is there, its types, a few values.
final class SchemaPanelController: NSWindowController, NSTableViewDataSource, NSTableViewDelegate {
    private struct Field {
        var path: String
        var count: Int
        var types: [(name: String, count: Int)]
        var examples: [String]
    }

    private let rpc: AppEngine
    private let favorite: Favorite
    private let database: String
    private let collection: String
    private let table = NSTableView()
    private let summary = NSTextField(labelWithString: "")
    private let sizePopup = NSPopUpButton()
    private let refreshButton = NSButton(title: String(localized: "Analyser"), target: nil, action: nil)
    private let spinner = NSProgressIndicator()
    private var fields: [Field] = []
    private var sampled = 0
    private var token = 0
    private static let sizes = [100, 1_000, 10_000]
    private static let frameName = "Lucarne.SchemaPanel"
    private var closeObserver: NSObjectProtocol?

    deinit {
        if let closeObserver { NotificationCenter.default.removeObserver(closeObserver) }
    }

    init(rpc: AppEngine, favorite: Favorite, database: String, collection: String) {
        self.rpc = rpc
        self.favorite = favorite
        self.database = database
        self.collection = collection
        let window = EscapeWindow(
            contentRect: NSRect(x: 0, y: 0, width: 860, height: 520),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = String(localized: "Schéma · \(database).\(collection)")
        window.minSize = NSSize(width: 600, height: 300)
        window.isReleasedWhenClosed = false
        // Where it was last left; centred the first time.
        if !window.setFrameUsingName(Self.frameName) { window.center() }
        window.setFrameAutosaveName(Self.frameName)
        super.init(window: window)
        // The next panel (another collection) takes the name over: this one lets it go once closed.
        closeObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: window, queue: .main
        ) { [weak window] _ in
            window?.setFrameAutosaveName("")
        }
        window.onEscape = { [weak window] in
            window?.close()
            return true
        }

        for (id, title, width) in [
            ("path", String(localized: "Champ"), 240.0), ("presence", String(localized: "Présence"), 150.0),
            ("types", String(localized: "Types"), 220.0), ("examples", String(localized: "Exemples"), 260.0),
        ] {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            column.title = title
            column.width = width
            column.minWidth = 80
            table.addTableColumn(column)
        }
        table.dataSource = self
        table.delegate = self
        table.usesAlternatingRowBackgroundColors = true
        table.rowHeight = 22
        table.style = .fullWidth
        table.setAccessibilityLabel(String(localized: "Champs de la collection"))
        let menu = NSMenu()
        menu.addItem(withTitle: String(localized: "Copier le chemin"), action: #selector(copyPath(_:)), keyEquivalent: "").target = self
        table.menu = menu
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.documentView = table

        summary.textColor = .secondaryLabelColor
        summary.lineBreakMode = .byTruncatingTail
        summary.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        sizePopup.addItems(withTitles: Self.sizes.map { String(localized: "\(grouped($0)) documents") })
        sizePopup.selectItem(at: 1)
        sizePopup.setAccessibilityLabel(String(localized: "Taille de l’échantillon"))
        // Another size: the analysis runs again on it.
        sizePopup.target = self
        sizePopup.action = #selector(refresh(_:))
        refreshButton.keyEquivalent = "\r"
        refreshButton.target = self
        refreshButton.action = #selector(refresh(_:))
        refreshButton.bezelStyle = .rounded
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        let sample = NSTextField(labelWithString: String(localized: "Échantillon :"))
        let bottom = NSStackView(views: [summary, spinner, sample, sizePopup, refreshButton])
        bottom.orientation = .horizontal
        bottom.spacing = 8

        let content = NSStackView(views: [scroll, bottom])
        content.orientation = .vertical
        content.spacing = 10
        content.edgeInsets = NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        content.translatesAutoresizingMaskIntoConstraints = false
        let contentView = NSView()
        window.contentView = contentView
        contentView.addSubview(content)
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: contentView.topAnchor),
            content.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
            content.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            scroll.widthAnchor.constraint(equalTo: content.widthAnchor, constant: -24),
            bottom.widthAnchor.constraint(equalTo: content.widthAnchor, constant: -24),
        ])
        analyze()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    @objc private func refresh(_ sender: Any?) {
        analyze()
    }

    private func analyze() {
        token += 1
        let token = token
        let size = Self.sizes[max(0, sizePopup.indexOfSelectedItem)]
        spinner.startAnimation(nil)
        refreshButton.isEnabled = false
        summary.stringValue = String(localized: "lecture de l’échantillon…")
        summary.textColor = .secondaryLabelColor
        summary.toolTip = nil
        let params: [String: Any] = ["connection": favorite.id, "database": database, "collection": collection, "size": size]
        rpc.request(method: "schema.analyze", params: params) { [weak self] result in
            DispatchQueue.main.async {
                guard let self, self.token == token else { return }
                self.spinner.stopAnimation(nil)
                self.refreshButton.isEnabled = true
                switch result {
                case .success(let value):
                    self.show(value as? [String: Any] ?? [:])
                case .failure(let error):
                    // The line cuts a long error: the tooltip has it whole.
                    self.summary.stringValue = error.localizedDescription
                    self.summary.toolTip = error.localizedDescription
                    self.summary.textColor = .systemRed
                }
            }
        }
    }

    private func show(_ value: [String: Any]) {
        sampled = intValue(value["sampled"]) ?? 0
        let total = intValue(value["total"]) ?? sampled
        fields = (value["fields"] as? [[String: Any]] ?? []).map { raw in
            let types = (raw["types"] as? [String: Any] ?? [:])
                .map { (name: $0.key, count: intValue($0.value) ?? 0) }
                .sorted { $0.count != $1.count ? $0.count > $1.count : $0.name < $1.name }
            return Field(
                path: raw["path"] as? String ?? "", count: intValue(raw["count"]) ?? 0, types: types,
                examples: (raw["examples"] as? [Any])?.compactMap { $0 as? String } ?? []
            )
        }
        table.reloadData()
        let fieldCount = countText(fields.count, one: String(localized: "champ"), many: String(localized: "champs"))
        if sampled >= total {
            let read = countText(sampled, one: String(localized: "document lu"), many: String(localized: "documents lus"))
            summary.stringValue = String(localized: "\(fieldCount) · \(read), toute la collection")
        } else {
            summary.stringValue = String(localized: "\(fieldCount) · \(grouped(sampled)) documents tirés au hasard sur \(grouped(total))")
        }
        summary.textColor = .secondaryLabelColor
    }

    private func percent(_ count: Int) -> String {
        guard sampled > 0 else { return "" }
        let value = Double(count) / Double(sampled) * 100
        if count == sampled { return "100 %" }
        if value < 1 { return "< 1 %" }
        return "\(Int(value.rounded(.down))) %"
    }

    @objc private func copyPath(_ sender: Any?) {
        let row = table.clickedRow >= 0 ? table.clickedRow : table.selectedRow
        guard fields.indices.contains(row) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(fields[row].path, forType: .string)
    }

    // MARK: - Table

    func numberOfRows(in tableView: NSTableView) -> Int {
        fields.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let identifier = tableColumn?.identifier, fields.indices.contains(row) else { return nil }
        let field = fields[row]
        if identifier.rawValue == "presence" {
            return presenceView(field, in: tableView)
        }
        let text = tableView.makeView(withIdentifier: identifier, owner: self) as? NSTextField ?? {
            let text = NSTextField(labelWithString: "")
            text.identifier = identifier
            text.lineBreakMode = .byTruncatingTail
            return text
        }()
        text.textColor = .labelColor
        switch identifier.rawValue {
        case "path":
            // Indented by depth, the last segment in full: `address` then `  city`.
            let depth = field.path.split(separator: ".").count - 1
            text.stringValue = String(repeating: "    ", count: depth) + (field.path.split(separator: ".").last.map(String.init) ?? field.path)
            text.font = .systemFont(ofSize: 12, weight: depth == 0 ? .medium : .regular)
            text.toolTip = field.path
        case "types":
            text.stringValue = field.types.map { field.types.count == 1 ? $0.name : "\($0.name) \(percent($0.count))" }.joined(separator: " · ")
            text.font = .systemFont(ofSize: 12)
            // Several types in one field is often a bug worth seeing.
            let mixed = field.types.filter { $0.name != "null" }.count > 1
            text.textColor = mixed ? .systemOrange : .labelColor
            text.toolTip = mixed ? String(localized: "Plusieurs types pour ce champ") : nil
        default:
            text.stringValue = field.examples.joined(separator: " · ")
            text.font = .systemFont(ofSize: 12)
            text.textColor = .secondaryLabelColor
            text.toolTip = field.examples.joined(separator: "\n")
        }
        return text
    }

    /// A bar and the share of documents that have the field.
    private func presenceView(_ field: Field, in tableView: NSTableView) -> NSView {
        let identifier = NSUserInterfaceItemIdentifier("presence")
        let view = tableView.makeView(withIdentifier: identifier, owner: self) as? PresenceCell ?? PresenceCell()
        view.identifier = identifier
        view.show(fraction: sampled > 0 ? Double(field.count) / Double(sampled) : 0, text: percent(field.count))
        view.toolTip = String(localized: "\(grouped(field.count)) documents sur \(grouped(sampled))")
        return view
    }
}

private final class PresenceCell: NSView {
    private let bar = NSLevelIndicator()
    private let label = NSTextField(labelWithString: "")

    init() {
        super.init(frame: .zero)
        bar.levelIndicatorStyle = .continuousCapacity
        bar.minValue = 0
        bar.maxValue = 1
        bar.fillColor = .controlAccentColor
        bar.translatesAutoresizingMaskIntoConstraints = false
        label.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
        label.alignment = .right
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(bar)
        addSubview(label)
        NSLayoutConstraint.activate([
            bar.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            bar.centerYAnchor.constraint(equalTo: centerYAnchor),
            bar.heightAnchor.constraint(equalToConstant: 8),
            label.leadingAnchor.constraint(equalTo: bar.trailingAnchor, constant: 6),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            label.widthAnchor.constraint(equalToConstant: 44),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func show(fraction: Double, text: String) {
        bar.doubleValue = fraction
        bar.fillColor = fraction < 0.1 ? .systemOrange : .controlAccentColor
        label.stringValue = text
    }
}
