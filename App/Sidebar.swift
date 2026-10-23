import AppKit

enum SideKind {
    case folder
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
    var children: [SideNode]?

    init(kind: SideKind, id: String, name: String, connectionId: String, database: String? = nil, color: String? = nil) {
        self.kind = kind
        self.id = id
        self.name = name
        self.connectionId = connectionId
        self.database = database
        self.color = color
    }

    var key: String {
        switch kind {
        case .folder: return "f:\(id)"
        case .connection: return "c:\(id)"
        case .database: return "d:\(connectionId)\u{1e}\(name)"
        case .collection: return "l:\(connectionId)\u{1e}\(database ?? "")\u{1e}\(name)"
        }
    }
}

final class SidebarView: NSView, NSOutlineViewDataSource, NSOutlineViewDelegate {
    var onSelectConnection: (String) -> Void = { _ in }
    var onNeedDatabases: (String) -> Void = { _ in }
    var onOpenDatabase: (String, String, @escaping ([String]?) -> Void) -> Void = { _, _, done in done([]) }
    var onSelectCollection: (String, String, String) -> Void = { _, _, _ in }
    var onOpenCollection: (String, String, String) -> Void = { _, _, _ in }

    private let outline = NSOutlineView()
    private var roots: [SideNode] = []
    private var expanded: Set<String> = []
    private var selectedKey: String?
    private var openIds: Set<String> = []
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
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func show(
        folders: [FavoriteFolder],
        favorites: [Favorite],
        openIds: Set<String>,
        databases: [String: [String]]
    ) {
        if let node = outline.item(atRow: outline.selectedRow) as? SideNode {
            selectedKey = node.key
        }
        captureExpanded()
        seenOpen.formIntersection(openIds)
        for id in openIds where !seenOpen.contains(id) {
            expanded.insert("c:\(id)")
            var folder = favorites.first { $0.id == id }?.folderId
            var guardCount = 0
            while let folderId = folder, guardCount < 20 {
                expanded.insert("f:\(folderId)")
                folder = folders.first { $0.id == folderId }?.parentId
                guardCount += 1
            }
            seenOpen.insert(id)
        }
        generation += 1
        suppressSelection = true
        self.openIds = openIds
        roots = nodes(parent: nil, folders: folders, favorites: favorites, databases: databases)
        outline.reloadData()
        restore(roots)
        select(selectedKey)
        suppressSelection = false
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
        case .folder: return true
        case .connection: return openIds.contains(node.id)
        case .database: return true
        case .collection: return false
        }
    }

    func outlineView(_ outlineView: NSOutlineView, heightOfRowByItem item: Any) -> CGFloat {
        guard let node = item as? SideNode else { return 24 }
        switch node.kind {
        case .folder, .connection: return 28
        case .database, .collection: return 24
        }
    }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let node = item as? SideNode else { return nil }
        let cell = treeCell(in: outlineView, kind: node.kind)
        cell.label.stringValue = node.name
        switch node.kind {
        case .folder:
            cell.label.font = .systemFont(ofSize: 13, weight: .regular)
            cell.label.textColor = .labelColor
            cell.icon.image = symbol("folder", pointSize: 13)
            cell.icon.contentTintColor = .secondaryLabelColor
            cell.dot.isHidden = true
        case .connection:
            cell.label.font = .systemFont(ofSize: 13, weight: .semibold)
            cell.icon.image = symbol("server.rack", pointSize: 13)
            let open = openIds.contains(node.id)
            if let tint = favoriteColor(node.color) {
                cell.label.textColor = open ? tint : tint.withAlphaComponent(0.55)
                cell.icon.contentTintColor = open ? tint : tint.withAlphaComponent(0.55)
                cell.dot.isHidden = false
                cell.dot.layer?.backgroundColor = open ? tint.cgColor : NSColor.clear.cgColor
                cell.dot.layer?.borderColor = tint.cgColor
                cell.dot.layer?.borderWidth = open ? 0 : 1
            } else {
                cell.label.textColor = open ? .labelColor : .secondaryLabelColor
                cell.icon.contentTintColor = open ? .secondaryLabelColor : .tertiaryLabelColor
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
        case .folder:
            return "Dossier, \(node.name)"
        case .connection:
            let state = openIds.contains(node.id) ? "ouverte" : "fermée"
            return "Connexion \(node.name), \(state)"
        case .database:
            return "Base de données, \(node.name)"
        case .collection:
            return "Collection, \(node.name)"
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
        case .connection where openIds.contains(node.id):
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

    private func nodes(
        parent: String?,
        folders: [FavoriteFolder],
        favorites: [Favorite],
        databases: [String: [String]]
    ) -> [SideNode] {
        var rows: [SideNode] = []
        for folder in folders.filter({ $0.parentId == parent }).sorted(by: { $0.name.localizedStandardCompare($1.name) == .orderedAscending }) {
            let children = nodes(parent: folder.id, folders: folders, favorites: favorites, databases: databases)
            let node = SideNode(kind: .folder, id: folder.id, name: folder.name, connectionId: "")
            node.children = children
            rows.append(node)
        }
        let here = favorites
            .filter { $0.folderId == parent }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        for favorite in here {
            let node = SideNode(kind: .connection, id: favorite.id, name: favorite.name, connectionId: favorite.id, color: favorite.color)
            if let names = databases[favorite.id] {
                node.children = names.map {
                    SideNode(kind: .database, id: $0, name: $0, connectionId: favorite.id, database: $0)
                }
            }
            rows.append(node)
        }
        return rows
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
