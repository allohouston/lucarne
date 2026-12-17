import AppKit

struct DocumentUpdate {
    var id: Any
    var set: [String: Any]
    var unset: [String: String]
}

// Une ligne affichée : un document, un sous-document ou un élément de tableau.
private struct Line {
    var root: Int            // index du document racine dans `documents`
    var base: [String]       // chemin Mongo du contenu de la ligne depuis la racine
    var fields: [String: Any]
    var index: Int?          // position dans le tableau parcouru
    var wrapped: Bool        // élément scalaire exposé dans la colonne « valeur »
}

private struct Column {
    var path: [String]
    var id: String
    var isIndex = false
    var parent: [String]?    // chemin déplié qui a produit cette colonne
    var residual = false     // valeurs non sous-documents d'une colonne dépliée
    var isDocumentID = false // _id du document racine, en tête d'un champ ouvert en colonnes
}

private struct PendingEdit {
    var text: String
    /// The stored value the text replaces: its type decides how the text is read.
    var original: Any?
}

private struct Crumb {
    var label: String
    var component: String
}

final class ResultsTable: NSView, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate, NSMenuDelegate, NSMenuItemValidation {
    var onOpenValue: ((Any, String, Any?) -> Void)?
    var onSelection: ((Int) -> Void)?
    var onCommit: ((DocumentUpdate) -> Void)?
    /// A cell edited while several documents are selected: the edit, and the `_id` of every selected document.
    var onCommitSelection: ((DocumentUpdate, [Any]) -> Void)?
    var onEditError: ((String) -> Void)?
    /// « Filtrer sur cette valeur » and its kin: the field's path, its value (Extended JSON), and the builder's
    /// operator (`eq`, `ne`, `gte`, `lte`).
    var onFilterValue: ((String, Any, String) -> Void)?
    /// Sort the whole collection on the server: the field's path and 1 or -1.
    var onSortCollection: ((String, Int) -> Void)?
    /// A click on a header sorted the documents on screen only: the column's name.
    var onLocalSort: ((String) -> Void)?
    /// Asked before an action of the table drops the unsaved cell edits (a sort or a filter run on the server):
    /// call the handler with true to go on (the edits are then dropped), false to stay. Nil: go on.
    var confirmDiscardEdits: ((@escaping (Bool) -> Void) -> Void)?
    /// Whether cells now hold unsaved edits (true when the first appears, false once none is left).
    var onPendingEditsChange: ((Bool) -> Void)?
    var rootTitle = String(localized: "Documents")
    fileprivate static let pendingTip = String(localized: "modifié, ⌘S pour enregistrer")
    private let table = DragTable()
    private let crumbBar = NSStackView()
    private var crumbHeight: NSLayoutConstraint!
    private let cellMenu = NSMenu()
    private let headerMenu = NSMenu()
    private let treeMenu = NSMenu()
    private var boolTarget: (row: Int, column: Int)?
    private var documents: [[String: Any]] = []
    /// The top-level fields in the documents' own order, as the engine read them.
    private(set) var fields: [String] = []
    private var lines: [Line] = []
    private var columns: [Column] = []
    private var trail: [Crumb] = []
    private var trailRow = 0
    /// The field opened in columns for every document (double-click on `{ n champs }` or `[ n éléments ]`,
    /// as in Studio 3T): each row stays a document, the columns are that field's keys or array indices.
    private var drill: [String] = []
    /// The expanded columns of each level above the current drill, restored when going back up.
    private var drillExpanded: [Set<[String]>] = []
    /// The rows on screen sorted on a column (click on its header): only what is loaded, not the collection.
    private var localSort: (path: [String], documentID: Bool, ascending: Bool)?
    private var expanded: [Set<[String]>] = [[]]
    /// Cells edited and left without Return (Tab, a click elsewhere): kept until ⌘S, by document (its index in
    /// `documents`) then by Mongo path, so that a sort, an expansion or a Step Into keeps them on their cell.
    private var edits: [Int: [String: PendingEdit]] = [:]
    private var keepNavigation = false
    /// After a write elsewhere in the table the documents are read again: edits not saved yet follow their document.
    private var keepEditsOnNextShow = false
    private let tableScroll = OverscrollView()
    /// The table was pulled past its last row: the window may load what comes next and `append` it.
    var onReachEnd: (() -> Void)? {
        get { tableScroll.onPull }
        set { tableScroll.onPull = newValue }
    }
    private let treeScroll = NSScrollView()
    private let outline = DeleteKeyOutline()
    private let treeSource = TreeSource()
    /// ⌘F: the bar that finds a text among the results on screen (table or tree).
    private let findBar = ResultsFindBar()
    private var findHeight: NSLayoutConstraint!
    /// The match found last, by its row and column (table) or its node (tree): « Suivant » goes on from it.
    private var currentTableMatch: (row: Int, column: Int)?
    private weak var currentTreeMatch: TreeNode?

    // La vue arbre ignore le Step Into : ⌘J et Supprimer visent le document racine de la ligne choisie.
    var showsTree = false {
        didSet {
            guard showsTree != oldValue else { return }
            tableScroll.isHidden = showsTree
            treeScroll.isHidden = !showsTree
            updateCrumbs()
            updateFindCount()
            onSelection?(selectionCount)
        }
    }

    var isSteppedInto: Bool { !trail.isEmpty && !showsTree }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(openClicked)
        table.usesAlternatingRowBackgroundColors = true
        table.allowsMultipleSelection = true
        table.columnAutoresizingStyle = .noColumnAutoresizing
        table.rowHeight = 24
        table.style = .fullWidth
        table.verticalMotionCanBeginDrag = true
        table.gridStyleMask = .solidVerticalGridLineMask
        table.gridColor = NSColor.separatorColor.withAlphaComponent(0.18)
        table.setDraggingSourceOperationMask(.copy, forLocal: true)
        cellMenu.delegate = self
        headerMenu.delegate = self
        table.menu = cellMenu
        table.headerView?.menu = headerMenu

        let scroll = tableScroll
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.documentView = table
        configureTree()
        crumbBar.orientation = .horizontal
        crumbBar.spacing = 4
        crumbBar.alignment = .centerY
        crumbBar.edgeInsets = NSEdgeInsets(top: 0, left: 8, bottom: 0, right: 8)
        crumbBar.isHidden = true
        crumbBar.translatesAutoresizingMaskIntoConstraints = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        treeScroll.translatesAutoresizingMaskIntoConstraints = false
        treeScroll.isHidden = true
        findBar.translatesAutoresizingMaskIntoConstraints = false
        findBar.isHidden = true
        findBar.onChange = { [weak self] in self?.findChanged() }
        findBar.onNext = { [weak self] in self?.findNext(forward: true) }
        findBar.onPrevious = { [weak self] in self?.findNext(forward: false) }
        findBar.onClose = { [weak self] in self?.hideFind() }
        table.onFind = { [weak self] tag in self?.performFind(tag) }
        table.canFind = { [weak self] tag in self?.canFind(tag) ?? false }
        outline.onFind = { [weak self] tag in self?.performFind(tag) }
        outline.canFind = { [weak self] tag in self?.canFind(tag) ?? false }
        addSubview(crumbBar)
        addSubview(findBar)
        addSubview(scroll)
        addSubview(treeScroll)
        crumbHeight = crumbBar.heightAnchor.constraint(equalToConstant: 0)
        findHeight = findBar.heightAnchor.constraint(equalToConstant: 0)
        NSLayoutConstraint.activate([
            crumbHeight,
            crumbBar.topAnchor.constraint(equalTo: topAnchor),
            crumbBar.leadingAnchor.constraint(equalTo: leadingAnchor),
            crumbBar.trailingAnchor.constraint(equalTo: trailingAnchor),
            findHeight,
            findBar.topAnchor.constraint(equalTo: crumbBar.bottomAnchor),
            findBar.leadingAnchor.constraint(equalTo: leadingAnchor),
            findBar.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.topAnchor.constraint(equalTo: findBar.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            treeScroll.topAnchor.constraint(equalTo: findBar.bottomAnchor),
            treeScroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            treeScroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            treeScroll.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    private func configureTree() {
        outline.dataSource = treeSource
        outline.delegate = treeSource
        outline.style = .fullWidth
        outline.rowHeight = 22
        outline.usesAlternatingRowBackgroundColors = true
        outline.allowsMultipleSelection = true
        outline.columnAutoresizingStyle = .noColumnAutoresizing
        outline.indentationPerLevel = 14
        outline.setAccessibilityLabel(String(localized: "Arbre des documents"))
        for (id, title, width) in [("field", String(localized: "Champ"), 280.0), ("value", String(localized: "Valeur"), 380.0), ("type", String(localized: "Type"), 110.0)] {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            column.title = title
            column.width = width
            column.minWidth = 80
            outline.addTableColumn(column)
            if id == "field" { outline.outlineTableColumn = column }
        }
        treeSource.onSelection = { [weak self] count in
            guard let self, self.showsTree else { return }
            self.onSelection?(count)
        }
        treeMenu.delegate = self
        outline.menu = treeMenu
        treeScroll.hasVerticalScroller = true
        treeScroll.hasHorizontalScroller = true
        treeScroll.documentView = outline
    }

    /// The number of documents selected (in the table, rows inside a document count as that document).
    var selectedDocumentCount: Int { selectedDocuments().count }

    private var selectionCount: Int {
        showsTree ? treeSource.selectedRoots(in: outline).count : table.selectedRowIndexes.count
    }

    private func selectedTreeRoot() -> Int? {
        (outline.item(atRow: outline.selectedRow) as? TreeNode)?.root
    }

    private func reloadTree() {
        treeSource.roots = documents.enumerated().map {
            let node = TreeNode(label: documentLabel($0.element), value: $0.element, root: $0.offset)
            node.order = fields
            return node
        }
        outline.reloadData()
        if let only = treeSource.roots.first, treeSource.roots.count == 1 { outline.expandItem(only) }
        updateFindCount()
    }

    private func documentLabel(_ document: [String: Any]) -> String {
        document["_id"].map { cellText($0, truncate: false) } ?? String(localized: "(sans _id)")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// A read-only connection: no cell can be edited in place.
    var isReadOnly = false {
        didSet { if isReadOnly != oldValue { table.reloadData() } }
    }

    // Après une écriture réussie, le rechargement garde le Step Into et les colonnes dépliées.
    func keepNavigationOnNextShow() {
        keepNavigation = true
    }

    /// Where the column layout (order, hidden columns) is kept: connection, database and collection of a find.
    /// Nil for anything else (aggregation, empty tab): the columns then follow the default order.
    private(set) var layoutKey: String?
    private var previousLayout: String?

    func show(documents: [[String: Any]], fields: [String] = [], layout: String? = nil) {
        layoutKey = layout
        let saved = keepNavigation
            ? (trail: trail, expanded: expanded, id: trail.isEmpty || !self.documents.indices.contains(trailRow)
                ? nil : cellText(self.documents[trailRow]["_id"], truncate: false))
            : nil
        keepNavigation = false
        // Other documents now sit on these rows: a selection kept by row index would point at the wrong ones.
        if saved == nil {
            table.deselectAll(nil)
            outline.deselectAll(nil)
        }
        // Another page, a new filter or a reload of the same collection keep the field opened in columns.
        let keepDrill = saved != nil || (layout != nil && layout == previousLayout)
        previousLayout = layout
        if !keepDrill {
            drill = []
            drillExpanded = []
            localSort = nil
        }
        let drillLevel = expanded.first ?? []
        // Pending edits by document _id, to put them back on the same documents in the new rows.
        let carried: [String: [String: PendingEdit]] = keepEditsOnNextShow
            ? Dictionary(edits.compactMap { root, fields in
                self.documents.indices.contains(root) ? (cellText(self.documents[root]["_id"], truncate: false), fields) : nil
            }, uniquingKeysWith: { first, _ in first })
            : [:]
        keepEditsOnNextShow = false
        self.documents = documents
        self.fields = fields
        trail = []
        trailRow = 0
        expanded = [keepDrill ? drillLevel : []]
        if let saved {
            expanded = [saved.expanded[0]]
            if let id = saved.id,
               let row = documents.firstIndex(where: { cellText($0["_id"], truncate: false) == id }),
               isContainer(resolve(documents[row], saved.trail.map(\.component))) {
                trail = saved.trail
                trailRow = row
                expanded = saved.expanded
            }
        }
        var remapped: [Int: [String: PendingEdit]] = [:]
        for (index, document) in documents.enumerated() {
            if let fields = carried[cellText(document["_id"], truncate: false)] { remapped[index] = fields }
        }
        setEdits(remapped)
        rebuild()
        reloadTree()
        // The answer of a query (or a collection's tab) with nothing in it says so instead of a blank table.
        let answered = awaitingAnswer
        clearLoading()
        emptyLabel.isHidden = !(documents.isEmpty && (answered || layout != nil))
    }

    /// More documents of the same query, after those on screen (scrolling past the end). The navigation, sort and
    /// columns stay; new fields add their columns.
    func append(documents more: [[String: Any]], fields moreFields: [String]) {
        guard !more.isEmpty else { return }
        documents.append(contentsOf: more)
        for field in moreFields where !fields.contains(field) { fields.append(field) }
        treeSource.roots.append(contentsOf: more.enumerated().map {
            let node = TreeNode(label: documentLabel($0.element), value: $0.element, root: documents.count - more.count + $0.offset)
            node.order = fields
            return node
        })
        outline.reloadData()
        let before = columns.map(\.id)
        let fresh = sortedLines(makeLines())
        lines = fresh
        if makeColumns().map(\.id) == before {
            table.reloadData()
            updateFindCount()
        } else {
            rebuild()
        }
    }

    private lazy var loadingPill: NSView = {
        let spinner = NSProgressIndicator()
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.startAnimation(nil)
        let label = NSTextField(labelWithString: String(localized: "Chargement de la suite…"))
        label.font = .systemFont(ofSize: 12, weight: .medium)
        let row = NSStackView(views: [spinner, label])
        row.spacing = 8
        row.edgeInsets = NSEdgeInsets(top: 6, left: 12, bottom: 6, right: 14)
        let pill = NSVisualEffectView()
        pill.material = .hudWindow
        pill.blendingMode = .withinWindow
        pill.state = .active
        pill.wantsLayer = true
        pill.layer?.cornerRadius = 14
        pill.translatesAutoresizingMaskIntoConstraints = false
        row.translatesAutoresizingMaskIntoConstraints = false
        pill.addSubview(row)
        addSubview(pill)
        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: pill.topAnchor),
            row.bottomAnchor.constraint(equalTo: pill.bottomAnchor),
            row.leadingAnchor.constraint(equalTo: pill.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: pill.trailingAnchor),
            pill.centerXAnchor.constraint(equalTo: centerXAnchor),
            pill.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -14),
        ])
        pill.isHidden = true
        return pill
    }()

