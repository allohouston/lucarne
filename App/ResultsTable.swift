import AppKit

struct DocumentUpdate {
    var id: Any
    var set: [String: Any]
    var unset: [String: String]
}

final class ResultsTable: NSView, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate {
    var onOpenValue: ((Int, String) -> Void)?
    var onSelection: ((Int) -> Void)?
    var onCommit: ((DocumentUpdate) -> Void)?
    var onEditError: ((String) -> Void)?
    private let table = DragTable()
    private var boolTarget: (row: Int, key: String)?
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
        table.gridStyleMask = .solidVerticalGridLineMask
        table.gridColor = NSColor.separatorColor.withAlphaComponent(0.18)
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
            let header = TypeHeaderCell(textCell: key)
            header.font = .systemFont(ofSize: 11, weight: .medium)
            header.symbolName = columnSymbol(key, documents)
            column.headerCell = header
            let dated = documents.contains { dateText($0[key]) != nil }
            column.width = key == "_id" ? 236 : (dated ? 248 : 176)
            column.minWidth = 80
            table.addTableColumn(column)
        }
        table.reloadData()
        onSelection?(0)
    }

    func refresh() {
        edits = [:]
        table.reloadData()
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
        for (key, text) in edits where key.hasPrefix("\(row)\u{1e}") {
            let field = String(key.dropFirst("\(row)\u{1e}".count))
            guard field != "_id" else { continue }
            if case .success(let value) = typedEdit(text, original: document[field]) {
                set[field] = value
            }
        }
        if set.isEmpty { return nil }
        return DocumentUpdate(id: id, set: set, unset: [:])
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
        cell.field.stringValue = edits[editKey] ?? cellText(value, truncate: false)
        cell.field.isEditable = key != "_id" && isInlineEditable(value)
        cell.field.isSelectable = true
        cell.field.identifier = NSUserInterfaceItemIdentifier(editKey)
        cell.icon.image = valueSymbol(value).flatMap { typeIcon($0, pointSize: 10) }
        let spoken = cell.field.stringValue
        cell.setAccessibilityElement(true)
        cell.setAccessibilityRole(.cell)
        cell.setAccessibilityLabel("\(key), \(spoken)")
        cell.field.setAccessibilityLabel("\(key), \(spoken)")
        return cell
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        guard let field = notification.object as? NSTextField,
              let raw = field.identifier?.rawValue else { return }
        let parts = raw.split(separator: "\u{1e}", maxSplits: 1).map(String.init)
        guard parts.count == 2, let row = Int(parts[0]), let document = document(at: row) else { return }
        let key = parts[1]
        let original = cellText(document[key], truncate: false)
        if NSApp.currentEvent?.keyCode == 53 {
            edits.removeValue(forKey: raw)
            field.stringValue = original
            return
        }
        if field.stringValue == original {
            edits.removeValue(forKey: raw)
            return
        }
        switch typedEdit(field.stringValue, original: document[key]) {
        case .failure(let error):
            edits.removeValue(forKey: raw)
            field.stringValue = original
            onEditError?(error.message)
        case .success(let value):
            let returned = (notification.userInfo?["NSTextMovement"] as? Int) == NSTextMovement.return.rawValue
            if returned, let id = document["_id"] {
                edits.removeValue(forKey: raw)
                onCommit?(DocumentUpdate(id: id, set: [key: value], unset: [:]))
            } else {
                edits[raw] = field.stringValue
            }
        }
    }

    @objc private func openClicked() {
        let row = table.clickedRow
        let column = table.clickedColumn
        guard row >= 0, column >= 0, column < table.tableColumns.count else { return }
        let key = table.tableColumns[column].identifier.rawValue
        guard key != "_id", let value = document(at: row)?[key] else { return }
        if let flag = boolValue(value) {
            chooseBool(row: row, column: column, key: key, current: flag)
        } else if isInlineEditable(value) {
            table.editColumn(column, row: row, with: nil, select: true)
        } else {
            onOpenValue?(row, key)
        }
    }

    private func chooseBool(row: Int, column: Int, key: String, current: Bool) {
        let menu = NSMenu()
        for (title, flag) in [("vrai", true), ("faux", false)] {
            let item = NSMenuItem(title: title, action: #selector(boolChosen(_:)), keyEquivalent: "")
            item.target = self
            item.tag = flag ? 1 : 0
            item.state = flag == current ? .on : .off
            menu.addItem(item)
        }
        boolTarget = (row, key)
        let frame = table.frameOfCell(atColumn: column, row: row)
        menu.popUp(positioning: nil, at: NSPoint(x: frame.minX, y: frame.maxY), in: table)
    }

    @objc private func boolChosen(_ sender: NSMenuItem) {
        guard let target = boolTarget, let document = document(at: target.row), let id = document["_id"] else { return }
        boolTarget = nil
        let flag = sender.tag == 1
        guard boolValue(document[target.key]) != flag else { return }
        onCommit?(DocumentUpdate(id: id, set: [target.key: flag], unset: [:]))
    }

    private func resultCell(in tableView: NSTableView) -> ResultCell {
        let id = NSUserInterfaceItemIdentifier("result")
        if let cell = tableView.makeView(withIdentifier: id, owner: nil) as? ResultCell {
            return cell
        }
        let cell = ResultCell()
        cell.identifier = id
        cell.field.delegate = self
        return cell
    }
}

