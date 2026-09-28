import AppKit

final class ResultsTable: NSView, NSTableViewDataSource, NSTableViewDelegate {
    private let table = NSTableView()
    private var documents: [[String: Any]] = []
    private var keys: [String] = []

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        table.dataSource = self
        table.delegate = self
        table.usesAlternatingRowBackgroundColors = true
        table.columnAutoresizingStyle = .noColumnAutoresizing
        table.rowHeight = 22
        table.style = .fullWidth

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.documentView = table
        pin(scroll, to: self)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func show(documents: [[String: Any]]) {
        self.documents = documents
        keys = columnKeys(in: documents)
        table.tableColumns.forEach { table.removeTableColumn($0) }
        for key in keys {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(key))
            column.title = key
            column.width = key == "_id" ? 220 : 160
            column.minWidth = 80
            table.addTableColumn(column)
        }
        table.reloadData()
    }

    func numberOfRows(in tableView: NSTableView) -> Int {
        documents.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let key = tableColumn?.identifier.rawValue, documents.indices.contains(row) else { return nil }
        let cell = reusedCell(in: tableView, identifier: key)
        cell.textField?.stringValue = cellText(documents[row][key])
        return cell
    }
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

func columnKeys(in documents: [[String: Any]]) -> [String] {
    var keys = Set<String>()
    for document in documents {
        keys.formUnion(document.keys)
    }
    var ordered = keys.sorted()
    if let index = ordered.firstIndex(of: "_id") {
        ordered.remove(at: index)
        ordered.insert("_id", at: 0)
    }
    return ordered
}

func cellText(_ value: Any?) -> String {
    guard let value else { return "" }
    if value is NSNull { return "null" }
    if let text = value as? String { return text }
    if let number = value as? NSNumber {
        if CFGetTypeID(number) == CFBooleanGetTypeID() {
            return number.boolValue ? "true" : "false"
        }
        return number.stringValue
    }
    guard JSONSerialization.isValidJSONObject(value),
          let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]),
          let text = String(data: data, encoding: .utf8) else { return "" }
    if text.count <= 80 { return text }
    return String(text.prefix(77)) + "…"
}