    /// The small « Chargement de la suite… » pill at the bottom of the table, while more documents are read.
    func setLoadingMore(_ loading: Bool) {
        loadingPill.isHidden = !loading
    }

    /// Redraws the rows (after a failed write, the edited value goes back to the stored one); pending edits stay.
    func refresh() {
        keepNavigation = false
        table.reloadData()
    }

    /// The next `show(documents:)` is the same query read again after a write: pending edits are kept.
    func keepPendingEditsOnNextShow() {
        keepEditsOnNextShow = true
    }

    // MARK: Modifications en attente

    /// Whether cells hold edits not yet saved (⌘S saves them).
    var hasPendingEdits: Bool { !edits.isEmpty }

    /// One update per edited document, in the documents' order: what ⌘S writes.
    func pendingUpdates() -> [DocumentUpdate] {
        edits.keys.sorted().compactMap { root in
            guard documents.indices.contains(root), let id = documents[root]["_id"], let cells = edits[root] else { return nil }
            var set: [String: Any] = [:]
            for (path, edit) in cells {
                if case .success(let value) = typedEdit(edit.text, original: edit.original) { set[path] = value }
            }
            return set.isEmpty ? nil : DocumentUpdate(id: id, set: set, unset: [:])
        }
    }

    /// Forgets the unsaved edits: the cells show their stored values again.
    func discardPendingEdits() {
        guard !edits.isEmpty else { return }
        setEdits([:])
        table.reloadData()
    }

    private func setEdits(_ next: [Int: [String: PendingEdit]]) {
        let had = !edits.isEmpty
        edits = next
        if had != !edits.isEmpty { onPendingEditsChange?(!edits.isEmpty) }
    }

    private func setEdit(_ edit: PendingEdit?, root: Int, path: String) {
        var next = edits
        var cells = next[root] ?? [:]
        cells[path] = edit
        next[root] = cells.isEmpty ? nil : cells
        setEdits(next)
    }

    private func pendingEdit(_ line: Line, _ column: Column) -> PendingEdit? {
        editTarget(line, column).flatMap { edits[line.root]?[$0.path] }
    }

    /// Runs `action`, which drops the unsaved edits, once the window agreed; `kept` when it said no.
    private func afterDroppingEdits(kept: @escaping () -> Void = {}, _ action: @escaping () -> Void) {
        guard hasPendingEdits, let confirmDiscardEdits else { return action() }
        confirmDiscardEdits { [weak self] proceed in
            guard proceed else { return kept() }
            self?.discardPendingEdits()
            action()
        }
    }

    // MARK: Chargement et résultat vide

    private var awaitingAnswer = false
    private var loadingTicket = 0

