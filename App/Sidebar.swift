import AppKit

final class SidebarNode: NSObject {
    let name: String
    let database: String
    let isDatabase: Bool
    var collections: [SidebarNode]?

    init(name: String, database: String, isDatabase: Bool) {
        self.name = name
        self.database = database
        self.isDatabase = isDatabase
    }
}

final class SidebarView: NSView, NSOutlineViewDataSource, NSOutlineViewDelegate {
    var onOpenDatabase: (String, @escaping ([String]?) -> Void) -> Void = { _, done in done([]) }
    var onSelectCollection: (String, String) -> Void = { _, _ in }

    private let outline = NSOutlineView()
    private var databases: [SidebarNode] = []
    private var loading: Set<String> = []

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
        outline.rowHeight = 22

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

    func setDatabases(_ names: [String]) {
        databases = names.map { SidebarNode(name: $0, database: $0, isDatabase: true) }
        loading.removeAll()
        outline.reloadData()
    }

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        if item == nil { return databases.count }
        return (item as? SidebarNode)?.collections?.count ?? 0
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        if item == nil { return databases[index] }
        return (item as! SidebarNode).collections![index]
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        (item as? SidebarNode)?.isDatabase == true
    }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        let node = item as! SidebarNode
        let cell = reusedCell(in: outlineView, identifier: "name")
        cell.textField?.stringValue = node.name
        return cell
    }

    func outlineViewItemWillExpand(_ notification: Notification) {
        guard let node = notification.userInfo?["NSObject"] as? SidebarNode,
              node.isDatabase,
              node.collections == nil,
              !loading.contains(node.name) else { return }
        loading.insert(node.name)
        onOpenDatabase(node.name) { [weak self] names in
            guard let self else { return }
            self.loading.remove(node.name)
            guard let names else { return }
            node.collections = names.map {
                SidebarNode(name: $0, database: node.name, isDatabase: false)
            }
            self.outline.reloadItem(node, reloadChildren: true)
            self.outline.expandItem(node)
        }
    }

    func outlineViewSelectionDidChange(_ notification: Notification) {
        guard let node = outline.item(atRow: outline.selectedRow) as? SidebarNode, !node.isDatabase else { return }
        onSelectCollection(node.database, node.name)
    }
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
    field.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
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