private final class ResultCell: NSTableCellView {
    let icon = NSImageView()
    let field = NSTextField()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        icon.imageScaling = .scaleProportionallyDown
        icon.contentTintColor = .tertiaryLabelColor
        icon.translatesAutoresizingMaskIntoConstraints = false
        field.isBordered = false
        field.drawsBackground = false
        field.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        field.lineBreakMode = .byTruncatingTail
        field.translatesAutoresizingMaskIntoConstraints = false
        addSubview(icon)
        addSubview(field)
        textField = field
        icon.setAccessibilityElement(false)
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 11),
            icon.heightAnchor.constraint(equalToConstant: 11),
            field.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 4),
            field.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            field.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

private final class TypeHeaderCell: NSTableHeaderCell {
    var symbolName: String?

    override func drawInterior(withFrame cellFrame: NSRect, in controlView: NSView) {
        guard let symbolName, let image = typeIcon(symbolName, pointSize: 9) else {
            super.drawInterior(withFrame: cellFrame, in: controlView)
            return
        }
        let side: CGFloat = 11
        let icon = NSRect(x: cellFrame.minX + 4, y: cellFrame.midY - side / 2, width: side, height: side)
        tinted(image, .tertiaryLabelColor).draw(in: icon)
        var title = cellFrame
        title.origin.x += side + 4
        title.size.width = max(0, title.width - side - 4)
        super.drawInterior(withFrame: title, in: controlView)
    }
}

private final class DragTable: NSTableView {
    var pressedColumn = -1

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        pressedColumn = column(at: point)
        super.mouseDown(with: event)
    }

    override func drawGrid(inClipRect clipRect: NSRect) {
        NSColor.separatorColor.withAlphaComponent(0.18).setStroke()
        let path = NSBezierPath()
        path.lineWidth = 1
        guard numberOfColumns > 1 else { return }
        for index in 0..<(numberOfColumns - 1) {
            let rect = rect(ofColumn: index)
            let x = floor(rect.maxX) - 0.5
            path.move(to: NSPoint(x: x, y: clipRect.minY))
            path.line(to: NSPoint(x: x, y: clipRect.maxY))
        }
        path.stroke()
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
    if let date = dateText(value) { return date }
    guard JSONSerialization.isValidJSONObject(value),
          let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]),
          let text = String(data: data, encoding: .utf8) else { return "" }
    if !truncate || isScalar(value) || text.count <= 80 { return text }
    return String(text.prefix(77)) + "…"
}

struct EditError: Error {
    var message: String
}

func boolValue(_ value: Any?) -> Bool? {
    guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
    return number.boolValue
}

// Les booléens passent par un menu, les binaires par l'éditeur JSON.
func isInlineEditable(_ value: Any?) -> Bool {
    if boolValue(value) != nil { return false }
    if let object = value as? [String: Any], object["$binary"] != nil { return false }
    return isScalar(value)
}

