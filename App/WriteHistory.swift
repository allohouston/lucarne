import AppKit
import Engine

/// The journal of the writes of one connection: what each one replaced or deleted, and the way back.
final class WriteHistoryController: NSWindowController, NSTableViewDataSource, NSTableViewDelegate {
    /// Called after a restore ends: nil when it worked, its error otherwise.
    var onRestored: ((Error?) -> Void)?

    private let rpc: AppEngine
    private let favorite: Favorite
    private let collection: (database: String, collection: String)?
    private let scopePopup = NSPopUpButton()
    private let operationsTable = NSTableView()
    private let documentsTable = NSTableView()
    private let jsonScroll = NSTextView.scrollableTextView()
    private var jsonView: NSTextView { jsonScroll.documentView as? NSTextView ?? NSTextView() }
    private let status = NSTextField(labelWithString: "")
    private let restoreDocumentButton = NSButton(title: String(localized: "Restaurer le document…"), target: nil, action: nil)
    private let restoreBatchButton = NSButton(title: String(localized: "Restaurer le lot…"), target: nil, action: nil)
    private var operations: [[String: Any]] = []
    private var documents: [[String: Any]] = []
    private var productionGate: BulkProductionGate?
    /// Each reload and each new selection drops the answer of the one before.
    private var operationsToken = 0
    /// In place of the tables, once the list of operations has loaded with nothing in it.
    private let emptyLabel = NSTextField(labelWithString: String(localized: "Aucune écriture journalisée sur cette connexion."))
    private let emptyState = NSStackView()
    /// The tables, hidden (their room kept) while the empty state shows.
    private var panes: [NSView] = []
    private var documentsToken = 0

    init(rpc: AppEngine, favorite: Favorite, collection: (database: String, collection: String)?) {
        self.rpc = rpc
        self.favorite = favorite
        self.collection = collection
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 960, height: 640),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = String(localized: "Historique des écritures · \(favorite.name)")
        window.minSize = NSSize(width: 720, height: 480)
        window.isReleasedWhenClosed = false
        // Where it was last left; centred the first time rather than in the corner of the screen.
        if !window.setFrameUsingName(Self.frameName) { window.center() }
        window.setFrameAutosaveName(Self.frameName)
        super.init(window: window)

