import AppKit
import Engine

/// The indexes of one collection: list, create, hide or show, drop.
final class IndexPanelController: NSWindowController, NSTableViewDataSource, NSTableViewDelegate {
    /// Called after an index was created, hidden, shown or dropped.
    var onChange: (() -> Void)?

    private let rpc: AppEngine
    private let favorite: Favorite
    private let database: String
    private let collection: String
    private let table = NSTableView()
    private let status = NSTextField(labelWithString: "")
    private let createButton = NSButton(title: String(localized: "Créer…"), target: nil, action: nil)
    private let modifyButton = NSButton(title: String(localized: "Modifier…"), target: nil, action: nil)
    private let hideButton = NSButton(title: String(localized: "Masquer"), target: nil, action: nil)
    private var indexSheet: IndexSheetController?
    private let dropButton = NSButton(title: String(localized: "Supprimer…"), target: nil, action: nil)
    private var indexes: [[String: Any]] = []
    /// Bytes per index name, and use since the server started (`ops`, `since`), when the server gives them.
    private var sizes: [String: Double] = [:]
    private var usage: [String: [String: Any]] = [:]
    private var productionGate: BulkProductionGate?
    private var busy = false
    private var token = 0

    init(rpc: AppEngine, favorite: Favorite, database: String, collection: String) {
        self.rpc = rpc
        self.favorite = favorite
        self.database = database
        self.collection = collection
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 980, height: 380),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = String(localized: "Index · \(database).\(collection)")
        window.minSize = NSSize(width: 560, height: 260)
        window.isReleasedWhenClosed = false
        // Where it was last left; centred the first time rather than in the corner of the screen.
        if !window.setFrameUsingName(Self.frameName) { window.center() }
        window.setFrameAutosaveName(Self.frameName)
        super.init(window: window)

