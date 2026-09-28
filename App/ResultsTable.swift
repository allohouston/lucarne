import AppKit

struct DocumentUpdate {
    var id: Any
    var set: [String: Any]
    var unset: [String: String]
}

final class ResultsTable: NSView, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate {
    var onOpenValue: ((Int, String) -> Void)?
    var onSelection: ((Int) -> Void)?
    private let table = DragTable()
    private var documents: [[String: Any]] = []
    private var keys: [String] = []
    private var edits: [String: String] = [:]

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(openClicked)
        table.usesAlternatingRowBackgroundColors = true
        table.columnAutoresizingStyle = .noColumnAutoresizing
        table.rowHeight = 22
        table.style = .fullWidth
        table.verticalMotionCanBeginDrag = true
        table.setDraggingSourceOperationMask(.copy, forLocal: true)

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
        edits = [:]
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
        onSelection?(0)
    }

    func document(at row: Int) -> [String: Any]? {
        documents.indices.contains(row) ? documents[row] : nil
    }

    func selectedDocument() -> [String: Any]? {
        document(at: table.selectedRow)
    }

    func snapshot() -> [[String: Any]] {
        documents
    }

    func pendingUpdate() -> DocumentUpdate? {
        var rows = Set<Int>()
        for key in edits.keys {
            let head = key.split(separator: "\u{1e}", maxSplits: 1).first.map(String.init) ?? ""
            if let row = Int(head) { rows.insert(row) }
        }
        let selected = table.selectedRow
        guard let row = rows.contains(selected) ? selected : rows.sorted().first,
              let document = document(at: row),
              let id = document["_id"] else { return nil }
        var set: [String: Any] = [:]
        var unset: [String: String] = [:]
        for (key, text) in edits where key.hasPrefix("\(row)\u{1e}") {
            let field = String(key.dropFirst("\(row)\u{1e}".count))
            guard field != "_id" else { continue }
            if text.isEmpty {
                unset[field] = ""
            } else {
                set[field] = parsedEdit(text, original: document[field])
            }
        }
        if set.isEmpty && unset.isEmpty { return nil }
        return DocumentUpdate(id: id, set: set, unset: unset)
    }

    func copySelectedRow() -> Bool {
        guard let document = selectedDocument() else { return false }
        let text = prettyJSON(document)
        guard !text.isEmpty else { return false }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        return true
    }

    func numberOfRows(in tableView: NSTableView) -> Int {
        documents.count
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        onSelection?(table.selectedRowIndexes.count)
    }

    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
        let column = (tableView as? DragTable)?.pressedColumn ?? -1
        guard column >= 0, column < tableView.tableColumns.count else { return nil }
        let key = tableView.tableColumns[column].identifier.rawValue
        return fieldPasteboardItem(key: key, value: document(at: row)?[key] ?? NSNull())
    }

    func tableView(
        _ tableView: NSTableView,
        draggingSession session: NSDraggingSession,
        willBeginAt screenPoint: NSPoint,
        forRowIndexes rowIndexes: IndexSet
    ) {
        guard let row = rowIndexes.first else { return }
        let column = (tableView as? DragTable)?.pressedColumn ?? -1
        guard column >= 0, column < tableView.tableColumns.count else { return }
        let key = tableView.tableColumns[column].identifier.rawValue
        let label = "\(key) = \(cellText(document(at: row)?[key], truncate: true))"
        let image = fieldDragImage(label)
        session.enumerateDraggingItems(options: [], for: nil, classes: [NSPasteboardItem.self], searchOptions: [:]) { item, _, _ in
            item.setDraggingFrame(NSRect(origin: .zero, size: image.size), contents: image)
        }
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let key = tableColumn?.identifier.rawValue, let document = document(at: row) else { return nil }
        let cell = resultCell(in: tableView)
        let editKey = "\(row)\u{1e}\(key)"
        let value = document[key]
        cell.textField?.stringValue = edits[editKey] ?? cellText(value, truncate: false)
        cell.textField?.isEditable = key != "_id" && isScalar(value)
        cell.textField?.isSelectable = true
        cell.textField?.identifier = NSUserInterfaceItemIdentifier(editKey)
        return cell
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        guard let field = notification.object as? NSTextField,
              let raw = field.identifier?.rawValue else { return }
        let parts = raw.split(separator: "\u{1e}", maxSplits: 1).map(String.init)
        guard parts.count == 2, let row = Int(parts[0]), let document = document(at: row) else { return }
        if NSApp.currentEvent?.keyCode == 53 {
            edits.removeValue(forKey: raw)
            field.stringValue = cellText(document[parts[1]], truncate: false)
            return
        }
        let original = cellText(document[parts[1]], truncate: false)
        if field.stringValue == original {
            edits.removeValue(forKey: raw)
        } else {
            edits[raw] = field.stringValue
        }
    }

    @objc private func openClicked() {
        let row = table.clickedRow
        let column = table.clickedColumn
        guard row >= 0, column >= 0, column < table.tableColumns.count else { return }
        let key = table.tableColumns[column].identifier.rawValue
        guard key != "_id", let value = document(at: row)?[key] else { return }
        if isScalar(value) {
            table.editColumn(column, row: row, with: nil, select: true)
            return
        }
        onOpenValue?(row, key)
    }

    private func resultCell(in tableView: NSTableView) -> NSTableCellView {
        let id = NSUserInterfaceItemIdentifier("result")
        if let cell = tableView.makeView(withIdentifier: id, owner: nil) as? NSTableCellView {
            return cell
        }
        let cell = NSTableCellView()
        cell.identifier = id
        let field = NSTextField()
        field.isBordered = false
        field.drawsBackground = false
        field.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        field.lineBreakMode = .byTruncatingTail
        field.delegate = self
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
}

private final class DragTable: NSTableView {
    var pressedColumn = -1

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        pressedColumn = column(at: point)
        super.mouseDown(with: event)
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

func isScalar(_ value: Any?) -> Bool {
    if value == nil || value is NSNull || value is String || value is NSNumber { return true }
    guard let object = value as? [String: Any], object.count == 1 else { return false }
    return object["$oid"] != nil || object["$date"] != nil || object["$numberLong"] != nil
        || object["$numberDecimal"] != nil || object["$binary"] != nil
}

func cellText(_ value: Any?, truncate: Bool = true) -> String {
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
    if !truncate || isScalar(value) || text.count <= 80 { return text }
    return String(text.prefix(77)) + "…"
}

func parsedEdit(_ text: String, original: Any?) -> Any {
    if original is String { return text }
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed == "null" { return NSNull() }
    if let number = original as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() {
        return trimmed == "true"
    }
    if original is NSNumber || original == nil || original is NSNull {
        if trimmed == "true" { return true }
        if trimmed == "false" { return false }
        if let int = Int(trimmed), String(int) == trimmed { return int }
        if let double = Double(trimmed) { return double }
        return text
    }
    if let data = trimmed.data(using: .utf8),
       let parsed = try? JSONSerialization.jsonObject(with: data) {
        return parsed
    }
    return text
}