        scopePopup.addItems(withTitles: collection.map { [String(localized: "Cette collection (\($0.database).\($0.collection))")] } ?? [])
        scopePopup.addItem(withTitle: String(localized: "Toutes les collections"))
        scopePopup.target = self
        scopePopup.action = #selector(scopeChanged(_:))
        let refresh = NSButton(title: String(localized: "Actualiser"), target: self, action: #selector(refresh(_:)))
        // Return refreshes; a restore, which writes, always takes a click.
        refresh.keyEquivalent = "\r"
        refresh.bezelStyle = .rounded
        let top = NSStackView(views: [NSTextField(labelWithString: String(localized: "Afficher :")), scopePopup, refresh])
        top.orientation = .horizontal

        let operationsScroll = scroll(operationsTable, columns: [
            ("date", String(localized: "Date"), 200), ("kind", String(localized: "Opération"), 160), ("collection", String(localized: "Collection"), 180),
            ("filter", String(localized: "Filtre"), 220), ("count", String(localized: "Documents"), 80), ("status", String(localized: "Statut"), 100),
        ])
        let emptyIcon = NSImageView(image: NSImage(systemSymbolName: "clock.arrow.circlepath", accessibilityDescription: nil) ?? NSImage())
        emptyIcon.symbolConfiguration = .init(pointSize: 28, weight: .regular)
        emptyIcon.contentTintColor = .tertiaryLabelColor
        emptyIcon.setAccessibilityElement(false)
        emptyLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        emptyLabel.textColor = .labelColor
        emptyLabel.alignment = .center
        let emptySubtitle = NSTextField(wrappingLabelWithString: String(
            localized: "Les modifications, remplacements et suppressions faits dans Lucarne apparaissent ici, avec de quoi revenir en arrière."
        ))
        emptySubtitle.font = .systemFont(ofSize: 11, weight: .regular)
        emptySubtitle.textColor = .secondaryLabelColor
        emptySubtitle.alignment = .center
        emptySubtitle.preferredMaxLayoutWidth = 380
        emptyState.setViews([emptyIcon, emptyLabel, emptySubtitle], in: .center)
        emptyState.orientation = .vertical
        emptyState.alignment = .centerX
        emptyState.spacing = 6
        emptyState.setCustomSpacing(10, after: emptyIcon)
        emptyState.isHidden = true
        emptyState.translatesAutoresizingMaskIntoConstraints = false
        let documentsScroll = scroll(documentsTable, columns: [("_id", "_id", 160), ("document", String(localized: "Document"), 260)])
        jsonView.isEditable = false
        jsonView.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        jsonScroll.borderType = .bezelBorder
        let detail = NSStackView(views: [documentsScroll, jsonScroll])
        detail.orientation = .horizontal
        detail.distribution = .fillEqually

        restoreDocumentButton.target = self
        restoreDocumentButton.action = #selector(restoreDocument(_:))
        restoreBatchButton.target = self
        restoreBatchButton.action = #selector(restoreBatch(_:))
        status.lineBreakMode = .byTruncatingTail
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let bottom = NSStackView(views: [status, restoreDocumentButton, restoreBatchButton])
        bottom.orientation = .horizontal
        bottom.setHuggingPriority(.defaultLow, for: .horizontal)
        status.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let content = NSStackView(views: [top, operationsScroll, detail, bottom])
        // Hidden panes keep their room: the empty state shows over it.
        content.detachesHiddenViews = false
        panes = [operationsScroll, detail, restoreDocumentButton, restoreBatchButton]
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 10
        content.edgeInsets = NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        content.translatesAutoresizingMaskIntoConstraints = false
        let contentView = NSView()
        window.contentView = contentView
        contentView.addSubview(content)
        contentView.addSubview(emptyState)
        // The room of the tables, where the empty state is centred.
        let emptyArea = NSLayoutGuide()
        contentView.addLayoutGuide(emptyArea)
        let operationsHeight = operationsScroll.heightAnchor.constraint(equalToConstant: 200)
        operationsHeight.priority = .defaultHigh
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: contentView.topAnchor),
            content.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
            content.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            operationsScroll.widthAnchor.constraint(equalTo: content.widthAnchor, constant: -24),
            detail.widthAnchor.constraint(equalTo: content.widthAnchor, constant: -24),
            bottom.widthAnchor.constraint(equalTo: content.widthAnchor, constant: -24),
            operationsHeight,
            operationsScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 120),
            detail.heightAnchor.constraint(greaterThanOrEqualToConstant: 120),
            emptyArea.topAnchor.constraint(equalTo: operationsScroll.topAnchor),
            emptyArea.bottomAnchor.constraint(equalTo: detail.bottomAnchor),
            emptyArea.leadingAnchor.constraint(equalTo: operationsScroll.leadingAnchor),
            emptyArea.trailingAnchor.constraint(equalTo: operationsScroll.trailingAnchor),
            emptyState.centerXAnchor.constraint(equalTo: emptyArea.centerXAnchor),
            emptyState.centerYAnchor.constraint(equalTo: emptyArea.centerYAnchor),
            emptyState.leadingAnchor.constraint(greaterThanOrEqualTo: contentView.leadingAnchor, constant: 24),
            emptyState.trailingAnchor.constraint(lessThanOrEqualTo: contentView.trailingAnchor, constant: -24),
        ])
        if favorite.readOnly { show(String(localized: "connexion en lecture seule : restauration impossible"), ok: true) }
        updateButtons()
        reload(select: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private static let frameName = "Lucarne.WriteHistory"

    private func scroll(_ table: NSTableView, columns: [(String, String, CGFloat)]) -> NSScrollView {
        for (id, title, width) in columns {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            column.title = title
            column.width = width
            column.minWidth = 60
            table.addTableColumn(column)
        }
        table.dataSource = self
        table.delegate = self
        table.allowsMultipleSelection = false
        table.usesAlternatingRowBackgroundColors = true
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.borderType = .bezelBorder
        scroll.documentView = table
        return scroll
    }

    private func show(_ text: String, ok: Bool) {
        status.stringValue = text
        status.textColor = ok ? .secondaryLabelColor : .systemRed
    }

    /// Nothing journaled: the empty state in place of the tables and the restore buttons.
    private func showEmptyState(_ empty: Bool) {
        emptyState.isHidden = !empty
        panes.forEach { $0.isHidden = empty }
    }

    private func updateButtons() {
        let writable = !favorite.readOnly
        restoreBatchButton.isEnabled = writable && operationsTable.selectedRow >= 0 && !documents.isEmpty
        restoreDocumentButton.isEnabled = restoreBatchButton.isEnabled && documentsTable.selectedRow >= 0
    }

    // MARK: - Loading

    @objc private func scopeChanged(_ sender: Any?) {
        reload(select: nil)
    }

    @objc private func refresh(_ sender: Any?) {
        reload(select: selectedOperationId)
    }

    private var selectedOperationId: Int? {
        let row = operationsTable.selectedRow
        return operations.indices.contains(row) ? intValue(operations[row]["id"]) : nil
    }

    /// Lists the operations of the scope, then selects `operation` if it is there, the newest one otherwise.
    private func reload(select operation: Int?) {
        operationsToken += 1
        let token = operationsToken
        var params: [String: Any] = ["connection": favorite.id]
        if let collection, scopePopup.indexOfSelectedItem == 0 {
            params["database"] = collection.database
            params["collection"] = collection.collection
        }
        rpc.request(method: "journal.operations", params: params) { [weak self] result in
            DispatchQueue.main.async {
                guard let self, self.operationsToken == token else { return }
                switch result {
                case .success(let value):
                    self.operations = ((value as? [String: Any])?["operations"] as? [Any])?.compactMap { $0 as? [String: Any] } ?? []
                    self.operationsTable.reloadData()
                    self.emptyLabel.stringValue = self.collection != nil && self.scopePopup.indexOfSelectedItem == 0
                        ? String(localized: "Aucune écriture journalisée sur cette collection.")
                        : String(localized: "Aucune écriture journalisée sur cette connexion.")
                    self.showEmptyState(self.operations.isEmpty)
                    let row = self.operations.firstIndex { intValue($0["id"]) == operation } ?? (self.operations.isEmpty ? nil : 0)
                    if let row {
                        self.operationsTable.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
                        self.operationsTable.scrollRowToVisible(row)
                    } else {
                        self.operationsTable.deselectAll(nil)
                        self.loadDocuments()
                    }
                case .failure(let error):
                    self.operations = []
                    self.operationsTable.reloadData()
                    self.showEmptyState(false)
                    self.loadDocuments()
                    self.show(error.localizedDescription, ok: false)
                }
            }
        }
    }

    private func loadDocuments() {
        documentsToken += 1
        let token = documentsToken
        documents = []
        documentsTable.reloadData()
        jsonView.string = ""
        updateButtons()
        guard let operation = selectedOperationId else { return }
        rpc.request(method: "journal.documents", params: ["operation": operation]) { [weak self] result in
            DispatchQueue.main.async {
                guard let self, self.documentsToken == token else { return }
                switch result {
                case .success(let value):
                    self.documents = documentList(value)
                    self.documentsTable.reloadData()
                case .failure(let error):
                    self.show(error.localizedDescription, ok: false)
                }
                self.updateButtons()
            }
        }
    }

    // MARK: - Tables

    func numberOfRows(in tableView: NSTableView) -> Int {
        tableView === operationsTable ? operations.count : documents.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let identifier = tableColumn?.identifier else { return nil }
        let (text, color) = tableView === operationsTable
            ? operationCell(identifier.rawValue, operations[row])
            : (documentCell(identifier.rawValue, documents[row]), NSColor.labelColor)
        let field = tableView.makeView(withIdentifier: identifier, owner: self) as? NSTextField ?? {
            let field = NSTextField(labelWithString: "")
            field.identifier = identifier
            field.lineBreakMode = .byTruncatingTail
            return field
        }()
        field.stringValue = text
        field.textColor = color
        field.font = ["filter", "document", "_id"].contains(identifier.rawValue)
            ? .monospacedSystemFont(ofSize: 11, weight: .regular) : .systemFont(ofSize: 12)
        return field
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        if notification.object as? NSTableView === operationsTable {
            loadDocuments()
        } else {
            let row = documentsTable.selectedRow
            jsonView.string = documents.indices.contains(row) ? prettyJSON(documents[row]) : ""
            updateButtons()
        }
    }

    private func operationCell(_ column: String, _ operation: [String: Any]) -> (String, NSColor) {
        switch column {
        case "date": return (dateText(operation["date"]) ?? "", .labelColor)
        case "kind":
            let kind = Self.kindText(operation["kind"] as? String)
            guard let author = operation["author"] as? String else { return (kind, .labelColor) }
            return (String(localized: "\(kind) · par \(author)"), .systemPurple)
        case "collection": return ("\(operation["database"] as? String ?? "").\(operation["collection"] as? String ?? "")", .labelColor)
        case "filter": return (cellText(operation["filter"]), .labelColor)
        case "count": return (grouped(intValue(operation["documentCount"]) ?? 0), .labelColor)
        default:
            let status = operation["status"] as? String
            return (Self.statusText(status), status == "applied" ? .labelColor : (status == "failed" ? .systemRed : .systemOrange))
        }
    }

    private func documentCell(_ column: String, _ document: [String: Any]) -> String {
        column == "_id" ? cellText(document["_id"]) : cellText(document)
    }

    private static func kindText(_ kind: String?) -> String {
        switch kind {
        case "update": return String(localized: "Mise à jour")
        case "replace": return String(localized: "Remplacement")
        case "delete": return String(localized: "Suppression")
        case "updateMany": return String(localized: "Mise à jour en masse")
        case "deleteMany": return String(localized: "Suppression en masse")
        case "restore": return String(localized: "Restauration")
        case "insert": return String(localized: "Insertion")
        case "paste": return String(localized: "Collage (remplacement)")
        case "copy": return String(localized: "Copie de collection (remplacement)")
        case "import": return String(localized: "Import (remplacement)")
        default: return kind ?? ""
        }
    }

    private static func statusText(_ status: String?) -> String {
        switch status {
        case "applied": return String(localized: "Appliquée")
        case "pending": return String(localized: "En attente")
        case "failed": return String(localized: "Échouée")
        default: return String(localized: "Inconnu")
        }
    }

    // MARK: - Restore

    @objc private func restoreBatch(_ sender: Any?) {
        guard let operation = selectedOperation else { return }
        confirmRestore(operation, count: documents.count, documentId: nil)
    }

    @objc private func restoreDocument(_ sender: Any?) {
        let row = documentsTable.selectedRow
        guard let operation = selectedOperation, documents.indices.contains(row), let id = documents[row]["_id"] else { return }
        confirmRestore(operation, count: 1, documentId: id)
    }

    private var selectedOperation: [String: Any]? {
        let row = operationsTable.selectedRow
        return operations.indices.contains(row) ? operations[row] : nil
    }

    /// The only place where a restore is confirmed, and the only one that sends it.
    private func confirmRestore(_ operation: [String: Any], count: Int, documentId: Any?) {
        guard let window, !favorite.readOnly, let operationId = intValue(operation["id"]) else { return }
        let database = operation["database"] as? String ?? ""
        let status = operation["status"] as? String
        let alert = NSAlert()
        alert.messageText = documentId == nil ? String(localized: "Restaurer le lot") : String(localized: "Restaurer le document")
        let kindLabel = Self.kindText(operation["kind"] as? String)
        let dateLabel = dateText(operation["date"]) ?? ""
        let statusLabel = Self.statusText(status)
        var lines = [
            "\(database).\(operation["collection"] as? String ?? "")",
            String(localized: "\(kindLabel) du \(dateLabel) · \(statusLabel)"),
            "\(countText(count, one: String(localized: "document concerné"), many: String(localized: "documents concernés"))).",
            operation["kind"] as? String == "insert"
                ? String(localized: "Annuler une insertion supprime les documents qu’elle a ajoutés.")
                : String(localized: "Chaque document est remplacé par sa version enregistrée dans le journal, ou recréé s’il n’existe plus."),
            String(localized: "L’état actuel est d’abord enregistré dans le journal."),
        ]
        if status != "applied" {
            lines.insert(String(localized: "Cette écriture n’est pas marquée comme appliquée : elle a pu avoir lieu en partie, ou pas du tout."), at: 2)
        }
        alert.informativeText = lines.joined(separator: "\n")
        let restoreCount = countText(count, one: String(localized: "document"), many: String(localized: "documents"))
        alert.addButton(withTitle: operation["kind"] as? String == "insert"
            ? String(localized: "Supprimer \(restoreCount)") : String(localized: "Restaurer \(restoreCount)"))
        alert.addButton(withTitle: String(localized: "Annuler"))

        var field: NSTextField?
        if favorite.production {
            let accessory = NSView(frame: NSRect(x: 0, y: 0, width: 440, height: 52))
            let label = NSTextField(labelWithString: String(localized: "Production : tapez « \(database) » pour confirmer."))
            label.font = .systemFont(ofSize: 12, weight: .regular)
            label.frame = NSRect(x: 0, y: 28, width: 440, height: 16)
            let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 440, height: 24))
            input.placeholderString = database
            input.setAccessibilityLabel(String(localized: "Nom de la base de données"))
            accessory.addSubview(label)
            accessory.addSubview(input)
            alert.accessoryView = accessory
            alert.window.initialFirstResponder = input
            productionGate = BulkProductionGate(expected: database, confirmButton: alert.buttons[0])
            input.delegate = productionGate
            field = input
        }
        alert.beginSheetModal(for: window) { [weak self] response in
            defer { self?.productionGate = nil }
            guard response == .alertFirstButtonReturn, let self else { return }
            if self.favorite.production, field?.stringValue != database { return }
            self.restore(operation: operationId, ids: documentId.map { [$0] })
        }
    }

    private func restore(operation: Int, ids: [Any]?, overrideJournalLimit: Bool = false) {
        var params: [String: Any] = ["connection": favorite.id, "operation": operation]
        if let ids { params["ids"] = ids }
        if overrideJournalLimit { params["overrideJournalLimit"] = true }
        show(String(localized: "restauration…"), ok: true)
        restoreBatchButton.isEnabled = false
        restoreDocumentButton.isEnabled = false
        rpc.request(method: "journal.restore", params: params) { [weak self] result in
            DispatchQueue.main.async {
                guard let self else { return }
                switch result {
                case .success(let value):
                    let object = value as? [String: Any]
                    let restored = intValue(object?["restored"]) ?? 0
                    let upserted = intValue(object?["upserted"]) ?? 0
                    if let deleted = intValue(object?["deleted"]) {
                        self.show(countText(deleted, one: String(localized: "document inséré supprimé"), many: String(localized: "documents insérés supprimés")), ok: true)
                        self.reload(select: operation)
                        self.onRestored?(nil)
                        return
                    }
                    self.show(
                        "\(countText(restored, one: String(localized: "document restauré"), many: String(localized: "documents restaurés"))) "
                            + "(\(countText(upserted, one: String(localized: "recréé"), many: String(localized: "recréés"))))",
                        ok: true
                    )
                    self.reload(select: operation)
                    self.onRestored?(nil)
                case .failure(let error):
                    self.show(error.localizedDescription, ok: false)
                    self.updateButtons()
                    // Past the journal's cap the engine refuses; the same warning as for a bulk write lets it go again.
                    if case .overJournalLimit(let count, let limit)? = error as? SwiftEngineError, !overrideJournalLimit {
                        self.confirmOverJournalLimit(count: count, limit: limit) { confirmed in
                            if confirmed {
                                self.restore(operation: operation, ids: ids, overrideJournalLimit: true)
                            } else {
                                self.onRestored?(error)
                            }
                        }
                        return
                    }
                    self.onRestored?(error)
                }
            }
        }
    }

    /// `done` gets whether « Restaurer quand même » was chosen.
    private func confirmOverJournalLimit(count: Int, limit: Int, done: @escaping (Bool) -> Void) {
        guard let window else { return done(false) }
        let alert = NSAlert()
        alert.alertStyle = .warning
        let exceedCount = countText(count, one: String(localized: "document dépasse"), many: String(localized: "documents dépassent"))
        alert.messageText = String(localized: "\(exceedCount) le plafond du journal (\(limit))")
        alert.informativeText = String(localized: "Avant l’écriture, l’image de chaque document sera quand même enregistrée dans le journal : cela peut être long et occuper de l’espace disque.")
        alert.addButton(withTitle: String(localized: "Restaurer quand même"))
        alert.addButton(withTitle: String(localized: "Annuler"))
        alert.beginSheetModal(for: window) { response in
            done(response == .alertFirstButtonReturn)
        }
    }
}