        for (id, title, width) in [
            ("name", String(localized: "Nom"), 180.0), ("keys", String(localized: "Clés"), 240.0), ("options", String(localized: "Options"), 180.0),
            ("size", String(localized: "Taille"), 90.0), ("usage", String(localized: "Utilisation"), 220.0),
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
        table.rowHeight = 24
        table.setAccessibilityLabel(String(localized: "Index de la collection"))
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.documentView = table

        for (button, action) in [
            (createButton, #selector(createIndex(_:))), (modifyButton, #selector(modifyIndex(_:))), (hideButton, #selector(toggleHidden(_:))), (dropButton, #selector(dropIndex(_:))),
        ] {
            button.target = self
            button.action = action
            button.bezelStyle = .rounded
        }
        let refresh = NSButton(title: String(localized: "Actualiser"), target: self, action: #selector(refresh(_:)))
        // Return creates an index: the window's main action.
        createButton.keyEquivalent = "\r"
        refresh.bezelStyle = .rounded
        status.lineBreakMode = .byTruncatingTail
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        status.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let bottom = NSStackView(views: [status, refresh, createButton, modifyButton, hideButton, dropButton])
        bottom.orientation = .horizontal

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
        if favorite.readOnly { show(String(localized: "connexion en lecture seule : index en consultation"), ok: true) }
        updateButtons()
        reload()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private static let frameName = "Lucarne.IndexPanel"

    private var target: [String: Any] {
        ["connection": favorite.id, "database": database, "collection": collection]
    }

    private var selectedIndex: [String: Any]? {
        indexes.indices.contains(table.selectedRow) ? indexes[table.selectedRow] : nil
    }

    private func show(_ text: String, ok: Bool) {
        status.stringValue = text
        status.textColor = ok ? .secondaryLabelColor : .systemRed
    }

    private func updateButtons() {
        let writable = !favorite.readOnly && !busy
        let name = selectedIndex?["name"] as? String
        createButton.isEnabled = writable
        hideButton.isEnabled = writable && name != nil && name != "_id_"
        // « Supprimer… » only when the Settings allow destructive operations (masking an index is the safe way);
        // otherwise greyed, with where to allow it.
        dropButton.isEnabled = hideButton.isEnabled && AppSettings.allowDestructive
        dropButton.toolTip = AppSettings.allowDestructive ? nil : String(localized: "Activer dans Réglages › Sécurité")
        modifyButton.isEnabled = hideButton.isEnabled
        hideButton.title = selectedIndex?["hidden"] as? Bool == true ? String(localized: "Afficher") : String(localized: "Masquer")
    }

    @objc private func refresh(_ sender: Any?) {
        reload()
    }

    private func reload(select name: String? = nil) {
        token += 1
        let token = token
        let selected = name ?? selectedIndex?["name"] as? String
        rpc.request(method: "indexes.list", params: target) { [weak self] result in
            DispatchQueue.main.async {
                guard let self, self.token == token else { return }
                switch result {
                case .success(let value):
                    self.indexes = ((value as? [String: Any])?["indexes"] as? [Any])?.compactMap { $0 as? [String: Any] } ?? []
                    self.table.reloadData()
                    self.loadStats(token)
                    if let row = self.indexes.firstIndex(where: { $0["name"] as? String == selected }) {
                        self.table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
                    }
                    if !self.busy, self.status.textColor != .systemRed {
                        self.show(countText(self.indexes.count, one: String(localized: "index"), many: String(localized: "index")), ok: true)
                    }
                case .failure(let error):
                    self.show(error.localizedDescription, ok: false)
                }
                self.updateButtons()
            }
        }
    }

    private func loadStats(_ token: Int) {
        rpc.request(method: "indexes.stats", params: target) { [weak self] result in
            DispatchQueue.main.async {
                guard let self, self.token == token, let value = (try? result.get()) as? [String: Any] else { return }
                self.sizes = value["sizes"] as? [String: Double] ?? [:]
                self.usage = value["usage"] as? [String: [String: Any]] ?? [:]
                self.table.reloadData()
            }
        }
    }

    /// « 1 234 accès depuis le 25/11/2026 », or « jamais utilisé depuis … » for an index the planner never chose.
    private func usageText(_ name: String) -> (text: String, unused: Bool) {
        guard let entry = usage[name] else { return ("", false) }
        let ops = Int(entry["ops"] as? Double ?? 0)
        var since = ""
        if let raw = entry["since"] as? String, let date = ISO8601DateFormatter().date(from: raw) {
            since = String(localized: " depuis le \(date.formatted(date: .numeric, time: .omitted))")
        }
        if ops == 0 { return (String(localized: "jamais utilisé") + since, true) }
        return (countText(ops, one: String(localized: "accès"), many: String(localized: "accès")) + since, false)
    }

    /// Runs a write on the indexes, then lists them again. `reply` gets nil, or the error (for the sheet that asked).
    private func send(_ method: String, _ extra: [String: Any], progress: String, done: String, reply: ((String?) -> Void)? = nil) {
        busy = true
        updateButtons()
        show(progress, ok: true)
        rpc.request(method: method, params: target.merging(extra) { $1 }) { [weak self] result in
            DispatchQueue.main.async {
                guard let self else { return }
                self.busy = false
                switch result {
                case .success(let value):
                    self.show(done, ok: true)
                    self.reload(select: (value as? [String: Any])?["name"] as? String)
                    self.onChange?()
                    reply?(nil)
                case .failure(let error):
                    self.show(error.localizedDescription, ok: false)
                    self.updateButtons()
                    reply?(error.localizedDescription)
                }
            }
        }
    }

    // MARK: - Table

    func numberOfRows(in tableView: NSTableView) -> Int {
        indexes.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let identifier = tableColumn?.identifier else { return nil }
        let index = indexes[row]
        // In a cell view, centred in the row.
        let cell = reusedCell(in: tableView, identifier: "index-\(identifier.rawValue)")
        guard let field = cell.textField else { return cell }
        field.alignment = identifier.rawValue == "size" ? .right : .natural
        field.toolTip = nil
        let hidden = index["hidden"] as? Bool == true
        switch identifier.rawValue {
        case "name":
            field.stringValue = index["name"] as? String ?? ""
            field.font = .systemFont(ofSize: 12)
        case "keys":
            field.stringValue = Self.keysText(index)
            field.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        case "size":
            let name = index["name"] as? String ?? ""
            field.stringValue = sizes[name].map { ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .file) } ?? ""
            field.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
            field.alignment = .right
        case "usage":
            let shown = usageText(index["name"] as? String ?? "")
            field.stringValue = shown.text
            field.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
            field.textColor = shown.unused ? .systemOrange : (hidden ? .secondaryLabelColor : .labelColor)
            return cell
        default:
            field.stringValue = Self.optionsText(index)
            field.font = .systemFont(ofSize: 12)
        }
        field.textColor = hidden ? .secondaryLabelColor : .labelColor
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        updateButtons()
    }

    static func keysText(_ index: [String: Any]) -> String {
        let pairs = (index["keys"] as? [[Any]])?.map { pair in "\(pair.first as? String ?? ""): \(cellText(pair.last))" } ?? []
        return "{ " + pairs.joined(separator: ", ") + " }"
    }

    /// The keys as a reader says them: `createdAt ↓ · status ↑`, `title (text)`.
    static func keysSummary(_ index: [String: Any]) -> String {
        let pairs = (index["keys"] as? [[Any]]) ?? []
        return pairs.map { pair in
            let field = pair.first as? String ?? ""
            switch intValue(pair.last as? NSNumber) {
            case 1: return field + " ↑"
            case -1: return field + " ↓"
            default: return "\(field) (\(cellText(pair.last)))"
            }
        }.joined(separator: " · ")
    }

    static func optionsText(_ index: [String: Any]) -> String {
        var options: [String] = []
        if index["unique"] as? Bool == true { options.append("unique") }
        if index["sparse"] as? Bool == true { options.append("sparse") }
        if let seconds = intValue(index["expireAfterSeconds"]) { options.append(String(localized: "TTL \(seconds) s")) }
        if index["partialFilterExpression"] != nil { options.append(String(localized: "partiel")) }
        if index["hidden"] as? Bool == true { options.append(String(localized: "masqué")) }
        return options.joined(separator: " · ")
    }

    // MARK: - Actions

    @objc private func createIndex(_ sender: Any?) {
        guard let window, !favorite.readOnly else { return }
        let sheet = IndexSheetController(rpc: rpc, favorite: favorite, database: database, collection: collection, editing: nil, parent: window)
        indexSheet = sheet
        sheet.start { [weak self] params, reply in
            guard let self else { return }
            self.send("indexes.create", params, progress: String(localized: "création de l’index…"), done: String(localized: "index créé")) { error in
                if error == nil { self.indexSheet = nil }
                reply(error)
            }
        }
    }

    /// The sheet of « Créer… », filled with the selected index. TTL and hidden change in place (collMod); otherwise
    /// the new index is built before the old one is dropped.
    @objc private func modifyIndex(_ sender: Any?) {
        guard let window, !favorite.readOnly, let index = selectedIndex, index["name"] as? String != "_id_" else { return }
        let sheet = IndexSheetController(rpc: rpc, favorite: favorite, database: database, collection: collection, editing: index, parent: window)
        indexSheet = sheet
        sheet.start { [weak self] params, reply in
            guard let self else { return }
            self.sendModify(params) { error in
                if error == nil { self.indexSheet = nil }
                reply(error)
            }
        }
    }

    private func sendModify(_ params: [String: Any], reply: @escaping (String?) -> Void) {
        busy = true
        updateButtons()
        show(String(localized: "modification de l’index…"), ok: true)
        rpc.request(method: "indexes.modify", params: target.merging(params) { $1 }) { [weak self] result in
            DispatchQueue.main.async {
                guard let self else { return }
                self.busy = false
                switch result {
                case .success(let value):
                    let object = value as? [String: Any]
                    let message: String
                    switch object?["mode"] as? String {
                    case "collMod": message = String(localized: "index modifié sur place (collMod)")
                    case "recreated": message = String(localized: "index recréé : mêmes clés, autres options")
                    default: message = String(localized: "nouvel index créé, puis l’ancien supprimé")
                    }
                    self.show(message, ok: true)
                    self.reload(select: (object?["name"] as? String) ?? (params["newName"] as? String))
                    self.onChange?()
                    reply(nil)
                case .failure(let error):
                    self.show(error.localizedDescription, ok: false)
                    self.updateButtons()
                    reply(error.localizedDescription)
                }
            }
        }
    }

    @objc private func toggleHidden(_ sender: Any?) {
        guard let name = selectedIndex?["name"] as? String else { return }
        let hidden = selectedIndex?["hidden"] as? Bool != true
        let apply: () -> Void = { [weak self] in
            self?.send(
                "indexes.hide", ["name": name, "hidden": hidden],
                progress: hidden ? String(localized: "masquage…") : String(localized: "affichage…"), done: hidden ? String(localized: "index masqué") : String(localized: "index visible")
            )
        }
        // In production, hiding or showing an index changes the plans of live queries: the name typed, as for the rest.
        guard favorite.production else {
            apply()
            return
        }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = hidden ? String(localized: "Masquer l’index \(name) ?") : String(localized: "Afficher l’index \(name) ?")
        alert.informativeText = hidden
            ? String(localized: "Les requêtes qui l’utilisent passeront par un autre index ou un parcours complet de la collection.")
            : String(localized: "Le planificateur pourra de nouveau choisir cet index.")
        alert.addButton(withTitle: hidden ? String(localized: "Masquer") : String(localized: "Afficher"))
        alert.addButton(withTitle: String(localized: "Annuler"))
        confirmTyped(alert, then: apply)
    }

    /// Shows `alert`; in production, its first button waits for the database's name, typed in the alert.
    private func confirmTyped(_ alert: NSAlert, then action: @escaping () -> Void) {
        guard let window else { return }
        var field: NSTextField?
        if favorite.production {
            alert.informativeText += (alert.informativeText.isEmpty ? "" : "\n") + String(localized: "Production : tapez « \(database) » pour confirmer.")
            let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 380, height: 24))
            input.placeholderString = database
            input.setAccessibilityLabel(String(localized: "Nom de la base de données"))
            alert.accessoryView = input
            alert.window.initialFirstResponder = input
            productionGate = BulkProductionGate(expected: database, confirmButton: alert.buttons[0])
            input.delegate = productionGate
            field = input
        }
        alert.beginSheetModal(for: window) { [weak self] response in
            defer { self?.productionGate = nil }
            guard let self, response == .alertFirstButtonReturn else { return }
            if self.favorite.production, field?.stringValue != self.database { return }
            action()
        }
    }