// Convertit le texte saisi en valeur EJSON du même type que l'original.
func typedEdit(_ text: String, original: Any?) -> Result<Any, EditError> {
    if original is String { return .success(text) }
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty { return .failure(EditError(message: "valeur vide")) }
    if boolValue(original) != nil {
        guard trimmed == "true" || trimmed == "false" else {
            return .failure(EditError(message: "booléen attendu : true ou false"))
        }
        return .success(trimmed == "true")
    }
    if let number = original as? NSNumber {
        if CFNumberIsFloatType(number) {
            guard let double = Double(trimmed), double.isFinite else {
                return .failure(EditError(message: "nombre attendu"))
            }
            return .success(["$numberDouble": "\(double)"])
        }
        guard let int = Int(trimmed) else {
            return .failure(EditError(message: "entier attendu"))
        }
        return .success(Int(Int32.min) <= int && int <= Int(Int32.max) ? int : ["$numberLong": String(int)])
    }
    if let object = original as? [String: Any], object.count == 1 {
        if object["$numberLong"] != nil {
            guard let long = Int64(trimmed) else { return .failure(EditError(message: "entier attendu")) }
            return .success(["$numberLong": String(long)])
        }
        if object["$numberDecimal"] != nil {
            guard Decimal(string: trimmed, locale: Locale(identifier: "en_US_POSIX")) != nil else {
                return .failure(EditError(message: "décimal attendu"))
            }
            return .success(["$numberDecimal": trimmed])
        }
        if object["$oid"] != nil {
            guard trimmed.count == 24, trimmed.allSatisfy(\.isHexDigit) else {
                return .failure(EditError(message: "ObjectId attendu : 24 caractères hexadécimaux"))
            }
            return .success(["$oid": trimmed.lowercased()])
        }
        if object["$date"] != nil {
            guard let date = utcDateFormat.date(from: trimmed) ?? parseISO(trimmed) else {
                return .failure(EditError(message: "date ISO attendue, par exemple 2024-01-31T10:00:00.000Z"))
            }
            return .success(["$date": isoWithFraction.string(from: date)])
        }
        return .failure(EditError(message: "type non modifiable ici"))
    }
    if original == nil || original is NSNull {
        if trimmed == "null" { return .success(NSNull()) }
        if trimmed == "true" { return .success(true) }
        if trimmed == "false" { return .success(false) }
        if let int = Int(trimmed) { return .success(int) }
        if let double = Double(trimmed), double.isFinite { return .success(double) }
        return .success(text)
    }
    return .failure(EditError(message: "type non modifiable ici"))
}

private let utcDateFormat: DateFormatter = {
    let format = DateFormatter()
    format.locale = Locale(identifier: "en_US_POSIX")
    format.timeZone = TimeZone(secondsFromGMT: 0)
    format.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
    return format
}()

private let isoWithFraction: ISO8601DateFormatter = {
    let format = ISO8601DateFormatter()
    format.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return format
}()

private let isoPlain: ISO8601DateFormatter = {
    let format = ISO8601DateFormatter()
    format.formatOptions = [.withInternetDateTime]
    return format
}()

func dateText(_ value: Any?) -> String? {
    guard let object = value as? [String: Any], object.count == 1, let instant = dateInstant(object["$date"]) else {
        return nil
    }
    return isoWithFraction.string(from: instant)
}

func columnSymbol(_ key: String, _ documents: [[String: Any]]) -> String {
    for document in documents {
        if let symbol = valueSymbol(document[key]) { return symbol }
    }
    return "square"
}

func valueSymbol(_ value: Any?) -> String? {
    if value == nil { return nil }
    if value is NSNull { return "square" }
    if value is String { return "textformat.abc" }
    if let number = value as? NSNumber {
        if CFGetTypeID(number) == CFBooleanGetTypeID() { return "checkmark.square" }
        return "number"
    }
    if let object = value as? [String: Any] {
        if object["$date"] != nil { return "calendar" }
        if object["$oid"] != nil { return "key.horizontal" }
        if object["$numberLong"] != nil || object["$numberDecimal"] != nil
            || object["$numberInt"] != nil || object["$numberDouble"] != nil {
            return "number"
        }
        if object["$binary"] != nil { return "doc" }
        return "curlybraces"
    }
    if value is [Any] { return "list.bullet" }
    return nil
}

func typeIcon(_ name: String, pointSize: CGFloat) -> NSImage? {
    let config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .regular)
    let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(config)
    image?.isTemplate = true
    return image
}

private func tinted(_ image: NSImage, _ color: NSColor) -> NSImage {
    let copy = image.copy() as! NSImage
    copy.lockFocus()
    color.set()
    NSRect(origin: .zero, size: copy.size).fill(using: .sourceAtop)
    copy.unlockFocus()
    copy.isTemplate = false
    return copy
}

private func dateInstant(_ raw: Any?) -> Date? {
    if let text = raw as? String { return parseISO(text) }
    if let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
        return Date(timeIntervalSince1970: number.doubleValue / 1000)
    }
    if let nested = raw as? [String: Any], let long = nested["$numberLong"] as? String, let ms = Double(long) {
        return Date(timeIntervalSince1970: ms / 1000)
    }
    return nil
}

private func parseISO(_ text: String) -> Date? {
    isoWithFraction.date(from: text) ?? isoPlain.date(from: text)
}
