import AppKit

enum SideKind {
    case connection
    case database
    case collection
    case index
}

final class SideNode: NSObject {
    let kind: SideKind
    let id: String
    let name: String
    let connectionId: String
    let database: String?
    /// For an index: its collection.
    var collection: String?
    /// For an index: its definition, as `indexes.list` gives it.
    var index: [String: Any]?
    var color: String?
    var production = false
    var children: [SideNode]?

    init(
        kind: SideKind, id: String, name: String, connectionId: String, database: String? = nil, color: String? = nil,
        production: Bool = false
    ) {
        self.kind = kind
        self.id = id
        self.name = name
        self.connectionId = connectionId
        self.database = database
        self.color = color
        self.production = production
    }

    var key: String {
        switch kind {
        case .connection: return "c:\(id)"
        case .database: return "d:\(connectionId)\u{1e}\(name)"
        case .collection: return "l:\(connectionId)\u{1e}\(database ?? "")\u{1e}\(name)"
        case .index: return "i:\(connectionId)\u{1e}\(database ?? "")\u{1e}\(collection ?? "")\u{1e}\(name)"
        }
    }
}

/// What the context menu of the sidebar asks the window to do.
enum SideAction: Equatable {
    case refreshDatabases, editConnection, reconnect, disconnect, createDatabase
    case createCollection, dropDatabase
    case open, openInTab, showIndexes, renameCollection, dropCollection
    case exportCollection, exportDatabase, analyzeSchema
    case collectionStats, openWithPageSize, openAggregation, duplicateCollection, emptyCollection
    case refreshCollection, refreshAll, disconnectOthers, disconnectAll
    case importCollection, importDatabase, openConsole
    case exposeToAgents, exposeDatabase(Bool), exposeCollection(Bool)
    case setColor(String?)
}

final class SidebarView: NSView, NSOutlineViewDataSource, NSOutlineViewDelegate, NSMenuDelegate, NSMenuItemValidation {
    /// How a connection stands for agents: exposed (some collections checked), approved for a session, being read.
    var agentLook: (String) -> (exposed: Bool, approved: Bool, reading: Bool, writing: Bool) = { _ in (false, false, false, false) }
    var onSelectConnection: (String) -> Void = { _ in }
    var onOpenConnection: () -> Void = {}
    var onNeedDatabases: (String) -> Void = { _ in }
    var onOpenDatabase: (String, String, @escaping ([String]?) -> Void) -> Void = { _, _, done in done([]) }
    /// The indexes of a collection (connection, database, collection), as `indexes.list` gives them.
    var onNeedIndexes: (String, String, String, @escaping ([[String: Any]]?) -> Void) -> Void = { _, _, _, done in done([]) }
    var onSelectCollection: (String, String, String) -> Void = { _, _, _ in }
    var onOpenCollection: (String, String, String) -> Void = { _, _, _ in }
    var onAction: (SideAction, SideNode) -> Void = { _, _ in }
    /// Whether a connection is read-only: its menus then leave out the writes.
    var isReadOnly: (String) -> Bool = { _ in true }
    /// Asks the size figures of these collections, given back through `setStats`.
    var onNeedStats: (String, String, [String]) -> Void = { _, _, _ in }
    /// ⌘C on collections: their connection, database and names, in sidebar order.
    var onCopyCollections: (String, String, [String]) -> Void = { _, _, _ in }
    /// ⌘V on a database (or one of its collections): the connection and database to paste into.
    var onPasteCollections: (String, String) -> Void = { _, _ in }
    /// Whether the pasteboard holds collections copied in Lucarne.
    var canPasteCollections: () -> Bool = { false }
    /// The transfers under the tree, shown once one starts.
    let operations = OperationsView()