    @objc private func dropIndex(_ sender: Any?) {
        guard AppSettings.allowDestructive else { return }
        guard let index = selectedIndex, let name = index["name"] as? String else { return }
        let alert = NSAlert()
        alert.messageText = String(localized: "Supprimer l’index \(name) ?")
        let lines = [
            "\(database).\(collection) · \(Self.keysText(index))",
            String(localized: "Les requêtes qui l’utilisent passeront par un autre index ou un parcours complet de la collection."),
            String(localized: "Pour tester sans risque, masquez-le d’abord : un index masqué n’est plus utilisé mais reste maintenu."),
        ]
        alert.informativeText = lines.joined(separator: "\n")
        alert.addButton(withTitle: String(localized: "Supprimer"))
        alert.addButton(withTitle: String(localized: "Annuler"))
        alert.buttons[0].hasDestructiveAction = true
        confirmTyped(alert) { [weak self] in
            self?.send("indexes.drop", ["name": name], progress: String(localized: "suppression…"), done: String(localized: "index supprimé"))
        }
    }

    private static func syntaxMessage(_ error: Error) -> String {
        if case .syntax(let message, let position)? = error as? ShellSyntax.Error {
            let next = position + 1
            return String(localized: "\(message) (position \(next))")
        }
        return (error as? QueryError)?.message ?? error.localizedDescription
    }
}

private struct QueryError: Error {
    let message: String
    init(_ message: String) { self.message = message }
}