    private lazy var loadingOverlay: (view: NSView, label: NSTextField) = {
        let spinner = NSProgressIndicator()
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.startAnimation(nil)
        let label = NSTextField(labelWithString: "")
        label.font = .systemFont(ofSize: 13, weight: .medium)
        label.textColor = .secondaryLabelColor
        let row = NSStackView(views: [spinner, label])
        row.spacing = 8
        row.edgeInsets = NSEdgeInsets(top: 8, left: 14, bottom: 8, right: 16)
        let pill = NSVisualEffectView()
        pill.material = .hudWindow
        pill.blendingMode = .withinWindow
        pill.state = .active
        pill.wantsLayer = true
        pill.layer?.cornerRadius = 16
        pill.translatesAutoresizingMaskIntoConstraints = false
        row.translatesAutoresizingMaskIntoConstraints = false
        pill.addSubview(row)
        addSubview(pill)
        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: pill.topAnchor),
            row.bottomAnchor.constraint(equalTo: pill.bottomAnchor),
            row.leadingAnchor.constraint(equalTo: pill.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: pill.trailingAnchor),
            pill.centerXAnchor.constraint(equalTo: centerXAnchor),
            pill.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        pill.isHidden = true
        pill.setAccessibilityElement(true)
        pill.setAccessibilityRole(.progressIndicator)
        return (pill, label)
    }()

    private lazy var emptyLabel: NSTextField = {
        let label = NSTextField(labelWithString: String(localized: "Aucun document ne correspond à cette requête."))
        label.font = .systemFont(ofSize: 13, weight: .regular)
        label.textColor = .secondaryLabelColor
        label.alignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: centerXAnchor),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            label.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 16),
            label.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -16),
        ])
        label.isHidden = true
        return label
    }()

    /// A query has started: a spinner with `text` in the middle of the results (after a short delay, so that a fast
    /// answer does not flash it), until `show(documents:)` or `clearLoading()`.
    func showLoading(_ text: String) {
        awaitingAnswer = true
        loadingTicket += 1
        let ticket = loadingTicket
        emptyLabel.isHidden = true
        loadingOverlay.label.stringValue = text
        loadingOverlay.view.setAccessibilityLabel(text)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self, self.loadingTicket == ticket, self.awaitingAnswer else { return }
            self.loadingOverlay.view.isHidden = false
        }
    }

    /// The query ended without documents to show (an error, a cancellation): the spinner goes away.
    func clearLoading() {
        awaitingAnswer = false
        loadingTicket += 1
        loadingOverlay.view.isHidden = true
    }

    func document(at row: Int) -> [String: Any]? {
        lines.indices.contains(row) ? documents[lines[row].root] : nil
    }

    /// Selects the row of the document at `index` (as shown on the map), so the document actions act on it.
    func selectDocument(at index: Int) {
        guard !showsTree, let row = lines.firstIndex(where: { $0.root == index }) else { return }
        table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        table.scrollRowToVisible(row)
    }

    func selectedDocument() -> [String: Any]? {
        if showsTree { return selectedTreeRoot().map { documents[$0] } }
        return document(at: table.selectedRow)
    }

    /// The documents of the selected rows, each once, in display order: in the table, a row inside a document
    /// stands for its document.
    func selectedDocuments() -> [[String: Any]] {
        let roots = showsTree
            ? treeSource.selectedRoots(in: outline)
            : Set(table.selectedRowIndexes.compactMap { lines.indices.contains($0) ? lines[$0].root : nil })
        return roots.sorted().map { documents[$0] }
    }

    func snapshot() -> [[String: Any]] {
        documents
    }

    /// The edits of the selected document (else of the first edited one). `pendingUpdates()` gives them all.
    func pendingUpdate() -> DocumentUpdate? {
        let updates = pendingUpdates()
        let selected = lines.indices.contains(table.selectedRow) ? documents[lines[table.selectedRow].root]["_id"] : nil
        let key = selected.map { cellText($0, truncate: false) }
        return updates.first { key != nil && cellText($0.id, truncate: false) == key } ?? updates.first
    }

    func copySelectedRow() -> Bool {
        let selected: Any
        if showsTree {
            guard let root = selectedTreeRoot() else { return false }
            selected = documents[root]
        } else {
            let row = table.selectedRow
            guard lines.indices.contains(row) else { return false }
            selected = payload(of: lines[row])
        }
        let text = prettyJSON(selected)
        guard !text.isEmpty else { return false }
        writeToPasteboard(text)
        return true
    }

    private func payload(of line: Line) -> Any {
        trail.isEmpty ? documents[line.root] : (line.wrapped ? line.fields["valeur"] ?? NSNull() : line.fields)
    }

    private func writeToPasteboard(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private func selectedPayloads() -> [Any] {
        if showsTree { return treeSource.selectedRoots(in: outline).sorted().map { documents[$0] } }
        return table.selectedRowIndexes.filter { lines.indices.contains($0) }.map { payload(of: lines[$0]) }
    }

    private func selectedFieldValue() -> Any? {
        if showsTree { return (outline.item(atRow: outline.selectedRow) as? TreeNode)?.value }
        let row = table.selectedRow
        guard lines.indices.contains(row), let index = modelColumn(table.pressedColumn) else { return nil }
        return value(lines[row], columns[index])
    }

    /// ⌘V on the results (not while a cell is edited: the field editor takes it) pastes documents.
    @objc func paste(_ sender: Any?) {
        NSApp.sendAction(#selector(MainWindowController.pasteDocuments(_:)), to: nil, from: sender)
    }

    @objc func copy(_ sender: Any?) {
        let payloads = selectedPayloads()
        guard !payloads.isEmpty else { return }
        writeToPasteboard(prettyJSON(payloads.count == 1 ? payloads[0] : payloads))
    }

    @objc func copyValue(_ sender: Any?) {
        guard let text = selectedFieldValue().flatMap(copyText) else { return }
        writeToPasteboard(text)
    }

    func numberOfRows(in tableView: NSTableView) -> Int {
        lines.count
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        onSelection?(table.selectedRowIndexes.count)
    }

    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
        let view = (tableView as? DragTable)?.pressedColumn ?? -1
        guard let index = modelColumn(view), lines.indices.contains(row) else { return nil }
        return fieldPasteboardItem(key: columns[index].id, value: value(lines[row], columns[index]) ?? NSNull())
    }

    func tableView(
        _ tableView: NSTableView,
        draggingSession session: NSDraggingSession,
        willBeginAt screenPoint: NSPoint,
        forRowIndexes rowIndexes: IndexSet
    ) {
        guard let row = rowIndexes.first, lines.indices.contains(row) else { return }
        let view = (tableView as? DragTable)?.pressedColumn ?? -1
        guard let index = modelColumn(view) else { return }
        let label = "\(columns[index].id) = \(cellText(value(lines[row], columns[index]), truncate: true))"
        let image = fieldDragImage(label)
        session.enumerateDraggingItems(options: [], for: nil, classes: [NSPasteboardItem.self], searchOptions: [:]) { item, _, _ in
            item.setDraggingFrame(NSRect(origin: .zero, size: image.size), contents: image)
        }
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let tableColumn, let index = Int(tableColumn.identifier.rawValue),
              columns.indices.contains(index), lines.indices.contains(row) else { return nil }
        let line = lines[row]
        let column = columns[index]
        let cell = resultCell(in: tableView)
        let editKey = "\(row)\u{1e}\(index)"
        let cellValue = value(line, column)
        let pending = pendingEdit(line, column)
        cell.field.stringValue = pending?.text ?? displayText(cellValue)
        cell.field.isEditable = !isReadOnly && editTarget(line, column) != nil && isInlineEditable(cellValue)
        cell.field.isSelectable = true
        cell.field.identifier = NSUserInterfaceItemIdentifier(editKey)
        cell.field.alignment = isNumeric(cellValue) ? .right : .natural
        cell.toolTip = dateText(cellValue).map { $0 + " (UTC)" }
        cell.isPending = pending != nil
        cell.match = findMatches(cell.field.stringValue)
            ? (currentTableMatch.map { $0.row == row && $0.column == index } == true ? .current : .other) : .none
        if pending != nil { cell.toolTip = Self.pendingTip }
        // The header carries the column's type; a cell keeps an icon only when it says more than the text:
        // a container that opens, a boolean's tick, an image's thumbnail.
        let flag = boolValue(cellValue)
        if let flag {
            cell.setIcon(typeIcon(flag ? "checkmark.square.fill" : "square", pointSize: 11), tint: flag ? .controlAccentColor : .tertiaryLabelColor)
        } else if let thumbnail = imageThumbnail(cellValue) {
            cell.setIcon(thumbnail, size: 18)
        } else {
            cell.setIcon(isContainer(cellValue) ? valueSymbol(cellValue).flatMap { typeIcon($0, pointSize: 10) } : nil)
        }
        let empty = cellValue == nil || cellValue is NSNull
        cell.field.textColor = empty || flag == false ? .tertiaryLabelColor : (isContainer(cellValue) ? .secondaryLabelColor : .labelColor)
        if pending != nil { cell.field.textColor = .labelColor }
        let spoken = pending == nil ? cell.field.stringValue : "\(cell.field.stringValue), \(Self.pendingTip)"
        cell.setAccessibilityElement(true)
        cell.setAccessibilityRole(.cell)
        cell.setAccessibilityLabel("\(column.id), \(spoken)")
        cell.field.setAccessibilityLabel("\(column.id), \(spoken)")
        return cell
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        // Editing ends by itself when the table rebuilds under it: the row and column it names are gone.
        guard !buildingColumns else { return }
        guard let field = notification.object as? NSTextField,
              let raw = field.identifier?.rawValue else { return }
        let parts = raw.split(separator: "\u{1e}", maxSplits: 1).map(String.init)
        guard parts.count == 2, let row = Int(parts[0]), let index = Int(parts[1]),
              lines.indices.contains(row), columns.indices.contains(index),
              let target = editTarget(lines[row], columns[index]) else { return }
        let original = cellText(target.value, truncate: false)
        let root = lines[row].root
        let cell = field.superview as? ResultCell
        func mark(_ edit: PendingEdit?) {
            setEdit(edit, root: root, path: target.path)
            cell?.isPending = edit != nil
            cell?.toolTip = edit != nil ? Self.pendingTip : dateText(target.value).map { $0 + " (UTC)" }
        }
        // Escape cancels. Only a key event has a keyCode: editing also ends when the table reloads under it
        // (a query's answer), and reading keyCode on that event raises an exception.
        if let event = NSApp.currentEvent, event.type == .keyDown || event.type == .keyUp, event.keyCode == 53 {
            mark(nil)
            field.stringValue = displayText(target.value)
            return
        }
        if field.stringValue == original {
            mark(nil)
            field.stringValue = displayText(target.value)
            return
        }
        switch typedEdit(field.stringValue, original: target.value) {
        case .failure(let error):
            mark(nil)
            field.stringValue = original
            onEditError?(error.message)
        case .success(let value):
            let returned = (notification.userInfo?["NSTextMovement"] as? Int) == NSTextMovement.return.rawValue
            if returned, let id = documents[root]["_id"] {
                mark(nil)
                let update = DocumentUpdate(id: id, set: [target.path: value], unset: [:])
                // Several documents selected, the edited row among them: the same value may go to all of them.
                let ids = trail.isEmpty && table.selectedRowIndexes.contains(row) ? selectedDocuments().compactMap { $0["_id"] } : []
                if ids.count > 1, let onCommitSelection {
                    onCommitSelection(update, ids)
                } else {
                    onCommit?(update)
                }
            } else {
                mark(PendingEdit(text: field.stringValue, original: target.value))
            }
        }
    }

    @objc private func openClicked() {
        let row = table.clickedRow
        let view = table.clickedColumn
        guard lines.indices.contains(row), let index = modelColumn(view), !columns[index].isIndex else { return }
        let line = lines[row]
        let column = columns[index]
        guard let cellValue = value(line, column) else { return }
        if trail.isEmpty, !column.isDocumentID, isContainer(cellValue) {
            openInColumns(line.base + column.path)
            return
        }
        guard let target = editTarget(line, column), let id = documents[line.root]["_id"] else {
            if !isRootID(line, column) { onEditError?(String(localized: "ce champ n'est pas modifiable ici")) }
            return
        }
        if let flag = boolValue(cellValue) {
            chooseBool(row: row, view: view, column: index, current: flag)
        } else if isInlineEditable(cellValue) {
            // The cell shows a short form (a date without its milliseconds, an ObjectId without its wrapper):
            // editing starts from the full value.
            if let cell = table.view(atColumn: view, row: row, makeIfNecessary: false) as? ResultCell {
                cell.field.stringValue = pendingEdit(line, column)?.text ?? cellText(cellValue, truncate: false)
            }
            table.editColumn(view, row: row, with: nil, select: true)
        } else {
            onOpenValue?(id, target.path, cellValue)
        }
    }

    private func chooseBool(row: Int, view: Int, column: Int, current: Bool) {
        let menu = NSMenu()
        for (title, flag) in [(String(localized: "vrai"), true), (String(localized: "faux"), false)] {
            let item = NSMenuItem(title: title, action: #selector(boolChosen(_:)), keyEquivalent: "")
            item.target = self
            item.tag = flag ? 1 : 0
            item.state = flag == current ? .on : .off
            menu.addItem(item)
        }
        boolTarget = (row, column)
        let frame = table.frameOfCell(atColumn: view, row: row)
        menu.popUp(positioning: nil, at: NSPoint(x: frame.minX, y: frame.maxY), in: table)
    }

    @objc private func boolChosen(_ sender: NSMenuItem) {
        guard let target = boolTarget, lines.indices.contains(target.row), columns.indices.contains(target.column),
              let edit = editTarget(lines[target.row], columns[target.column]),
              let id = documents[lines[target.row].root]["_id"] else { return }
        boolTarget = nil
        let flag = sender.tag == 1
        guard boolValue(edit.value) != flag else { return }
        onCommit?(DocumentUpdate(id: id, set: [edit.path: flag], unset: [:]))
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

    // MARK: Dépliage et « Entrer dans »

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        if menu === treeMenu {
            let row = outline.clickedRow
            guard row >= 0 else {
                addPasteItem(to: menu)
                return
            }
            if !outline.selectedRowIndexes.contains(row) {
                outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            }
            addDocumentItems(to: menu, cell: (outline.item(atRow: row) as? TreeNode)?.value, path: nil)
            return
        }
        var row = -1
        var view = -1
        if menu === headerMenu {
            guard let header = table.headerView, let event = NSApp.currentEvent else { return }
            view = header.column(at: header.convert(event.locationInWindow, from: nil))
        } else {
            row = table.clickedRow
            view = table.clickedColumn
            // Under the last row: the empty part of the table still takes a paste.
            guard lines.indices.contains(row) else {
                addPasteItem(to: menu)
                return
            }
            // Right-click acts on the clicked row, as in the Finder.
            if !table.selectedRowIndexes.contains(row) {
                table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            }
            let column = modelColumn(view).map { columns[$0] }
            addDocumentItems(
                to: menu,
                cell: column.flatMap { value(lines[row], $0) },
                path: column.flatMap { trail.isEmpty && !$0.isIndex && !$0.isDocumentID ? (lines[row].base + $0.path).joined(separator: ".") : nil }
            )
        }
        if menu === headerMenu, let index = modelColumn(view), let path = serverSortPath(columns[index]) {
            for (title, direction) in [
                (String(localized: "Trier toute la collection par « \(path) », croissant"), 1),
                (String(localized: "Trier toute la collection par « \(path) », décroissant"), -1),
            ] {
                let item = NSMenuItem(title: title, action: #selector(sortCollectionClicked(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = [path, direction] as [Any]
                menu.addItem(item)
            }
            menu.addItem(.separator())
        }
        if menu === headerMenu, trail.isEmpty, drill.isEmpty, layoutKey != nil {
            addLayoutItems(to: menu, view: view)
        }
        guard let index = modelColumn(view) else { return }
        if menu === cellMenu { menu.addItem(.separator()) }
        let column = columns[index]
        if canExpand(column) {
            let item = NSMenuItem(title: String(localized: "Déplier « \(column.id) » en colonnes"), action: #selector(expandClicked(_:)), keyEquivalent: "")
            item.target = self
            item.tag = index
            menu.addItem(item)
        }
        if let parent = column.parent {
            let parentPath = parent.joined(separator: ".")
            let item = NSMenuItem(title: String(localized: "Replier « \(parentPath) »"), action: #selector(collapseClicked(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = parent
            menu.addItem(item)
        }
        if trail.isEmpty, !column.isDocumentID, lines.indices.contains(row), let cellValue = value(lines[row], column), isContainer(cellValue) {
            let item = NSMenuItem(title: String(localized: "Ouvrir « \(column.id) » en colonnes"), action: #selector(openInColumnsClicked(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = lines[row].base + column.path
            menu.addItem(item)
        }
        if drill.isEmpty, lines.indices.contains(row), let cellValue = value(lines[row], column), isContainer(cellValue) {
            let item = NSMenuItem(title: String(localized: "Entrer dans « \(column.id) »"), action: #selector(stepClicked(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = [row, index]
            menu.addItem(item)
        }
    }

    /// Hide this column, show the hidden ones, back to the default order: kept per collection.
    private func addLayoutItems(to menu: NSMenu, view: Int) {
        if let index = modelColumn(view), columns[index].id != "_id" {
            let hide = NSMenuItem(title: String(localized: "Masquer « \(columns[index].id) »"), action: #selector(hideColumnClicked(_:)), keyEquivalent: "")
            hide.target = self
            hide.tag = view
            menu.addItem(hide)
        }
        let hidden = table.tableColumns.filter(\.isHidden).count
        if hidden > 0 {
            let show = NSMenuItem(
                title: String(localized: "Afficher les colonnes masquées (\(hidden))"), action: #selector(showHiddenColumnsClicked(_:)), keyEquivalent: ""
            )
            show.target = self
            menu.addItem(show)
        }
        if savedLayout() != nil {
            let reset = NSMenuItem(title: String(localized: "Ordre des colonnes par défaut"), action: #selector(defaultLayoutClicked(_:)), keyEquivalent: "")
            reset.target = self
            menu.addItem(reset)
        }
        if !menu.items.isEmpty { menu.addItem(.separator()) }
    }

    /// « Coller des documents… » : inserts the clipboard's documents in the collection on screen.
    private func addPasteItem(to menu: NSMenu) {
        menu.addItem(NSMenuItem(title: String(localized: "Coller des documents…"), action: #selector(MainWindowController.pasteDocuments(_:)), keyEquivalent: ""))
    }

    /// The actions on the clicked document. The window's actions (open, duplicate, copy, delete) take the selection.
    private func addDocumentItems(to menu: NSMenu, cell: Any?, path: String?) {
        func windowItem(_ title: String, _ action: Selector) {
            menu.addItem(NSMenuItem(title: title, action: action, keyEquivalent: ""))
        }
        func localItem(_ title: String, _ action: Selector, _ object: Any?) {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            item.representedObject = object
            menu.addItem(item)
        }
        let atTop = !isSteppedInto
        if atTop {
            windowItem(String(localized: "Modifier le document (JSON)…"), #selector(MainWindowController.editDocument(_:)))
            if selectedDocumentCount > 1 {
                windowItem(
                    String(localized: "Modifier les \(selectedDocumentCount) documents sélectionnés…"), #selector(MainWindowController.editSelection(_:))
                )
            }
            windowItem(String(localized: "Dupliquer le document…"), #selector(MainWindowController.duplicateDocument(_:)))
            menu.addItem(.separator())
            windowItem(String(localized: "Copier le document"), #selector(MainWindowController.copyDocuments(_:)))
            addPasteItem(to: menu)
            let export = NSMenuItem(title: String(localized: "Exporter la sélection…"), action: #selector(MainWindowController.exportDocuments(_:)), keyEquivalent: "")
            export.tag = MainWindowController.exportSelectionTag
            menu.addItem(export)
        }
        if let cell, !(cell is NSNull) || path != nil {
            localItem(String(localized: "Copier la valeur"), #selector(copyCellValue(_:)), cell)
        }
        if let path { localItem(String(localized: "Copier le chemin « \(path) »"), #selector(copyCellValue(_:)), path) }
        // The right-clicked row, not the last one of a multiple selection.
        let clicked = showsTree ? selectedDocument() : (document(at: table.clickedRow) ?? selectedDocument())
        if atTop, let id = clicked?["_id"] {
            localItem(String(localized: "Copier l’_id"), #selector(copyCellValue(_:)), id)
        }
        if let path, let cell {
            menu.addItem(.separator())
            localItem(String(localized: "Filtrer sur cette valeur"), #selector(filterOnValue(_:)), [path, cell, "eq"] as [Any])
            localItem(String(localized: "Exclure cette valeur"), #selector(filterOnValue(_:)), [path, cell, "ne"] as [Any])
            if isOrdered(cell) {
                localItem(String(localized: "≥ cette valeur"), #selector(filterOnValue(_:)), [path, cell, "gte"] as [Any])
                localItem(String(localized: "≤ cette valeur"), #selector(filterOnValue(_:)), [path, cell, "lte"] as [Any])
            }
        }
        if atTop {
            menu.addItem(.separator())
            let selectedCount = selectedDocuments().count
            windowItem(
                selectedCount > 1 ? String(localized: "Supprimer les \(selectedCount) documents…") : String(localized: "Supprimer le document…"),
                #selector(MainWindowController.deleteRow(_:))
            )
        }
    }

    @objc private func copyCellValue(_ sender: NSMenuItem) {
        guard let value = sender.representedObject, let text = (value as? String) ?? copyText(value) else { return }
        writeToPasteboard(text)
    }

    @objc private func filterOnValue(_ sender: NSMenuItem) {
        guard let pair = sender.representedObject as? [Any], pair.count == 3, let path = pair[0] as? String, let op = pair[2] as? String else { return }
        afterDroppingEdits { [weak self] in self?.onFilterValue?(path, pair[1], op) }
    }

    /// A number, a text, a date or an ObjectId: what « ≥ » and « ≤ » make sense on.
    private func isOrdered(_ value: Any) -> Bool {
        if let number = value as? NSNumber { return CFGetTypeID(number) != CFBooleanGetTypeID() }
        if value is String { return true }
        guard let wrapper = value as? [String: Any], wrapper.count == 1, let key = wrapper.keys.first else { return false }
        return ["$date", "$oid", "$numberLong", "$numberDecimal", "$numberDouble"].contains(key)
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.action == #selector(copy(_:)) { return selectionCount > 0 }
        if item.action == #selector(paste(_:)) { return NSPasteboard.general.string(forType: .string) != nil }
        if item.action == #selector(copyValue(_:)) { return selectedFieldValue() != nil }
        return true
    }

    @objc private func expandClicked(_ sender: NSMenuItem) {
        guard columns.indices.contains(sender.tag) else { return }
        expanded[trail.count].insert(columns[sender.tag].path)
        rebuild()
    }

    @objc private func collapseClicked(_ sender: NSMenuItem) {
        guard let parent = sender.representedObject as? [String] else { return }
        expanded[trail.count] = expanded[trail.count].filter { !$0.starts(with: parent) }
        rebuild()
    }

    @objc private func stepClicked(_ sender: NSMenuItem) {
        guard let target = sender.representedObject as? [Int], target.count == 2,
              lines.indices.contains(target[0]), columns.indices.contains(target[1]) else { return }
        let line = lines[target[0]]
        let column = columns[target[1]]
        guard !column.isIndex, isContainer(value(line, column)) else { return }
        var added: [Crumb] = []
        if let index = line.index { added.append(Crumb(label: "[\(index)]", component: String(index))) }
        if !line.wrapped { added.append(contentsOf: column.path.map { Crumb(label: $0, component: $0) }) }
        if trail.isEmpty { trailRow = line.root }
        trail.append(contentsOf: added)
        expanded.append(contentsOf: Array(repeating: [], count: added.count))
        rebuild()
    }

    @objc private func openInColumnsClicked(_ sender: NSMenuItem) {
        guard let path = sender.representedObject as? [String] else { return }
        openInColumns(path)
    }

    /// Opens `path` in columns for every document. The current level's expanded columns are kept for the way back.
    private func openInColumns(_ path: [String]) {
        guard trail.isEmpty, path.count > drill.count else { return }
        for _ in drill.count..<path.count { drillExpanded.append(expanded[0]) }
        drillExpanded = Array(drillExpanded.prefix(path.count))
        drill = path
        expanded[0] = []
        rebuild()
    }

    @objc private func crumbClicked(_ sender: NSButton) {
        let depth = sender.tag
        if !drill.isEmpty {
            guard depth < drill.count else { return }
            expanded[0] = drillExpanded.indices.contains(depth) ? drillExpanded[depth] : []
            drill = Array(drill.prefix(depth))
            drillExpanded = Array(drillExpanded.prefix(depth))
            rebuild()
            return
        }
        guard depth < trail.count else { return }
        trail = Array(trail.prefix(depth))
        expanded = Array(expanded.prefix(depth + 1))
        rebuild()
    }

    private func updateCrumbs() {
        for view in crumbBar.arrangedSubviews {
            crumbBar.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        let visible = (!trail.isEmpty || !drill.isEmpty) && !showsTree
        crumbBar.isHidden = !visible
        crumbHeight.constant = visible ? 26 : 0
        guard visible else { return }
        let labels = [rootTitle] + (drill.isEmpty ? trail.map(\.label) : drill)
        for (depth, label) in labels.enumerated() {
            if depth > 0 {
                let separator = NSTextField(labelWithString: "›")
                separator.textColor = .tertiaryLabelColor
                crumbBar.addArrangedSubview(separator)
            }
            if depth == labels.count - 1 {
                let current = NSTextField(labelWithString: label)
                current.font = .systemFont(ofSize: 12, weight: .semibold)
                crumbBar.addArrangedSubview(current)
            } else {
                let button = NSButton(title: label, target: self, action: #selector(crumbClicked(_:)))
                button.isBordered = false
                button.attributedTitle = NSAttributedString(string: label, attributes: [
                    .foregroundColor: NSColor.controlAccentColor,
                    .font: NSFont.systemFont(ofSize: 12),
                ])
                button.tag = depth
                button.setAccessibilityLabel(String(localized: "Remonter à \(label)"))
                crumbBar.addArrangedSubview(button)
            }
        }
    }

    // MARK: Modèle affiché

    // MARK: Rechercher (⌘F)

    private func canFind(_ tag: Int) -> Bool {
        switch NSTextFinder.Action(rawValue: tag) {
        case .showFindInterface: return true
        case .nextMatch, .previousMatch: return !findBar.isHidden && !findBar.query.isEmpty
        case .hideFindInterface: return !findBar.isHidden
        default: return false
        }
    }

    private func performFind(_ tag: Int) {
        switch NSTextFinder.Action(rawValue: tag) {
        case .showFindInterface: showFind()
        case .nextMatch: findNext(forward: true)
        case .previousMatch: findNext(forward: false)
        case .hideFindInterface: hideFind()
        default: break
        }
    }

    /// Opens the bar (or goes back to it) with its text selected.
    func showFind() {
        if findBar.isHidden {
            findBar.isHidden = false
            findHeight.constant = ResultsFindBar.height
            treeSource.matches = { [weak self] in self?.findMatches($0) ?? false }
        }
        findBar.focus()
        updateFindCount()
    }

    private func hideFind() {
        guard !findBar.isHidden else { return }
        findBar.isHidden = true
        findHeight.constant = 0
        currentTableMatch = nil
        currentTreeMatch = nil
        treeSource.current = nil
        treeSource.matches = nil
        redrawMatches()
        window?.makeFirstResponder(showsTree ? outline : table)
    }

    /// Whether a cell's text holds the text searched: case and accents ignored, as in the Finder.
    private func findMatches(_ text: String) -> Bool {
        let query = findBar.isHidden ? "" : findBar.query
        guard !query.isEmpty else { return false }
        return text.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil
    }

    private func findChanged() {
        currentTableMatch = nil
        currentTreeMatch = nil
        treeSource.current = nil
        redrawMatches()
        updateFindCount()
        // As in Safari: typing goes to the first match.
        if !findBar.query.isEmpty { findNext(forward: true, keepFocus: true) }
    }

    private func redrawMatches() {
        if showsTree {
            outline.reloadData(forRowIndexes: IndexSet(integersIn: 0..<outline.numberOfRows), columnIndexes: IndexSet(integersIn: 0..<outline.numberOfColumns))
        } else {
            table.reloadData(forRowIndexes: IndexSet(integersIn: 0..<table.numberOfRows), columnIndexes: IndexSet(integersIn: 0..<table.numberOfColumns))
        }
    }

    /// The matching cells of the table, row by row in the order of the columns on screen: (row, column index).
    private func tableMatches() -> [(row: Int, column: Int)] {
        let visible = table.tableColumns.filter { !$0.isHidden }.compactMap { Int($0.identifier.rawValue) }.filter { columns.indices.contains($0) }
        var found: [(row: Int, column: Int)] = []
        for (row, line) in lines.enumerated() {
            for index in visible {
                let column = columns[index]
                let text = pendingEdit(line, column)?.text ?? displayText(value(line, column))
                if findMatches(text) { found.append((row, index)) }
            }
        }
        return found
    }

    /// The matching nodes of the tree, depth first, each with the nodes above it.
    private func treeMatches() -> [[TreeNode]] {
        var found: [[TreeNode]] = []
        func visit(_ node: TreeNode, _ path: [TreeNode]) {
            let path = path + [node]
            if findMatches(node.label) || (node.children.isEmpty && findMatches(node.valueText)) { found.append(path) }
            for child in node.children { visit(child, path) }
        }
        for root in treeSource.roots { visit(root, []) }
        return found
    }

    private func updateFindCount() {
        guard !findBar.isHidden else { return }
        guard !findBar.query.isEmpty else { return findBar.setCount(nil) }
        if showsTree {
            let found = treeMatches()
            let position = currentTreeMatch.flatMap { current in found.firstIndex { $0.last === current } }
            findBar.setCount((position.map { $0 + 1 }, found.count))
        } else {
            let found = tableMatches()
            let position = currentTableMatch.flatMap { current in found.firstIndex { $0 == current } }
            findBar.setCount((position.map { $0 + 1 }, found.count))
        }
    }

    /// Goes to the next (or previous) match after the one reached last, or after the selection; wraps around.
    private func findNext(forward: Bool, keepFocus: Bool = false) {
        if findBar.isHidden || findBar.query.isEmpty { return showFind() }
        if showsTree {
            let found = treeMatches()
            guard !found.isEmpty else { NSSound.beep(); return updateFindCount() }
            let from = currentTreeMatch.flatMap { current in found.firstIndex { $0.last === current } }
            let index = from.map { (forward ? $0 + 1 : $0 - 1 + found.count) % found.count } ?? (forward ? 0 : found.count - 1)
            let path = found[index]
            for node in path.dropLast() { outline.expandItem(node) }
            currentTreeMatch = path.last
            treeSource.current = path.last
            let row = outline.row(forItem: path.last)
            if row >= 0 {
                outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
                outline.scrollRowToVisible(row)
            }
            redrawMatches()
        } else {
            let found = tableMatches()
            guard !found.isEmpty else { NSSound.beep(); return updateFindCount() }
            let from = currentTableMatch.flatMap { current in found.firstIndex { $0 == current } }
            let index: Int
            if let from {
                index = (forward ? from + 1 : from - 1 + found.count) % found.count
            } else if table.selectedRow >= 0 {
                // From the selected row: the first match below it (or above, going back).
                let selected = table.selectedRow
                index = forward
                    ? found.firstIndex { $0.row > selected } ?? 0
                    : found.lastIndex { $0.row < selected } ?? found.count - 1
            } else {
                index = forward ? 0 : found.count - 1
            }
            let match = found[index]
            currentTableMatch = match
            table.selectRowIndexes(IndexSet(integer: match.row), byExtendingSelection: false)
            table.scrollRowToVisible(match.row)
            if let column = table.tableColumns.firstIndex(where: { $0.identifier.rawValue == String(match.column) }) {
                table.scrollColumnToVisible(column)
            }
            redrawMatches()
        }
        updateFindCount()
        if keepFocus { findBar.keepFocus() }
    }

    private func rebuild() {
        lines = sortedLines(makeLines())
        columns = makeColumns()
        table.pressedColumn = -1
        buildingColumns = true
        defer { buildingColumns = false }
        table.tableColumns.forEach { table.removeTableColumn($0) }
        let layout = savedLayout()
        for index in viewOrder(layout) {
            let column = columns[index]
            let tableColumn = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(String(index)))
            let header = TypeHeaderCell(textCell: column.id)
            header.font = .systemFont(ofSize: 11.5, weight: .semibold)
            header.symbolName = symbol(for: column)
            tableColumn.headerCell = header
            tableColumn.width = fittingWidth(column, lines: lines.prefix(50), limit: 320)
            tableColumn.minWidth = column.isIndex ? 40 : 60
            tableColumn.isHidden = column.id != "_id" && layout?.hidden.contains(column.id) == true
            if !column.isIndex {
                tableColumn.sortDescriptorPrototype = NSSortDescriptor(key: String(index), ascending: true)
            }
            table.addTableColumn(tableColumn)
        }
        // The header shows the sort of the rows on screen, when its column is still there.
        if let localSort, let index = columns.firstIndex(where: { $0.path == localSort.path && $0.isDocumentID == localSort.documentID && !$0.residual }) {
            table.sortDescriptors = [NSSortDescriptor(key: String(index), ascending: localSort.ascending)]
        } else {
            table.sortDescriptors = []
        }
        table.reloadData()
        updateCrumbs()
        onSelection?(0)
        updateFindCount()
    }

    // MARK: Tri

    /// A click on a header sorts the whole collection on the server, as in Studio 3T: sorting only the page on screen
    /// looked sorted while it was not. With ⌥, or where the server cannot sort (inside a document, an aggregation),
    /// the rows on screen.
    func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
        guard !buildingColumns, let descriptor = tableView.sortDescriptors.first, let key = descriptor.key,
              let index = Int(key), columns.indices.contains(index) else { return }
        let column = columns[index]
        if !NSEvent.modifierFlags.contains(.option), let path = serverSortPath(column) {
            sortCollection(path, descriptor.ascending ? 1 : -1) { [weak self] in
                // Kept the edits: the header goes back to the sort it showed.
                guard let self else { return }
                self.buildingColumns = true
                tableView.sortDescriptors = oldDescriptors
                self.buildingColumns = false
            }
            return
        }
        localSort = (column.path, column.isDocumentID, descriptor.ascending)
        lines = sortedLines(lines)
        table.reloadData()
        onLocalSort?(column.id)
    }

    private func sortedLines(_ unsorted: [Line]) -> [Line] {
        guard let localSort else { return unsorted }
        let column = Column(path: localSort.path, id: "", isDocumentID: localSort.documentID)
        let keyed = unsorted.enumerated().map { (offset: $0.offset, line: $0.element, key: sortKey(value($0.element, column))) }
        return keyed.sorted { a, b in
            let order = compareSortKeys(a.key, b.key)
            if order == .orderedSame { return a.offset < b.offset }
            return localSort.ascending ? order == .orderedAscending : order == .orderedDescending
        }.map(\.line)
    }

    /// The path the server sorts on for this column: the field from the top of the document.
    private func serverSortPath(_ column: Column) -> String? {
        guard trail.isEmpty, layoutKey != nil, !column.isIndex, !column.residual else { return nil }
        let parts = column.isDocumentID ? ["_id"] : drill + column.path
        guard !parts.isEmpty, !parts.contains(where: { $0.isEmpty || $0.hasPrefix("$") }) else { return nil }
        return parts.joined(separator: ".")
    }

    private func sortCollection(_ path: String, _ direction: Int, kept: @escaping () -> Void = {}) {
        afterDroppingEdits(kept: kept) { [weak self] in
            guard let self else { return }
            self.localSort = nil
            self.buildingColumns = true
            self.table.sortDescriptors = []
            self.buildingColumns = false
            self.onSortCollection?(path, direction)
        }
    }

    @objc private func sortCollectionClicked(_ sender: NSMenuItem) {
        guard let pair = sender.representedObject as? [Any], pair.count == 2,
              let path = pair[0] as? String, let direction = pair[1] as? Int else { return }
        sortCollection(path, direction)
    }

    // MARK: Largeur et disposition des colonnes

    private var buildingColumns = false

    /// The width of a column's content: its header and the values of `lines`, between 60 pt and `limit`.
    private func fittingWidth(_ column: Column, lines: ArraySlice<Line>, limit: CGFloat) -> CGFloat {
        if column.isIndex { return 56 }
        let header = (column.id as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 11.5, weight: .semibold)]).width + 26
        var widest = header
        for line in lines {
            let cellValue = value(line, column)
            var text = displayText(cellValue)
            if text.count > 80 { text = String(text.prefix(80)) }
            var width = (text as NSString).size(withAttributes: [.font: resultFont]).width + 14
            if boolValue(cellValue) != nil || isContainer(cellValue) { width += 15 }
            if imageThumbnail(cellValue) != nil { width += 22 }
            widest = max(widest, width)
            if widest >= limit { break }
        }
        return min(max(widest.rounded(.up), 60), limit)
    }

    /// Double-click on a column's edge: as wide as its widest value.
    func tableView(_ tableView: NSTableView, sizeToFitWidthOfColumn column: Int) -> CGFloat {
        guard let index = modelColumn(column) else { return tableView.tableColumns[column].width }
        return fittingWidth(columns[index], lines: lines[...], limit: 640)
    }

    private struct Layout {
        var order: [String]
        var hidden: [String]
    }

    private static let layoutsKey = "Lucarne.columnLayouts"

    /// The order and hidden columns chosen for this collection, at the top level only.
    private func savedLayout() -> Layout? {
        guard trail.isEmpty, drill.isEmpty, let layoutKey,
              let stored = (UserDefaults.standard.dictionary(forKey: Self.layoutsKey) as? [String: [String: [String]]])?[layoutKey]
        else { return nil }
        return Layout(order: stored["order"] ?? [], hidden: stored["hidden"] ?? [])
    }

    private func saveLayout(_ layout: Layout?) {
        guard trail.isEmpty, drill.isEmpty, let layoutKey else { return }
        var all = UserDefaults.standard.dictionary(forKey: Self.layoutsKey) as? [String: [String: [String]]] ?? [:]
        all[layoutKey] = layout.map { ["order": $0.order, "hidden": $0.hidden] }
        UserDefaults.standard.set(all, forKey: Self.layoutsKey)
    }

    /// The model's columns in the saved order: those the saved order names first, the new ones after, as
    /// the default order places them.
    private func viewOrder(_ layout: Layout?) -> [Int] {
        guard let layout, !layout.order.isEmpty else { return Array(columns.indices) }
        let position = Dictionary(layout.order.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        return columns.indices.sorted { a, b in
            let pa = position[columns[a].id] ?? Int.max, pb = position[columns[b].id] ?? Int.max
            return pa != pb ? pa < pb : a < b
        }
    }

    /// The layout on screen: column order, and the hidden ones.
    private func currentLayout() -> Layout {
        let shown = table.tableColumns.compactMap { tableColumn in
            Int(tableColumn.identifier.rawValue).flatMap { columns.indices.contains($0) ? columns[$0] : nil }.map { ($0.id, tableColumn.isHidden) }
        }
        return Layout(order: shown.map(\.0), hidden: shown.filter(\.1).map(\.0))
    }

    func tableViewColumnDidMove(_ notification: Notification) {
        guard !buildingColumns else { return }
        saveLayout(currentLayout())
    }

    @objc private func hideColumnClicked(_ sender: NSMenuItem) {
        guard table.tableColumns.indices.contains(sender.tag) else { return }
        table.tableColumns[sender.tag].isHidden = true
        saveLayout(currentLayout())
    }

    @objc private func showHiddenColumnsClicked(_ sender: Any?) {
        table.tableColumns.forEach { $0.isHidden = false }
        saveLayout(currentLayout())
    }

    @objc private func defaultLayoutClicked(_ sender: Any?) {
        saveLayout(nil)
        rebuild()
    }

    private func makeLines() -> [Line] {
        guard !trail.isEmpty else {
            guard !drill.isEmpty else {
                return documents.enumerated().map { Line(root: $0.offset, base: [], fields: $0.element, index: nil, wrapped: false) }
            }
            // One row per document: the opened field's keys, or its array's elements under "0", "1"…
            return documents.enumerated().map { position, document in
                let target = resolve(document, drill)
                var fields: [String: Any] = [:]
                if isSubdocument(target), let object = target as? [String: Any] {
                    fields = object
                } else if let array = target as? [Any] {
                    for (index, element) in array.enumerated() { fields[String(index)] = element }
                }
                return Line(root: position, base: drill, fields: fields, index: nil, wrapped: false)
            }
        }
        let base = trail.map(\.component)
        guard documents.indices.contains(trailRow), let target = resolve(documents[trailRow], base) else { return [] }
        if isSubdocument(target), let fields = target as? [String: Any] {
            return [Line(root: trailRow, base: base, fields: fields, index: nil, wrapped: false)]
        }
        guard let array = target as? [Any] else { return [] }
        let allDocuments = array.allSatisfy { isSubdocument($0) }
        return array.enumerated().map { position, element in
            Line(
                root: trailRow,
                base: base + [String(position)],
                fields: allDocuments ? (element as? [String: Any] ?? [:]) : ["valeur": element],
                index: position,
                wrapped: !allDocuments
            )
        }
    }

    private func makeColumns() -> [Column] {
        var result: [Column] = []
        if lines.contains(where: { $0.index != nil }) {
            result.append(Column(path: ["#"], id: "#", isIndex: true))
        }
        if !drill.isEmpty {
            result.append(Column(path: [], id: "_id", isDocumentID: true))
        }
        var keys = lines.contains(where: { $0.wrapped }) ? ["valeur"] : columnKeys(in: lines.map(\.fields), order: trail.isEmpty && drill.isEmpty ? fields : [])
        // An array opened in columns: its indices in numeric order, 0, 1, 2… 10.
        if !drill.isEmpty, keys.allSatisfy({ Int($0) != nil }) {
            keys.sort { Int($0)! < Int($1)! }
        }
        for key in keys { appendColumns(path: [key], parent: nil, into: &result) }
        return result
    }

    private func appendColumns(path: [String], parent: [String]?, into result: inout [Column]) {
        let plain = Column(path: path, id: path.joined(separator: "."), parent: parent)
        guard expanded[trail.count].contains(path) else {
            result.append(plain)
            return
        }
        let children = columnKeys(in: lines.compactMap { line in
            let found = lookup(line, path).value
            return isSubdocument(found) ? found as? [String: Any] : nil
        })
        guard !children.isEmpty else {
            result.append(plain)
            return
        }
        if lines.contains(where: { line in
            let found = lookup(line, path).value
            return found != nil && !isSubdocument(found)
        }) {
            result.append(Column(path: path, id: plain.id, parent: path, residual: true))
        }
        for child in children { appendColumns(path: path + [child], parent: path, into: &result) }
    }

    private func canExpand(_ column: Column) -> Bool {
        guard !column.isIndex, !column.isDocumentID, !column.residual, !lines.contains(where: { $0.wrapped }) else { return false }
        return lines.contains { line in
            guard let found = lookup(line, column.path).value as? [String: Any] else { return false }
            return isSubdocument(found) && !found.isEmpty
        }
    }

    private func modelColumn(_ view: Int) -> Int? {
        guard table.tableColumns.indices.contains(view),
              let index = Int(table.tableColumns[view].identifier.rawValue),
              columns.indices.contains(index) else { return nil }
        return index
    }

    private func lookup(_ line: Line, _ path: [String]) -> (value: Any?, writable: Bool) {
        var current: Any? = line.fields
        for key in path {
            guard let dictionary = current as? [String: Any] else { return (nil, false) }
            current = dictionary[key]
        }
        return (current, true)
    }

    private func value(_ line: Line, _ column: Column) -> Any? {
        if column.isIndex { return line.index.map { NSNumber(value: $0) } }
        if column.isDocumentID { return documents.indices.contains(line.root) ? documents[line.root]["_id"] : nil }
        let found = lookup(line, column.path).value
        return column.residual && isSubdocument(found) ? nil : found
    }

    private func isRootID(_ line: Line, _ column: Column) -> Bool {
        column.isDocumentID || (line.base + (line.wrapped ? [] : column.path)).first == "_id"
    }

    // Chemin Mongo d'une cellule (`a.b`, `tags.3.name`), nil si elle ne peut pas s'écrire.
    private func mongoPath(_ line: Line, _ column: Column) -> String? {
        guard !column.isIndex, !column.isDocumentID, !line.wrapped || column.path.count == 1 else { return nil }
        let parts = line.base + (line.wrapped ? [] : column.path)
        guard let first = parts.first, first != "_id",
              !parts.contains(where: { $0.isEmpty || $0.contains(".") || $0.hasPrefix("$") }) else { return nil }
        return parts.joined(separator: ".")
    }

    private func editTarget(_ line: Line, _ column: Column) -> (path: String, value: Any?)? {
        guard let path = mongoPath(line, column) else { return nil }
        let found = lookup(line, column.path)
        guard found.writable, !(column.residual && isSubdocument(found.value)) else { return nil }
        return (path, value(line, column))
    }

    private func symbol(for column: Column) -> String {
        if column.isIndex { return "number" }
        for line in lines {
            if let symbol = valueSymbol(value(line, column)) { return symbol }
        }
        return "square"
    }
}

/// What a cell sorts by: missing and null first, then booleans, numbers, dates, text, and the rest by its text.
private enum SortKey {
    case missing
    case flag(Bool)
    case number(Double)
    case date(String)
    case text(String)

    var rank: Int {
        switch self {
        case .missing: return 0
        case .flag: return 1
        case .number: return 2
        case .date: return 3
        case .text: return 4
        }
    }
}

private func sortKey(_ value: Any?) -> SortKey {
    if value == nil || value is NSNull { return .missing }
    if let flag = boolValue(value) { return .flag(flag) }
    if let number = value as? NSNumber { return .number(number.doubleValue) }
    if let object = value as? [String: Any], object.count == 1,
       let text = (object["$numberLong"] ?? object["$numberDecimal"] ?? object["$numberDouble"] ?? object["$numberInt"]) as? String,
       let number = Double(text) {
        return .number(number)
    }
    if let date = dateText(value) { return .date(date) }
    if let text = value as? String { return .text(text) }
    return .text(cellText(value, truncate: false))
}

private func compareSortKeys(_ a: SortKey, _ b: SortKey) -> ComparisonResult {
    if a.rank != b.rank { return a.rank < b.rank ? .orderedAscending : .orderedDescending }
    switch (a, b) {
    case (.flag(let x), .flag(let y)):
        return x == y ? .orderedSame : (!x ? .orderedAscending : .orderedDescending)
    case (.number(let x), .number(let y)):
        return x == y ? .orderedSame : (x < y ? .orderedAscending : .orderedDescending)
    case (.date(let x), .date(let y)):
        return x == y ? .orderedSame : (x < y ? .orderedAscending : .orderedDescending)
    case (.text(let x), .text(let y)):
        return x.localizedStandardCompare(y)
    default:
        return .orderedSame
    }
}

private func isSubdocument(_ value: Any?) -> Bool {
    guard let object = value as? [String: Any] else { return false }
    return !object.keys.contains { $0.hasPrefix("$") }
}

private func isContainer(_ value: Any?) -> Bool {
    isSubdocument(value) || value is [Any]
}

private func copyText(_ value: Any) -> String? {
    if let object = value as? [String: Any], object.count == 1 {
        if let oid = object["$oid"] as? String { return oid }
        for key in ["$numberLong", "$numberDecimal", "$numberInt", "$numberDouble"] {
            if let number = object[key] as? String { return number }
        }
    }
    return dateText(value) ?? prettyJSON(value)
}

private func resolve(_ value: Any?, _ components: [String]) -> Any? {
    var current = value
    for component in components {
        if let object = current as? [String: Any] {
            current = object[component]
        } else if let array = current as? [Any], let index = Int(component), array.indices.contains(index) {
            current = array[index]
        } else {
            return nil
        }
    }
    return current
}

// Un nœud de la vue arbre : un document, un champ, un élément de tableau ou une valeur EJSON (feuille).
private final class TreeNode {
    let label: String
    let value: Any?
    let root: Int
    /// The documents' field order, on a document's own node only.
    var order: [String] = []

    init(label: String, value: Any?, root: Int) {
        self.label = label
        self.value = value
        self.root = root
    }

    lazy var children: [TreeNode] = {
        if isSubdocument(value), let object = value as? [String: Any] {
            return columnKeys(in: [object], order: order).map { TreeNode(label: $0, value: object[$0], root: root) }
        }
        if let array = value as? [Any] {
            return array.enumerated().map { TreeNode(label: "[\($0.offset)]", value: $0.element, root: root) }
        }
        return []
    }()

    var valueText: String {
        if isSubdocument(value), let object = value as? [String: Any] {
            let fieldCount = countText(object.count, one: String(localized: "champ"), many: String(localized: "champs"))
            return "{ \(fieldCount) }"
        }
        if let array = value as? [Any] {
            let itemCount = countText(array.count, one: String(localized: "élément"), many: String(localized: "éléments"))
            return "[ \(itemCount) ]"
        }
        return displayText(value)
    }

    var typeText: String {
        guard let value else { return "" }
        if value is NSNull { return "null" }
        if value is String { return String(localized: "Chaîne") }
        if let number = value as? NSNumber {
            if boolValue(number) != nil { return String(localized: "Booléen") }
            return CFNumberIsFloatType(number) ? "Double" : String(localized: "Entier")
        }
        if let object = value as? [String: Any] {
            let names = [
                "$oid": "ObjectId", "$date": "Date", "$numberLong": "Long", "$numberDecimal": "Decimal128",
                "$numberInt": "Int32", "$numberDouble": "Double", "$binary": String(localized: "Binaire"),
                "$regularExpression": "Regex", "$timestamp": "Timestamp",
            ]
            if let name = names.first(where: { object[$0.key] != nil })?.value { return name }
            return isSubdocument(object) ? String(localized: "Document") : "EJSON"
        }
        return value is [Any] ? String(localized: "Tableau") : ""
    }
}

private final class TreeSource: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate {
    var roots: [TreeNode] = []
    var onSelection: ((Int) -> Void)?
    /// ⌘F: whether a text matches what is searched, and the node reached last.
    var matches: ((String) -> Bool)?
    weak var current: TreeNode?

    func selectedRoots(in outline: NSOutlineView) -> Set<Int> {
        Set(outline.selectedRowIndexes.compactMap { (outline.item(atRow: $0) as? TreeNode)?.root })
    }

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        guard let item else { return roots.count }
        return (item as? TreeNode)?.children.count ?? 0
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        guard let item else { return roots[index] }
        return (item as! TreeNode).children[index]
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        !((item as? TreeNode)?.children.isEmpty ?? true)
    }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let node = item as? TreeNode, let id = tableColumn?.identifier.rawValue else { return nil }
        let identifier = NSUserInterfaceItemIdentifier("tree.\(id)")
        let cell = outlineView.makeView(withIdentifier: identifier, owner: nil) as? ResultCell ?? {
            let cell = ResultCell()
            cell.identifier = identifier
            cell.field.isEditable = false
            return cell
        }()
        cell.field.isSelectable = true
        cell.setIcon(nil)
        switch id {
        case "field":
            cell.field.stringValue = node.label
            cell.setIcon(valueSymbol(node.value).flatMap { typeIcon($0, pointSize: 10) })
        case "value":
            cell.field.stringValue = node.valueText
        default:
            cell.field.stringValue = node.typeText
        }
        let found = id != "type" && matches?(cell.field.stringValue) == true
        cell.match = found ? (node === current ? .current : .other) : .none
        cell.field.font = id == "type" ? .systemFont(ofSize: 11) : resultFont
        cell.field.textColor = id == "type" ? .secondaryLabelColor : .labelColor
        let spoken = "\(node.label), \(node.valueText), \(node.typeText)"
        cell.setAccessibilityElement(true)
        cell.setAccessibilityRole(.cell)
        cell.setAccessibilityLabel(spoken)
        cell.field.setAccessibilityLabel(spoken)
        return cell
    }

    func outlineViewSelectionDidChange(_ notification: Notification) {
        guard let outline = notification.object as? NSOutlineView else { return }
        onSelection?(selectedRoots(in: outline).count)
    }
}

/// The text of the results: the system's sans-serif, easier to read than a code font, with digits of equal
/// width so that numbers and dates line up from row to row.
let resultFont = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .regular)

private final class ResultCell: NSTableCellView {
    let icon = NSImageView()
    let field = NSTextField()
    private var iconWidth: NSLayoutConstraint!
    private var iconHeight: NSLayoutConstraint!
    private var iconGap: NSLayoutConstraint!

    /// An edit not saved yet: the cell is tinted until ⌘S.
    var isPending = false {
        didSet { if isPending != oldValue { needsDisplay = true } }
    }

    /// The text found by ⌘F: every matching cell, and the one « Suivant » reached.
    var match = FindMatch.none {
        didSet { if match != oldValue { needsDisplay = true } }
    }

    override func draw(_ dirtyRect: NSRect) {
        switch match {
        case .none: break
        case .other:
            NSColor.systemYellow.withAlphaComponent(0.3).setFill()
            bounds.fill()
        case .current:
            NSColor.systemYellow.withAlphaComponent(0.75).setFill()
            bounds.fill()
        }
        guard isPending else { return }
        NSColor.systemYellow.withAlphaComponent(0.28).setFill()
        bounds.fill()
        NSColor.systemOrange.withAlphaComponent(0.8).setFill()
        NSRect(x: 0, y: 0, width: 2, height: bounds.height).fill()
    }

    /// No image: the text starts at the cell's edge instead of after an empty slot.
    func setIcon(_ image: NSImage?, size: CGFloat = 11, tint: NSColor = .tertiaryLabelColor) {
        icon.image = image
        icon.contentTintColor = tint
        iconWidth.constant = image == nil ? 0 : size
        iconHeight.constant = size
        iconGap.constant = image == nil ? 0 : 4
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        icon.imageScaling = .scaleProportionallyDown
        icon.contentTintColor = .tertiaryLabelColor
        icon.translatesAutoresizingMaskIntoConstraints = false
        field.isBordered = false
        field.drawsBackground = false
        field.font = resultFont
        field.lineBreakMode = .byTruncatingTail
        field.translatesAutoresizingMaskIntoConstraints = false
        addSubview(icon)
        addSubview(field)
        textField = field
        icon.setAccessibilityElement(false)
        iconWidth = icon.widthAnchor.constraint(equalToConstant: 11)
        iconHeight = icon.heightAnchor.constraint(equalToConstant: 11)
        iconGap = field.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 4)
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconWidth,
            iconHeight,
            iconGap,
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

/// ⌘F, ⌘G and ⇧⌘G of the Edit menu reach the results through the focused table or tree.
private func findTag(_ sender: Any?) -> Int? {
    (sender as? NSValidatedUserInterfaceItem)?.tag
}

private final class DragTable: NSTableView {
    var pressedColumn = -1
    var onFind: ((Int) -> Void)?
    var canFind: ((Int) -> Bool)?

    override func performTextFinderAction(_ sender: Any?) {
        if let tag = findTag(sender) { onFind?(tag) }
    }

    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(performTextFinderAction(_:)) { return canFind?(item.tag) ?? false }
        return super.validateUserInterfaceItem(item)
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        pressedColumn = column(at: point)
        super.mouseDown(with: event)
    }

    override func keyDown(with event: NSEvent) {
        if sendDeleteRow(event, from: self) { return }
        super.keyDown(with: event)
    }

    /// Column rules only as far as the last document, not down the empty space below it.
    override func drawGrid(inClipRect clipRect: NSRect) {
        guard numberOfColumns > 1, numberOfRows > 0 else { return }
        let bottom = min(clipRect.maxY, rect(ofRow: numberOfRows - 1).maxY)
        guard bottom > clipRect.minY else { return }
        NSColor.separatorColor.withAlphaComponent(0.18).setStroke()
        let path = NSBezierPath()
        path.lineWidth = 1
        for index in 0..<(numberOfColumns - 1) {
            let rect = rect(ofColumn: index)
            let x = floor(rect.maxX) - 0.5
            path.move(to: NSPoint(x: x, y: clipRect.minY))
            path.line(to: NSPoint(x: x, y: bottom))
        }
        path.stroke()
    }

    /// Stripes on the documents only; below them the table stays plain.
    override func drawBackground(inClipRect clipRect: NSRect) {
        NSColor.controlBackgroundColor.setFill()
        clipRect.fill()
        guard usesAlternatingRowBackgroundColors, numberOfRows > 0 else { return }
        let colors = NSColor.alternatingContentBackgroundColors
        let visible = rows(in: clipRect)
        let end = min(NSMaxRange(visible), numberOfRows)
        guard visible.location < end else { return }
        for row in visible.location..<end {
            colors[row % colors.count].setFill()
            rect(ofRow: row).intersection(clipRect).fill()
        }
    }
}

/// The tree of the results: ⌫ deletes the selected documents, as in the table.
private final class DeleteKeyOutline: NSOutlineView {
    var onFind: ((Int) -> Void)?
    var canFind: ((Int) -> Bool)?

    override func performTextFinderAction(_ sender: Any?) {
        if let tag = findTag(sender) { onFind?(tag) }
    }

    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(performTextFinderAction(_:)) { return canFind?(item.tag) ?? false }
        return super.validateUserInterfaceItem(item)
    }

    override func keyDown(with event: NSEvent) {
        if sendDeleteRow(event, from: self) { return }
        super.keyDown(with: event)
    }
}

/// ⌫ or ⌦ (with or without ⌘) on a selection: the window's « Supprimer » through the responder chain.
private func sendDeleteRow(_ event: NSEvent, from view: NSTableView) -> Bool {
    let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
    guard event.keyCode == 51 || event.keyCode == 117, modifiers.isEmpty || modifiers == .command,
          !view.selectedRowIndexes.isEmpty else { return false }
    NSApp.sendAction(#selector(MainWindowController.deleteRow(_:)), to: nil, from: view)
    return true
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

/// The columns of `documents`, by role, then in the documents' own field order (`order`, as stored in
/// MongoDB) within a role, then alphabetically for fields that order does not know:
/// `_id`, `name`, the other naming fields, plain values, large values (objects, arrays, long texts, images),
/// tracking fields (`createdAt`, `updatedBy`…), fields in few documents, technical fields (`__v`, `_x`).
func columnKeys(in documents: [[String: Any]], order: [String] = []) -> [String] {
    var keys = Set<String>()
    var present: [String: Int] = [:]
    var large: [String: Int] = [:]
    for document in documents {
        keys.formUnion(document.keys)
        for (key, value) in document {
            present[key, default: 0] += 1
            if isLargeValue(value) { large[key, default: 0] += 1 }
        }
    }
    var ordered = order.filter { keys.contains($0) }
    ordered += keys.subtracting(ordered).sorted()
    let position = Dictionary(uniqueKeysWithValues: ordered.enumerated().map { ($1, $0) })
    func rank(_ key: String) -> (Int, Int) {
        if key == "_id" { return (0, 0) }
        if key == "name" { return (1, 0) }
        if let naming = namingFields.firstIndex(of: key) { return (2, naming) }
        if key == "__v" || key == "_class" || key.hasPrefix("_") { return (7, 0) }
        if let tracking = trackingRank(key) { return (5, tracking) }
        let count = present[key] ?? 0
        if documents.count >= 10, count * 10 < documents.count { return (6, 0) }
        if count > 0, (large[key] ?? 0) * 2 > count { return (4, 0) }
        return (3, 0)
    }
    return ordered.sorted { a, b in
        let ra = rank(a), rb = rank(b)
        if ra != rb { return ra < rb }
        return position[a]! < position[b]!
    }
}

/// Fields that name a document, right after `name`, in this order.
private let namingFields = ["title", "label", "slug", "email", "code", "type", "status"]

/// `createdAt`, `createdBy`, `updatedAt`, `updatedByName`, `deletedAt`…: created, then updated, then deleted,
/// and within each the date before the author. Nil for any other field (`deleted` alone is a flag).
private func trackingRank(_ key: String) -> Int? {
    let events = [("created", 0), ("updated", 1), ("modified", 1), ("deleted", 2)]
    let details = ["At", "Date", "On", "By", "ById", "ByName"]
    for (prefix, event) in events where key.hasPrefix(prefix) {
        let rest = String(key.dropFirst(prefix.count))
        if let detail = details.firstIndex(of: rest) {
            return event * 10 + detail
        }
    }
    return nil
}

/// A value that takes room without saying much in a cell: an object, an array, a long text, an image or
/// binary data.
private func isLargeValue(_ value: Any) -> Bool {
    if let text = value as? String { return text.count > 200 || text.hasPrefix("data:") }
    if let object = value as? [String: Any], object["$binary"] != nil { return true }
    return !isScalar(value)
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
    if trimmed.isEmpty { return .failure(EditError(message: String(localized: "valeur vide"))) }
    if boolValue(original) != nil {
        guard trimmed == "true" || trimmed == "false" else {
            return .failure(EditError(message: String(localized: "booléen attendu : true ou false")))
        }
        return .success(trimmed == "true")
    }
    if let number = original as? NSNumber {
        if CFNumberIsFloatType(number) {
            guard let double = Double(trimmed), double.isFinite else {
                return .failure(EditError(message: String(localized: "nombre attendu")))
            }
            return .success(["$numberDouble": "\(double)"])
        }
        guard let int = Int(trimmed) else {
            return .failure(EditError(message: String(localized: "entier attendu")))
        }
        return .success(Int(Int32.min) <= int && int <= Int(Int32.max) ? int : ["$numberLong": String(int)])
    }
    if let object = original as? [String: Any], object.count == 1 {
        if object["$numberLong"] != nil {
            guard let long = Int64(trimmed) else { return .failure(EditError(message: String(localized: "entier attendu"))) }
            return .success(["$numberLong": String(long)])
        }
        if object["$numberDecimal"] != nil {
            guard Decimal(string: trimmed, locale: Locale(identifier: "en_US_POSIX")) != nil else {
                return .failure(EditError(message: String(localized: "décimal attendu")))
            }
            return .success(["$numberDecimal": trimmed])
        }
        if object["$oid"] != nil {
            guard trimmed.count == 24, trimmed.allSatisfy(\.isHexDigit) else {
                return .failure(EditError(message: String(localized: "ObjectId attendu : 24 caractères hexadécimaux")))
            }
            return .success(["$oid": trimmed.lowercased()])
        }
        if object["$date"] != nil {
            guard let date = utcDateFormat.date(from: trimmed) ?? parseISO(trimmed) else {
                return .failure(EditError(message: String(localized: "date ISO attendue, par exemple 2024-01-31T10:00:00.000Z")))
            }
            return .success(["$date": isoWithFraction.string(from: date)])
        }
        return .failure(EditError(message: String(localized: "type non modifiable ici")))
    }
    if original == nil || original is NSNull {
        if trimmed == "null" { return .success(NSNull()) }
        if trimmed == "true" { return .success(true) }
        if trimmed == "false" { return .success(false) }
        if let int = Int(trimmed) { return .success(int) }
        if let double = Double(trimmed), double.isFinite { return .success(double) }
        return .success(text)
    }
    return .failure(EditError(message: String(localized: "type non modifiable ici")))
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

/// What a cell shows. Dates short and in UTC (2019-09-25 13:45:12), like the database stores them;
/// ObjectId and long numbers without their Extended JSON wrapper; images as their type and size.
func displayText(_ value: Any?) -> String {
    if let object = value as? [String: Any], object.count == 1 {
        if let instant = dateInstant(object["$date"]) { return shortDateFormatter.string(from: instant) }
        if let id = object["$oid"] as? String { return id }
        for key in ["$numberLong", "$numberDecimal", "$numberInt", "$numberDouble"] {
            if let number = object[key] as? String { return number }
        }
    }
    if let text = value as? String, let image = imageSummary(text) { return image }
    return cellText(value, truncate: false)
}

private let shortDateFormatter: DateFormatter = {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone(identifier: "UTC")
    formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
    return formatter
}()

/// Numbers, plain or in their Extended JSON wrapper, line up on the right.
func isNumeric(_ value: Any?) -> Bool {
    if let number = value as? NSNumber { return CFGetTypeID(number) != CFBooleanGetTypeID() }
    if let object = value as? [String: Any], object.count == 1 {
        return ["$numberLong", "$numberDecimal", "$numberInt", "$numberDouble"].contains { object[$0] != nil }
    }
    return false
}

/// `data:image/png;base64,…` as « image png · 12 ko ».
private func imageSummary(_ text: String) -> String? {
    guard text.hasPrefix("data:image/"), let comma = text.firstIndex(of: ",") else { return nil }
    let kind = text[text.index(text.startIndex, offsetBy: 11)..<comma].split(separator: ";").first.map(String.init) ?? ""
    let bytes = Int64(text.distance(from: comma, to: text.endIndex) * 3 / 4)
    return "image \(kind.replacingOccurrences(of: "svg+xml", with: "svg")) · \(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))"
}

private let thumbnails: NSCache<NSString, NSImage> = {
    let cache = NSCache<NSString, NSImage>()
    cache.totalCostLimit = 64 << 20
    return cache
}()

/// A small picture of a `data:image/…;base64,` value, decoded once.
func imageThumbnail(_ value: Any?) -> NSImage? {
    guard let text = value as? String, text.hasPrefix("data:image/"), text.contains(";base64,"),
          let comma = text.firstIndex(of: ",") else { return nil }
    let key = text as NSString
    if let cached = thumbnails.object(forKey: key) { return cached }
    guard text.count < 4_000_000, let data = Data(base64Encoded: String(text[text.index(after: comma)...]), options: .ignoreUnknownCharacters),
          let image = NSImage(data: data) else { return nil }
    thumbnails.setObject(image, forKey: key, cost: data.count)
    return image
}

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

/// A scroll view that tells when it is pulled on past its end: a deliberate gesture, started while the last row
/// is already in view and held for a good distance. Momentum (a flick that runs on) never counts.
final class OverscrollView: NSScrollView {
    var onPull: (() -> Void)?
    private var pulled: CGFloat = 0
    private var armed = false
    private var fired = false
    private var wheelNotches = 0
    private var lastNotch: Date?
    private static let distance: CGFloat = 200

    private var atBottom: Bool {
        guard let document = documentView else { return false }
        let visible = contentView.documentVisibleRect
        return visible.maxY >= document.bounds.height - 2 && document.bounds.height > visible.height
    }

    override func scrollWheel(with event: NSEvent) {
        let startedAtBottom = atBottom
        super.scrollWheel(with: event)
        if event.phase == .began {
            pulled = 0
            fired = false
            armed = startedAtBottom
        }
        // A mouse wheel has no phases: three more notches down once at the bottom ask for the rest.
        if event.phase.isEmpty, event.momentumPhase.isEmpty {
            guard startedAtBottom, atBottom, event.scrollingDeltaY < 0 else {
                wheelNotches = 0
                return
            }
            if let last = lastNotch, Date().timeIntervalSince(last) > 1.5 { wheelNotches = 0 }
            lastNotch = Date()
            wheelNotches += 1
            if wheelNotches >= 3 {
                wheelNotches = 0
                onPull?()
            }
            return
        }
        // Momentum after the fingers leave: not a pull.
        guard event.momentumPhase.isEmpty, armed, !fired, atBottom else {
            if !atBottom { armed = false }
            return
        }
        // A negative delta scrolls towards the end of the document, whatever the trackpad's direction setting.
        if event.scrollingDeltaY < 0 { pulled -= event.scrollingDeltaY }
        if pulled > Self.distance {
            fired = true
            onPull?()
        }
    }
}


enum FindMatch {
    case none, other, current
}

/// The bar of ⌘F above the results: the text, how many cells hold it, previous and next, Done.
private final class ResultsFindBar: NSView, NSSearchFieldDelegate {
    static let height: CGFloat = 32
    var onChange: (() -> Void)?
    var onNext: (() -> Void)?
    var onPrevious: (() -> Void)?
    var onClose: (() -> Void)?
    private let field = ResultsFindField()
    private let count = NSTextField(labelWithString: "")

    var query: String { field.stringValue.trimmingCharacters(in: .whitespaces) }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        field.placeholderString = String(localized: "Rechercher dans les résultats affichés")
        field.delegate = self
        field.sendsSearchStringImmediately = true
        field.target = self
        field.action = #selector(changed(_:))
        field.onNext = { [weak self] in self?.onNext?() }
        field.onPrevious = { [weak self] in self?.onPrevious?() }
        field.setAccessibilityLabel(String(localized: "Rechercher dans les résultats affichés"))
        count.font = .systemFont(ofSize: 11)
        count.textColor = .secondaryLabelColor
        count.setContentCompressionResistancePriority(.required, for: .horizontal)
        func button(_ symbol: String, _ tip: String, _ action: Selector) -> NSButton {
            let image = NSImage(systemSymbolName: symbol, accessibilityDescription: tip) ?? NSImage()
            let button = NSButton(image: image, target: self, action: action)
            button.bezelStyle = .texturedRounded
            button.toolTip = tip
            button.setAccessibilityLabel(tip)
            return button
        }
        let previous = button("chevron.up", String(localized: "Précédent (⇧⌘G)"), #selector(previousClicked(_:)))
        let next = button("chevron.down", String(localized: "Suivant (⌘G)"), #selector(nextClicked(_:)))
        let done = NSButton(title: String(localized: "Terminé"), target: self, action: #selector(doneClicked(_:)))
        done.bezelStyle = .texturedRounded
        let row = NSStackView(views: [field, count, previous, next, done])
        row.orientation = .horizontal
        row.spacing = 6
        row.alignment = .centerY
        row.edgeInsets = NSEdgeInsets(top: 0, left: 8, bottom: 0, right: 8)
        row.translatesAutoresizingMaskIntoConstraints = false
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        addSubview(row)
        let rule = NSBox()
        rule.boxType = .separator
        rule.translatesAutoresizingMaskIntoConstraints = false
        addSubview(rule)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor),
            row.trailingAnchor.constraint(equalTo: trailingAnchor),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
            field.widthAnchor.constraint(greaterThanOrEqualToConstant: 220),
            rule.leadingAnchor.constraint(equalTo: leadingAnchor),
            rule.trailingAnchor.constraint(equalTo: trailingAnchor),
            rule.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(String(localized: "Rechercher dans les résultats affichés"))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func focus() {
        window?.makeFirstResponder(field)
        field.currentEditor()?.selectAll(nil)
    }

    /// After « Suivant » moved the selection, typing goes on in the field.
    func keepFocus() {
        guard window?.firstResponder !== field.currentEditor() else { return }
        window?.makeFirstResponder(field)
        if let editor = field.currentEditor() { editor.selectedRange = NSRange(location: (editor.string as NSString).length, length: 0) }
    }

    /// (position of the match reached, number of matches); nil: nothing searched.
    func setCount(_ value: (position: Int?, total: Int)?) {
        guard let value else { count.stringValue = ""; return }
        if value.total == 0 {
            count.stringValue = String(localized: "Aucun résultat")
        } else if let position = value.position {
            count.stringValue = String(localized: "\(position) sur \(value.total)")
        } else {
            count.stringValue = countText(value.total, one: String(localized: "résultat"), many: String(localized: "résultats"))
        }
    }

    @objc private func changed(_ sender: Any?) { onChange?() }
    @objc private func previousClicked(_ sender: Any?) { onPrevious?() }
    @objc private func nextClicked(_ sender: Any?) { onNext?() }
    @objc private func doneClicked(_ sender: Any?) { onClose?() }

    /// Return: next match (⇧ Return: previous); Escape: closes the bar.
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)):
            if NSApp.currentEvent?.modifierFlags.contains(.shift) == true { onPrevious?() } else { onNext?() }
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            onClose?()
            return true
        default:
            return false
        }
    }
}

/// The field of the find bar: ⌘G and ⇧⌘G go through the matches while it has the focus (its editor would
/// otherwise take them and do nothing), ⌘F selects its text again.
private final class ResultsFindField: NSSearchField {
    var onNext: (() -> Void)?
    var onPrevious: (() -> Void)?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard let editor = currentEditor(), window?.firstResponder === editor else { return super.performKeyEquivalent(with: event) }
        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
        switch (event.charactersIgnoringModifiers?.lowercased(), modifiers) {
        case ("g", [.command]): onNext?(); return true
        case ("g", [.command, .shift]): onPrevious?(); return true
        case ("f", [.command]): editor.selectAll(nil); return true
        default: return super.performKeyEquivalent(with: event)
        }
    }
}
