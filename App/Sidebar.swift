import AppKit

enum SideKind {
    case connection
    case database
    case collection
}

final class SideNode: NSObject {
    let kind: SideKind
    let id: String
    let name: String
    let connectionId: String
    let database: String?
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
        }
    }
}

final class SidebarView: NSView, NSOutlineViewDataSource, NSOutlineViewDelegate {
    var onSelectConnection: (String) -> Void = { _ in }
    var onOpenConnection: () -> Void = {}
    var onNeedDatabases: (String) -> Void = { _ in }
    var onOpenDatabase: (String, String, @escaping ([String]?) -> Void) -> Void = { _, _, done in done([]) }
    var onSelectCollection: (String, String, String) -> Void = { _, _, _ in }
    var onOpenCollection: (String, String, String) -> Void = { _, _, _ in }

    private let outline = NSOutlineView()
    private let emptyState = NSStackView()
    private var roots: [SideNode] = []
    private var expanded: Set<String> = []
    private var selectedKey: String?
    private var selectedConnection: String?
    private var seenOpen: Set<String> = []
    private var generation = 0
    private var suppressSelection = false
    private var pendingClick: Timer?
    private var openedCollectionAt: Date?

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
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.documentView = outline
        pin(scroll, to: self)

        let emptyLabel = NSTextField(labelWithString: String(localized: "Aucune connexion ouverte"))
        emptyLabel.font = .systemFont(ofSize: 13, weight: .regular)
        emptyLabel.textColor = .secondaryLabelColor
        let emptyButton = NSButton(title: String(localized: "Ouvrir une connexion…"), target: self, action: #selector(openConnectionClicked))
        emptyButton.bezelStyle = .rounded
        emptyButton.font = .systemFont(ofSize: 12, weight: .regular)
        emptyState.setViews([emptyLabel, emptyButton], in: .center)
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
    }

    @objc private func openConnectionClicked() {
        onOpenConnection()
    }

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        if item == nil { return roots.count }
        return (item as? SideNode)?.children?.count ?? 0
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        if item == nil { return roots[index] }
        return (item as! SideNode).children![index]
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        guard let node = item as? SideNode else { return false }
        switch node.kind {
        case .connection: return true
        case .database: return true
        case .collection: return false
        }
    }

    func outlineView(_ outlineView: NSOutlineView, heightOfRowByItem item: Any) -> CGFloat {
        guard let node = item as? SideNode else { return 24 }
        switch node.kind {
        case .connection: return 28
        case .database, .collection: return 24
        }
    }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let node = item as? SideNode else { return nil }
        let cell = treeCell(in: outlineView, kind: node.kind)
        cell.label.stringValue = node.name
        switch node.kind {
        case .connection:
            cell.label.font = .systemFont(ofSize: 13, weight: .semibold)
            cell.label.stringValue = node.production ? String(localized: "\(node.name) · PROD") : node.name
            cell.icon.image = symbol("server.rack", pointSize: 13)
            if let tint = favoriteColor(node.color) {
                cell.label.textColor = tint
                cell.icon.contentTintColor = tint
                cell.dot.isHidden = false
                cell.dot.layer?.backgroundColor = tint.cgColor
                cell.dot.layer?.borderWidth = 0
            } else {
                cell.label.textColor = .labelColor
                cell.icon.contentTintColor = .secondaryLabelColor
                cell.dot.isHidden = true
            }
        case .database:
            cell.label.font = .systemFont(ofSize: 13, weight: .regular)
            cell.label.textColor = .labelColor
            cell.icon.image = symbol("cylinder.split.1x2", pointSize: 12)
            cell.icon.contentTintColor = .secondaryLabelColor
            cell.dot.isHidden = true
        case .collection:
            cell.label.font = .systemFont(ofSize: 12, weight: .regular)
            cell.label.textColor = .secondaryLabelColor
            cell.icon.image = symbol("tablecells", pointSize: 12)
            cell.icon.contentTintColor = .tertiaryLabelColor
            cell.dot.isHidden = true
        }
        cell.setAccessibilityElement(true)
        cell.setAccessibilityRole(.row)
        cell.setAccessibilityLabel(sideAccessibilityLabel(node))
        return cell
    }

    private func sideAccessibilityLabel(_ node: SideNode) -> String {
        switch node.kind {
        case .connection:
            return String(localized: "Connexion \(node.name)")
        case .database:
            return String(localized: "Base de données, \(node.name)")
        case .collection:
            return String(localized: "Collection, \(node.name)")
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
            }
        default:
            break
        }
    }

    func outlineViewItemDidCollapse(_ notification: Notification) {
        guard let node = notification.userInfo?["NSObject"] as? SideNode else { return }
        expanded.remove(node.key)
    }

    func outlineViewSelectionDidChange(_ notification: Notification) {
        pendingClick?.invalidate()
        guard !suppressSelection, let node = outline.item(atRow: outline.selectedRow) as? SideNode else { return }
        switch node.kind {
        case .connection:
            outline.expandItem(node)
            onSelectConnection(node.id)
        case .collection:
            if let openedCollectionAt, Date().timeIntervalSince(openedCollectionAt) < 0.4 { break }
            let connection = node.connectionId
            let database = node.database ?? ""
            let name = node.name
            pendingClick = Timer.scheduledTimer(withTimeInterval: NSEvent.doubleClickInterval, repeats: false) { [weak self] _ in
                self?.onSelectCollection(connection, database, name)
            }
        default:
            break
        }
    }

    @objc private func collectionDoubleClicked() {
        pendingClick?.invalidate()
        openedCollectionAt = Date()
        let row = outline.clickedRow
        guard row >= 0, let node = outline.item(atRow: row) as? SideNode else { return }
        if node.kind == .collection {
            onOpenCollection(node.connectionId, node.database ?? "", node.name)
            return
        }
        guard outline.isExpandable(node) else { return }
        if outline.isItemExpanded(node) {
            outline.collapseItem(node)
        } else {
            outline.expandItem(node)
        }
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

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.imageScaling = .scaleProportionallyDown
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 4
        dot.translatesAutoresizingMaskIntoConstraints = false
        label.lineBreakMode = .byTruncatingTail
        label.translatesAutoresizingMaskIntoConstraints = false
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let row = NSStackView(views: [icon, dot, label])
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
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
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