    private let outline = NSOutlineView()
    private let emptyState = NSStackView()
    private var roots: [SideNode] = []
    private var expanded: Set<String> = []
    private var selectedKey: String?
    private var selectedConnection: String?
    private var seenOpen: Set<String> = []
    private var generation = 0
    private var suppressSelection = false
    private var openedCollectionAt: Date?
    /// The row to select again once a database reloaded by `reloadDatabase` has listed its collections.
    private var reselectAfterReload: String?
    /// « Aucune collection ne correspond. » under the filter when nothing matches.
    private let noMatchLabel = NSTextField(labelWithString: String(localized: "Aucune collection ne correspond."))
    /// Size figures by collection key, kept across reloads; asked again when the database is refreshed.
    private var stats: [String: [String: Double]] = [:]
    private var statsAsked: Set<String> = []
    private let search = NSSearchField()
    /// Lowercased filter; empty shows everything. The expansion from before the filter comes back when it is cleared.
    private var filter = ""
    private var expandedBeforeFilter: Set<String>?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("name"))
        column.resizingMask = .autoresizingMask
        outline.addTableColumn(column)
        outline.outlineTableColumn = column
        outline.headerView = nil
        outline.style = .sourceList
        outline.dataSource = self
        outline.delegate = self
        outline.rowHeight = 24
        outline.target = self
        outline.doubleAction = #selector(collectionDoubleClicked)
        outline.allowsMultipleSelection = true
        let menu = NSMenu()
        menu.delegate = self
        outline.menu = menu
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.documentView = outline
        search.placeholderString = String(localized: "Filtrer les collections")
        search.controlSize = .regular
        search.sendsSearchStringImmediately = true
        search.target = self
        search.action = #selector(filterChanged(_:))
        search.translatesAutoresizingMaskIntoConstraints = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        addSubview(search)
        addSubview(scroll)
        operations.translatesAutoresizingMaskIntoConstraints = false
        addSubview(operations)
        NSLayoutConstraint.activate([
            search.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            search.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            search.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            scroll.topAnchor.constraint(equalTo: search.bottomAnchor, constant: 6),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: operations.topAnchor),
            operations.leadingAnchor.constraint(equalTo: leadingAnchor),
            operations.trailingAnchor.constraint(equalTo: trailingAnchor),
            operations.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        noMatchLabel.font = .systemFont(ofSize: 12, weight: .regular)
        noMatchLabel.textColor = .secondaryLabelColor
        noMatchLabel.alignment = .center
        noMatchLabel.isHidden = true
        noMatchLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(noMatchLabel)
        NSLayoutConstraint.activate([
            noMatchLabel.topAnchor.constraint(equalTo: search.bottomAnchor, constant: 28),
            noMatchLabel.centerXAnchor.constraint(equalTo: centerXAnchor),
            noMatchLabel.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 8),
            noMatchLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -8),
        ])

        let emptyLabel = NSTextField(labelWithString: String(localized: "Aucune connexion ouverte"))
        emptyLabel.font = .systemFont(ofSize: 13, weight: .regular)
        emptyLabel.textColor = .secondaryLabelColor
        // No button here: the welcome page beside it, shown whenever no connection is open, offers to open one.
        emptyState.setViews([emptyLabel], in: .center)
        emptyState.orientation = .vertical
        emptyState.spacing = 10
        emptyState.translatesAutoresizingMaskIntoConstraints = false
        addSubview(emptyState)
        NSLayoutConstraint.activate([
            emptyState.centerXAnchor.constraint(equalTo: centerXAnchor),
            emptyState.centerYAnchor.constraint(equalTo: centerYAnchor),
            emptyState.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 8),
            emptyState.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -8),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func show(sessions: [Favorite], activeId: String?, databases: [String: [String]]) {
        if let node = outline.item(atRow: outline.selectedRow) as? SideNode {
            selectedKey = node.key
            selectedConnection = node.connectionId
        }
        captureExpanded()
        let openIds = Set(sessions.map(\.id))
        seenOpen.formIntersection(openIds)
        for id in openIds where !seenOpen.contains(id) {
            expanded.insert("c:\(id)")
            seenOpen.insert(id)
        }
        if let selectedConnection, !openIds.contains(selectedConnection) {
            selectedKey = activeId.map { "c:\($0)" }
        }
        generation += 1
        suppressSelection = true
        roots = sessions.map { favorite in
            let node = SideNode(
                kind: .connection, id: favorite.id, name: favorite.name, connectionId: favorite.id,
                color: favorite.color, production: favorite.production
            )
            node.children = databases[favorite.id]?.map {
                SideNode(kind: .database, id: $0, name: $0, connectionId: favorite.id, database: $0)
            }
            return node
        }
        emptyState.isHidden = !roots.isEmpty
        outline.reloadData()
        restore(roots)
        select(selectedKey)
        suppressSelection = false
        updateNoMatch()
    }

    /// The filter matches nothing among listed collections, and no database is still being listed.
    private func updateNoMatch() {
        guard !filter.isEmpty, !roots.isEmpty else {
            noMatchLabel.isHidden = true
            return
        }
        let databases = roots.flatMap { $0.children ?? [] }
        let pending = databases.contains { $0.children == nil }
        let found = databases.contains { matches($0) || ($0.children ?? []).contains(where: matches) }
        noMatchLabel.isHidden = found || pending
    }

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        if item == nil { return roots.count }
        return (item as? SideNode).map(visibleChildren)?.count ?? 0
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        if item == nil { return roots[index] }
        return visibleChildren(of: item as! SideNode)[index]
    }

    // MARK: - Filter

    /// Under the filter, a database stays when its name matches (with all its collections) or when one of its
    /// loaded collections does (with only those).
    private func visibleChildren(of node: SideNode) -> [SideNode] {
        let children = node.children ?? []
        guard !filter.isEmpty else { return children }
        switch node.kind {
        case .connection:
            // A database whose collections are not listed yet stays until they arrive: it may hold a match.
            return children.filter { matches($0) || $0.children == nil || ($0.children ?? []).contains(where: matches) }
        case .database:
            return matches(node) ? children : children.filter(matches)
        case .collection, .index:
            return []
        }
    }

    private func matches(_ node: SideNode) -> Bool {
        node.name.lowercased().contains(filter)
    }

    @objc private func filterChanged(_ sender: NSSearchField) {
        let next = sender.stringValue.trimmingCharacters(in: .whitespaces).lowercased()
        guard next != filter else { return }
        if filter.isEmpty {
            captureExpanded()
            expandedBeforeFilter = expanded
        }
        filter = next
        suppressSelection = true
        outline.reloadData()
        if filter.isEmpty {
            expanded = expandedBeforeFilter ?? expanded
            expandedBeforeFilter = nil
            restore(roots)
        } else {
            expandMatches()
            loadDatabasesForFilter()
        }
        select(selectedKey)
        suppressSelection = false
        updateNoMatch()
    }

    /// Show every match: open the connections and the loaded databases that keep something.
    private func expandMatches() {
        for root in roots {
            outline.expandItem(root)
            for database in visibleChildren(of: root) where database.children != nil && !visibleChildren(of: database).isEmpty {
                outline.expandItem(database)
            }
        }
    }

    /// Filtering looks into every database, not only the ones opened by hand: their collections are listed now.
    private func loadDatabasesForFilter() {
        let ticket = generation
        for root in roots {
            for database in root.children ?? [] where database.children == nil {
                onOpenDatabase(database.connectionId, database.name) { [weak self] names in
                    guard let self, self.generation == ticket, let names, database.children == nil else { return }
                    database.children = names.map {
                        SideNode(kind: .collection, id: $0, name: $0, connectionId: database.connectionId, database: database.name)
                    }
                    self.updateNoMatch()
                    guard !self.filter.isEmpty else { return }
                    self.suppressSelection = true
                    self.outline.reloadData()
                    self.expandMatches()
                    self.select(self.selectedKey)
                    self.suppressSelection = false
                }
            }
        }
    }

    /// Puts the cursor in the filter (⌥⌘F).
    @objc func focusFilter(_ sender: Any?) {
        window?.makeFirstResponder(search)
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        guard let node = item as? SideNode else { return false }
        switch node.kind {
        case .connection, .database, .collection: return true
        case .index: return false
        }
    }

    func outlineView(_ outlineView: NSOutlineView, heightOfRowByItem item: Any) -> CGFloat {
        guard let node = item as? SideNode else { return 24 }
        switch node.kind {
        case .connection: return 28
        case .database, .collection: return 24
        case .index: return 22
        }
    }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let node = item as? SideNode else { return nil }
        let cell = treeCell(in: outlineView, kind: node.kind)
        cell.label.stringValue = node.name
        switch node.kind {
        case .connection:
            // The name in the text color; only the server icon carries the connection's color.
            cell.label.font = .systemFont(ofSize: 13, weight: .semibold)
            cell.label.textColor = .labelColor
            cell.icon.image = symbol("server.rack", pointSize: 13)
            cell.icon.contentTintColor = favoriteColor(node.color) ?? .secondaryLabelColor
            cell.dot.isHidden = true
            cell.count.stringValue = ""
            cell.showsProduction = node.production && !nameMentionsProduction(node.name)
            let look = agentLook(node.id)
            cell.agentIcon.isHidden = !(look.exposed || look.approved || look.reading)
            cell.agentIcon.image = symbol(
                look.writing ? "pencil.circle.fill"
                    : look.reading ? "antenna.radiowaves.left.and.right.circle.fill" : "antenna.radiowaves.left.and.right",
                pointSize: 11
            )
            cell.agentIcon.contentTintColor = look.writing ? .systemPurple
                : look.reading ? .controlAccentColor : look.approved ? .systemGreen : .tertiaryLabelColor
            cell.agentIcon.toolTip = look.writing
                ? String(localized: "Un agent peut écrire dans cette connexion pour cette session")
                : look.reading
                ? String(localized: "Un agent lit cette connexion")
                : look.approved ? String(localized: "Lisible par un agent pour cette session") : String(localized: "Exposée aux agents (MCP)")
            cell.label.attributedStringValue = look.reading
                ? NSAttributedString(string: node.name, attributes: [
                    .underlineStyle: NSUnderlineStyle.single.rawValue, .font: NSFont.systemFont(ofSize: 13, weight: .semibold),
                ])
                : NSAttributedString(string: node.name, attributes: [.font: NSFont.systemFont(ofSize: 13, weight: .semibold)])
        case .database:
            cell.label.font = .systemFont(ofSize: 13, weight: .regular)
            cell.label.textColor = .labelColor
            cell.icon.image = symbol("cylinder.split.1x2", pointSize: 12)
            cell.icon.contentTintColor = .secondaryLabelColor
            cell.dot.isHidden = true
            cell.showsProduction = false
            cell.agentIcon.isHidden = true
            cell.count.stringValue = node.children.map { "\($0.count)" } ?? ""
        case .collection:
            // In its connection's color, like the connection's name; plain when the connection has none.
            let own = favoriteColor(roots.first { $0.id == node.connectionId }?.color)
            cell.label.font = .systemFont(ofSize: 12, weight: .regular)
            cell.label.textColor = own ?? .labelColor
            cell.icon.image = symbol("tablecells", pointSize: 12)
            cell.icon.contentTintColor = own ?? .secondaryLabelColor
            cell.dot.isHidden = true
            cell.showsProduction = false
            cell.agentIcon.isHidden = true
            cell.count.stringValue = countBadge(for: node)
        case .index:
            let index = node.index ?? [:]
            let hidden = index["hidden"] as? Bool == true
            cell.label.font = .systemFont(ofSize: 11.5, weight: .regular)
            cell.label.stringValue = IndexPanelController.keysSummary(index)
            cell.label.textColor = hidden ? .tertiaryLabelColor : .secondaryLabelColor
            cell.icon.image = symbol("key.horizontal", pointSize: 10)
            cell.icon.contentTintColor = .tertiaryLabelColor
            cell.dot.isHidden = true
            cell.showsProduction = false
            cell.count.stringValue = IndexPanelController.optionsText(index)
        }
        cell.rememberColors()
        cell.setAccessibilityElement(true)
        cell.setAccessibilityRole(.row)
        cell.setAccessibilityLabel(sideAccessibilityLabel(node))
        cell.toolTip = toolTip(for: node)
        return cell
    }

    private func sideAccessibilityLabel(_ node: SideNode) -> String {
        switch node.kind {
        case .connection:
            var parts = [String(localized: "Connexion \(node.name)")]
            if node.production { parts.append(String(localized: "production")) }
            if isReadOnly(node.connectionId) { parts.append(String(localized: "lecture seule")) }
            let look = agentLook(node.id)
            if look.reading {
                parts.append(String(localized: "lue par un agent"))
            } else if look.exposed {
                parts.append(String(localized: "exposée aux agents"))
            }
            return parts.joined(separator: ", ")
        case .database:
            return String(localized: "Base de données, \(node.name)")
        case .collection:
            guard let count = stats[node.key]?["count"] else { return String(localized: "Collection, \(node.name)") }
            return String(localized: "Collection, \(node.name)") + ", "
                + countText(Int(count), one: String(localized: "document"), many: String(localized: "documents"))
        case .index:
            return String(localized: "Index \(node.name), \(IndexPanelController.keysText(node.index ?? [:]))")
        }
    }

    func outlineViewItemWillExpand(_ notification: Notification) {
        guard let node = notification.userInfo?["NSObject"] as? SideNode else { return }
        expanded.insert(node.key)
        switch node.kind {
        case .connection where node.children == nil:
            onNeedDatabases(node.id)
        case .database where node.children == nil:
            let ticket = generation
            onOpenDatabase(node.connectionId, node.name) { [weak self] names in
                guard let self, self.generation == ticket, let names else { return }
                node.children = names.map {
                    SideNode(kind: .collection, id: $0, name: $0, connectionId: node.connectionId, database: node.name)
                }
                self.outline.reloadItem(node, reloadChildren: true)
                if self.expanded.contains(node.key) {
                    self.outline.expandItem(node)
                }
                if let key = self.reselectAfterReload, key.hasPrefix("l:\(node.connectionId)\u{1e}\(node.name)\u{1e}") {
                    self.reselectAfterReload = nil
                    self.suppressSelection = true
                    self.select(key)
                    self.suppressSelection = false
                }
                self.askStats(of: node)
                self.updateNoMatch()
            }
        case .collection where node.children == nil:
            let ticket = generation
            onNeedIndexes(node.connectionId, node.database ?? "", node.name) { [weak self] indexes in
                guard let self, self.generation == ticket, let indexes else { return }
                node.children = indexes.map { index in
                    let name = index["name"] as? String ?? ""
                    let child = SideNode(kind: .index, id: name, name: name, connectionId: node.connectionId, database: node.database)
                    child.collection = node.name
                    child.index = index
                    return child
                }
                self.outline.reloadItem(node, reloadChildren: true)
                if self.expanded.contains(node.key) {
                    self.outline.expandItem(node)
                }
            }
        default:
            break
        }
    }

    func outlineViewItemDidCollapse(_ notification: Notification) {
        guard let node = notification.userInfo?["NSObject"] as? SideNode else { return }
        expanded.remove(node.key)
    }

    /// Several rows at once only for collections of one database: what ⌘C copies.
    func outlineView(_ outlineView: NSOutlineView, selectionIndexesForProposedSelection proposed: IndexSet) -> IndexSet {
        guard proposed.count > 1 else { return proposed }
        let nodes = proposed.compactMap { row in (outline.item(atRow: row) as? SideNode).map { (row, $0) } }
        let anchor = outline.selectedRowIndexes.compactMap { outline.item(atRow: $0) as? SideNode }.first { $0.kind == .collection }
            ?? nodes.first { $0.1.kind == .collection }?.1
        guard let anchor else { return IndexSet(integer: proposed.first ?? 0) }
        return IndexSet(nodes.filter {
            $0.1.kind == .collection && $0.1.connectionId == anchor.connectionId && $0.1.database == anchor.database
        }.map(\.0))
    }

    func outlineViewSelectionDidChange(_ notification: Notification) {
        guard outline.selectedRowIndexes.count <= 1 else { return }
        guard !suppressSelection, let node = outline.item(atRow: outline.selectedRow) as? SideNode else { return }
        switch node.kind {
        case .connection:
            outline.expandItem(node)
            onSelectConnection(node.id)
        case .collection:
            // Loads at once: a double-click then only pins the tab this click filled.
            if let openedCollectionAt, Date().timeIntervalSince(openedCollectionAt) < 0.4 { break }
            onSelectCollection(node.connectionId, node.database ?? "", node.name)
        default:
            break
        }
    }

    @objc private func collectionDoubleClicked() {
        openedCollectionAt = Date()
        let row = outline.clickedRow
        guard row >= 0, let node = outline.item(atRow: row) as? SideNode else { return }
        if node.kind == .collection {
            onOpenCollection(node.connectionId, node.database ?? "", node.name)
            return
        }
        if node.kind == .index, let collection = outline.parent(forItem: node) as? SideNode {
            onAction(.showIndexes, collection)
            return
        }
        guard outline.isExpandable(node) else { return }
        if outline.isItemExpanded(node) {
            outline.collapseItem(node)
        } else {
            outline.expandItem(node)
        }
    }

    // MARK: - Collection figures

    private func askStats(of database: SideNode) {
        guard let children = database.children, !statsAsked.contains(database.key) else { return }
        statsAsked.insert(database.key)
        onNeedStats(database.connectionId, database.name, children.map(\.name))
    }

    func setStats(connection: String, database: String, stats figures: [String: [String: Double]]) {
        for (name, values) in figures {
            stats[SideNode(kind: .collection, id: name, name: name, connectionId: connection, database: database).key] = values
        }
        // View-based rows take their tooltip from the cell: update the ones on screen.
        for row in 0..<outline.numberOfRows {
            guard let node = outline.item(atRow: row) as? SideNode, node.kind == .collection,
                  let cell = outline.view(atColumn: 0, row: row, makeIfNecessary: false) else { continue }
            cell.toolTip = toolTip(for: node)
            (cell as? TreeCell)?.count.stringValue = countBadge(for: node)
            cell.setAccessibilityLabel(sideAccessibilityLabel(node))
        }
    }

    /// The average size of a document of this collection, in bytes, once its figures are in.
    func averageDocumentSize(connection: String, database: String, collection: String) -> Double? {
        let key = SideNode(kind: .collection, id: collection, name: collection, connectionId: connection, database: database).key
        guard let figures = stats[key], let count = figures["count"], count > 0, let size = figures["size"] else { return nil }
        return size / count
    }

    /// The document count beside a collection, short (12 k, 3,4 M) once its figures are in.
    private func countBadge(for node: SideNode) -> String {
        guard let count = stats[node.key]?["count"] else { return "" }
        return Int(count).formatted(.number.notation(.compactName))
    }

    private func toolTip(for node: SideNode) -> String? {
        if node.kind == .index {
            let index = node.index ?? [:]
            return [node.name, IndexPanelController.keysText(index), IndexPanelController.optionsText(index)]
                .filter { !$0.isEmpty }.joined(separator: "\n")
        }
        guard node.kind == .collection else { return nil }
        guard let figures = stats[node.key] else { return node.name }
        return Self.statsText(name: node.name, figures)
    }

    /// Reads the collections of a database again, and their figures.
    /// Lists the indexes of a collection again, if its node is open or was loaded.
    func reloadIndexes(connection: String, database: String, collection: String) {
        guard let node = roots.first(where: { $0.id == connection })?.children?.first(where: { $0.name == database })?
            .children?.first(where: { $0.name == collection }), node.children != nil else { return }
        node.children = nil
        outline.reloadItem(node, reloadChildren: true)
        if outline.isItemExpanded(node) || expanded.contains(node.key) {
            outline.collapseItem(node)
            outline.expandItem(node)
        }
    }

    /// Redraws the connection rows: their agent icon follows the MCP server.
    func refreshAgentLook() {
        let rows = IndexSet(roots.map { outline.row(forItem: $0) }.filter { $0 >= 0 })
        guard !rows.isEmpty else { return }
        outline.reloadData(forRowIndexes: rows, columnIndexes: IndexSet(integer: 0))
    }

    /// Opens the connection's row and selects the database named `database`.
    func reveal(connection: String, database: String) {
        if let root = roots.first(where: { $0.id == connection }) { outline.expandItem(root) }
        select("d:\(connection)\u{1e}\(database)")
        if outline.selectedRow >= 0 { outline.scrollRowToVisible(outline.selectedRow) }
    }

    func reloadDatabase(connection: String, database: String) {
        guard let node = roots.first(where: { $0.id == connection })?.children?.first(where: { $0.name == database }) else { return }
        statsAsked.remove(node.key)
        // The selected collection is selected again once the database has listed its collections.
        if let selected = outline.item(atRow: outline.selectedRow) as? SideNode, selected.kind == .collection,
           selected.connectionId == connection, selected.database == database {
            reselectAfterReload = selected.key
            selectedKey = selected.key
        }
        suppressSelection = true
        defer { suppressSelection = false }
        node.children = nil
        outline.reloadItem(node, reloadChildren: true)
        if outline.isItemExpanded(node) || expanded.contains(node.key) {
            outline.collapseItem(node)
            outline.expandItem(node)
        }
    }

    static func statsText(name: String, _ figures: [String: Double]) -> String {
        let bytes = { (value: Double?) in ByteCountFormatter.string(fromByteCount: Int64(value ?? 0), countStyle: .file) }
        let count = Int(figures["count"] ?? 0)
        var lines = [name, countText(count, one: String(localized: "document"), many: String(localized: "documents"))]
        let average = count > 0 ? (figures["size"] ?? 0) / Double(count) : 0
        lines.append(String(localized: "Données : \(bytes(figures["size"])) (moyenne \(bytes(average)) par document)"))
        lines.append(String(localized: "Stockage : \(bytes(figures["storageSize"]))"))
        let indexes = Int(figures["nindexes"] ?? 0)
        lines.append(String(localized: "Index : \(indexes) · \(bytes(figures["totalIndexSize"]))"))
        return lines.joined(separator: "\n")
    }

    // MARK: - Context menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let row = outline.clickedRow
        guard row >= 0, let node = outline.item(atRow: row) as? SideNode else { return }
        let chosen = outline.selectedRowIndexes.contains(row) ? selectedCollections() : []
        if chosen.count > 1 {
            let copyItem = NSMenuItem(
                title: String(localized: "Copier les \(chosen.count) collections"), action: #selector(copy(_:)), keyEquivalent: "c"
            )
            copyItem.target = self
            menu.addItem(copyItem)
            let names = NSMenuItem(title: String(localized: "Copier les noms"), action: #selector(copyClicked(_:)), keyEquivalent: "")
            names.target = self
            names.representedObject = chosen.map(\.name).joined(separator: "\n")
            menu.addItem(names)
            return
        }
        fill(menu, for: node)
    }

    /// The context menu of one node.
    func fill(_ menu: NSMenu, for node: SideNode) {
        let writable = !isReadOnly(node.connectionId)
        let connectionName = roots.first { $0.id == node.connectionId }?.name ?? ""
        func add(_ title: String, _ action: SideAction, enabled: Bool = true, toolTip: String? = nil) {
            let item = NSMenuItem(title: title, action: enabled ? #selector(menuAction(_:)) : nil, keyEquivalent: "")
            item.target = self
            item.representedObject = MenuTarget(action: action, node: node)
            item.isEnabled = enabled
            item.toolTip = toolTip
            menu.addItem(item)
        }
        /// A destructive item: greyed, with where to allow it, while the Settings forbid destructive operations.
        func addDestructive(_ title: String, _ action: SideAction) {
            let allowed = AppSettings.allowDestructive
            add(title, action, enabled: writable && allowed, toolTip: allowed ? nil : String(localized: "Activer dans Réglages › Sécurité"))
        }
        func copy(_ title: String, _ text: String) {
            let item = NSMenuItem(title: title, action: #selector(copyClicked(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = text
            menu.addItem(item)
        }
        switch node.kind {
        case .connection:
            add(String(localized: "Rafraîchir les bases"), .refreshDatabases)
            add(String(localized: "Tout rafraîchir"), .refreshAll)
            add(String(localized: "Nouvelle base…"), .createDatabase, enabled: writable)
            add(String(localized: "Modifier la connexion…"), .editConnection)
            add(String(localized: "Exposer aux agents (MCP)…"), .exposeToAgents)
            let colors = NSMenu()
            for preset in favoriteColorPresets {
                let item = NSMenuItem(title: preset.title, action: #selector(menuAction(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = MenuTarget(action: .setColor(preset.hex), node: node)
                item.state = node.color == preset.hex ? .on : .off
                if let color = favoriteColor(preset.hex) { item.image = Self.swatch(color) }
                colors.addItem(item)
            }
            let colorItem = NSMenuItem(title: String(localized: "Couleur"), action: nil, keyEquivalent: "")
            colorItem.submenu = colors
            menu.addItem(colorItem)
            menu.addItem(.separator())
            add(String(localized: "Reconnecter"), .reconnect)
            add(String(localized: "Déconnecter"), .disconnect)
            add(String(localized: "Déconnecter les autres"), .disconnectOthers, enabled: roots.count > 1)
            add(String(localized: "Tout déconnecter"), .disconnectAll)
        case .database:
            let refresh = NSMenuItem(title: String(localized: "Rafraîchir les collections"), action: #selector(refreshClicked(_:)), keyEquivalent: "")
            refresh.target = self
            refresh.representedObject = node
            menu.addItem(refresh)
            add(String(localized: "Nouvelle collection…"), .createCollection, enabled: writable)
            add(String(localized: "Exporter la base…"), .exportDatabase)
            add(String(localized: "Importer…"), .importDatabase, enabled: writable)
            add(String(localized: "Ouvrir une console"), .openConsole)
            copy(String(localized: "Copier le nom"), node.name)
            pasteItem(node, writable: writable)
            menu.addItem(.separator())
            let exposure = AgentExposureStore.shared.exposure(node.connectionId)
            let exposed = exposure?.collections[node.name]?.count ?? 0
            let whole = exposed > 0 && exposed >= (exposure?.known[node.name]?.count ?? 0)
            add(whole ? String(localized: "Ne plus exposer la base aux agents (MCP)") : String(localized: "Exposer toute la base aux agents (MCP)"),
                .exposeDatabase(!whole))
            add(String(localized: "Choisir les collections exposées…"), .exposeToAgents)
            menu.addItem(.separator())
            addDestructive(String(localized: "Supprimer la base…"), .dropDatabase)
            menu.addItem(.separator())
            add(String(localized: "Déconnecter « \(connectionName) »"), .disconnect)
        case .collection:
            add(String(localized: "Ouvrir"), .open)
            add(String(localized: "Ouvrir dans un nouvel onglet"), .openInTab)
            add(String(localized: "Ouvrir avec une taille de page…"), .openWithPageSize)
            add(String(localized: "Ouvrir l’éditeur d’agrégation"), .openAggregation)
            add(String(localized: "Ouvrir une console"), .openConsole)
            menu.addItem(.separator())
            add(String(localized: "Statistiques de la collection…"), .collectionStats)
            add(String(localized: "Index…"), .showIndexes)
            add(String(localized: "Analyser le schéma…"), .analyzeSchema)
            add(String(localized: "Exporter…"), .exportCollection)
            add(String(localized: "Importer…"), .importCollection, enabled: writable)
            add(String(localized: "Rafraîchir"), .refreshCollection)
            let exposed = node.database.map { AgentExposureStore.shared.exposure(node.connectionId)?.collections[$0]?.contains(node.name) ?? false } ?? false
            add(String(localized: "Exposée aux agents (MCP)"), .exposeCollection(!exposed))
            menu.items.last?.state = exposed ? .on : .off
            menu.addItem(.separator())
            let copyItem = NSMenuItem(title: String(localized: "Copier la collection"), action: #selector(copyClickedCollection(_:)), keyEquivalent: "c")
            copyItem.target = self
            copyItem.representedObject = node
            menu.addItem(copyItem)
            pasteItem(node, writable: writable)
            copy(String(localized: "Copier le nom"), node.name)
            copy(String(localized: "Copier « db.getCollection(…) »"), "db.getSiblingDB(\(Self.quoted(node.database ?? ""))).getCollection(\(Self.quoted(node.name)))")
            menu.addItem(.separator())
            add(String(localized: "Renommer…"), .renameCollection, enabled: writable)
            add(String(localized: "Dupliquer la collection…"), .duplicateCollection, enabled: writable)
            addDestructive(String(localized: "Vider la collection…"), .emptyCollection)
            addDestructive(String(localized: "Supprimer la collection…"), .dropCollection)
            menu.addItem(.separator())
            add(String(localized: "Déconnecter « \(connectionName) »"), .disconnect)
        case .index:
            if let collection = outline.parent(forItem: node) as? SideNode {
                let item = NSMenuItem(title: String(localized: "Index de la collection…"), action: #selector(menuAction(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = MenuTarget(action: .showIndexes, node: collection)
                menu.addItem(item)
                menu.addItem(.separator())
            }
            copy(String(localized: "Copier le nom"), node.name)
            copy(String(localized: "Copier la définition"), IndexPanelController.keysText(node.index ?? [:]))
            return
        }
        if !writable, node.kind != .connection {
            let note = NSMenuItem(title: String(localized: "Connexion en lecture seule"), action: nil, keyEquivalent: "")
            note.isEnabled = false
            menu.addItem(.separator())
            menu.addItem(note)
        }
    }

    private func pasteItem(_ node: SideNode, writable: Bool) {
        guard let menu = outline.menu else { return }
        let enabled = writable && canPasteCollections()
        let item = NSMenuItem(
            title: String(localized: "Coller les collections"), action: enabled ? #selector(pasteClicked(_:)) : nil, keyEquivalent: "v"
        )
        item.target = self
        item.representedObject = node
        item.isEnabled = enabled
        menu.addItem(item)
    }

    @objc private func copyClickedCollection(_ sender: NSMenuItem) {
        guard let node = sender.representedObject as? SideNode else { return }
        onCopyCollections(node.connectionId, node.database ?? "", [node.name])
    }

    @objc private func pasteClicked(_ sender: NSMenuItem) {
        guard let node = sender.representedObject as? SideNode, let database = Self.pasteDatabase(node) else { return }
        onPasteCollections(node.connectionId, database)
    }

    // MARK: - Copy and paste

    /// The selected collections, in sidebar order (all of one database).
    private func selectedCollections() -> [SideNode] {
        outline.selectedRowIndexes.compactMap { outline.item(atRow: $0) as? SideNode }.filter { $0.kind == .collection }
    }

    private static func pasteDatabase(_ node: SideNode) -> String? {
        switch node.kind {
        case .database: return node.name
        case .collection: return node.database
        default: return nil
        }
    }

    private var pasteTarget: SideNode? {
        guard outline.selectedRowIndexes.count == 1, let node = outline.item(atRow: outline.selectedRow) as? SideNode,
              Self.pasteDatabase(node) != nil else { return nil }
        return node
    }

    /// ⌘C: the selected collections; on a connection or a database, its name as text.
    @objc func copy(_ sender: Any?) {
        let collections = selectedCollections()
        if let first = collections.first {
            onCopyCollections(first.connectionId, first.database ?? "", collections.map(\.name))
        } else if let node = outline.item(atRow: outline.selectedRow) as? SideNode {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(node.name, forType: .string)
        }
    }

    /// ⌘V on a database or a collection: the copied collections go into that database.
    @objc func paste(_ sender: Any?) {
        guard let node = pasteTarget, let database = Self.pasteDatabase(node) else { return NSSound.beep() }
        onPasteCollections(node.connectionId, database)
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(copy(_:)):
            return outline.selectedRow >= 0
        case #selector(paste(_:)):
            guard let node = pasteTarget else { return false }
            return !isReadOnly(node.connectionId) && canPasteCollections()
        default:
            return true
        }
    }

    /// A small round color sample for the color menu.
    private static func swatch(_ color: NSColor) -> NSImage {
        NSImage(size: NSSize(width: 12, height: 12), flipped: false) { rect in
            color.setFill()
            NSBezierPath(ovalIn: rect.insetBy(dx: 1, dy: 1)).fill()
            return true
        }
    }

    private static func quoted(_ text: String) -> String {
        let data = try? JSONSerialization.data(withJSONObject: [text], options: [.withoutEscapingSlashes])
        let array = data.flatMap { String(data: $0, encoding: .utf8) } ?? "[\"\"]"
        return String(array.dropFirst().dropLast())
    }

    private final class MenuTarget {
        let action: SideAction
        let node: SideNode
        init(action: SideAction, node: SideNode) {
            self.action = action
            self.node = node
        }
    }

    @objc private func menuAction(_ sender: NSMenuItem) {
        guard let target = sender.representedObject as? MenuTarget else { return }
        onAction(target.action, target.node)
    }

    @objc private func refreshClicked(_ sender: NSMenuItem) {
        guard let node = sender.representedObject as? SideNode else { return }
        reloadDatabase(connection: node.connectionId, database: node.name)
    }

    @objc private func copyClicked(_ sender: NSMenuItem) {
        guard let text = sender.representedObject as? String else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private func captureExpanded() {
        for row in 0..<outline.numberOfRows {
            guard let node = outline.item(atRow: row) as? SideNode, outline.isItemExpanded(node) else { continue }
            expanded.insert(node.key)
        }
    }

    private func restore(_ nodes: [SideNode]) {
        for node in nodes {
            if expanded.contains(node.key) {
                outline.expandItem(node)
            }
            if let children = node.children {
                restore(children)
            }
        }
    }

    private func select(_ key: String?) {
        guard let key else { return }
        for row in 0..<outline.numberOfRows {
            guard let node = outline.item(atRow: row) as? SideNode, node.key == key else { continue }
            outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            return
        }
    }

    private func treeCell(in outlineView: NSOutlineView, kind: SideKind) -> TreeCell {
        let id = NSUserInterfaceItemIdentifier("side-\(kind)")
        if let cell = outlineView.makeView(withIdentifier: id, owner: nil) as? TreeCell {
            return cell
        }
        let cell = TreeCell()
        cell.identifier = id
        return cell
    }
}

private final class TreeCell: NSTableCellView {
    let icon = NSImageView()
    let dot = NSView()
    let label = NSTextField(labelWithString: "")
    let count = NSTextField(labelWithString: "")
    /// After a connection's name: exposed to agents, approved, or being read.
    let agentIcon = NSImageView()
    /// The PROD capsule after a connection's name (its row says « production » to VoiceOver).
    private let prodBadge = ProdBadge()
    var showsProduction = false {
        didSet { prodBadge.isHidden = !showsProduction }
    }
    private var colors: (label: NSColor?, icon: NSColor?, count: NSColor?) = (nil, nil, nil)

    /// Keeps the colors just set, then shows them, or white on the selection: a connection's color on the
    /// selection's accent can be blue on blue.
    func rememberColors() {
        colors = (label.textColor, icon.contentTintColor, .tertiaryLabelColor)
        applyColors()
    }

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet { applyColors() }
    }

    private func applyColors() {
        let selected = backgroundStyle == .emphasized
        label.textColor = selected ? .alternateSelectedControlTextColor : colors.label
        icon.contentTintColor = selected ? .alternateSelectedControlTextColor : colors.icon
        count.textColor = selected ? NSColor.alternateSelectedControlTextColor.withAlphaComponent(0.75) : colors.count
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        count.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
        count.textColor = .tertiaryLabelColor
        count.alignment = .right
        count.setContentHuggingPriority(.required, for: .horizontal)
        count.setContentCompressionResistancePriority(.required, for: .horizontal)
        count.setAccessibilityElement(false)
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.imageScaling = .scaleProportionallyDown
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 4
        dot.translatesAutoresizingMaskIntoConstraints = false
        label.lineBreakMode = .byTruncatingTail
        label.translatesAutoresizingMaskIntoConstraints = false
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        prodBadge.isHidden = true
        prodBadge.setAccessibilityElement(false)
        agentIcon.isHidden = true
        agentIcon.imageScaling = .scaleProportionallyDown
        agentIcon.setContentHuggingPriority(.required, for: .horizontal)
        agentIcon.setAccessibilityElement(false)
        let row = NSStackView(views: [icon, dot, label, prodBadge, agentIcon, count])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 6
        row.detachesHiddenViews = true
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        textField = label
        icon.setAccessibilityElement(false)
        dot.setAccessibilityElement(false)
        label.setAccessibilityElement(false)
        NSLayoutConstraint.activate([
            icon.widthAnchor.constraint(equalToConstant: 16),
            icon.heightAnchor.constraint(equalToConstant: 16),
            dot.widthAnchor.constraint(equalToConstant: 8),
            dot.heightAnchor.constraint(equalToConstant: 8),
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

private func symbol(_ name: String, pointSize: CGFloat) -> NSImage? {
    let config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .regular)
    return NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(config)
}

func reusedCell(in table: NSTableView, identifier: String) -> NSTableCellView {
    let id = NSUserInterfaceItemIdentifier(identifier)
    if let cell = table.makeView(withIdentifier: id, owner: nil) as? NSTableCellView {
        return cell
    }
    let cell = NSTableCellView()
    cell.identifier = id
    let field = NSTextField(labelWithString: "")
    field.lineBreakMode = .byTruncatingTail
    field.font = .systemFont(ofSize: 13, weight: .regular)
    field.translatesAutoresizingMaskIntoConstraints = false
    cell.addSubview(field)
    cell.textField = field
    NSLayoutConstraint.activate([
        field.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4),
        field.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
        field.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
    ])
    return cell
}

private func pin(_ child: NSView, to parent: NSView) {
    child.translatesAutoresizingMaskIntoConstraints = false
    parent.addSubview(child)
    NSLayoutConstraint.activate([
        child.topAnchor.constraint(equalTo: parent.topAnchor),
        child.leadingAnchor.constraint(equalTo: parent.leadingAnchor),
        child.trailingAnchor.constraint(equalTo: parent.trailingAnchor),
        child.bottomAnchor.constraint(equalTo: parent.bottomAnchor),
    ])
}
