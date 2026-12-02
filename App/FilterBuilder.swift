import AppKit
import Engine

/// The visual query builder, under the query form (⌘B): groups of rules, one line per rule, kept in step with
/// the filter field. A filter it cannot show stays text: the panel says so and edits nothing.
final class FilterBuilderView: NSView, NSMenuItemValidation {
    /// The filter the rules write, for the filter field.
    var onChange: ((String) -> Void)?
    var onExecute: (() -> Void)?
    var onStatus: ((String, Bool) -> Void)?
    var context: (() -> BuilderContext?)?
    /// Opens and closes the panel; it sits in the query form.
    let toggleButton = symbolButton("line.3.horizontal.decrease.circle", tip: String(localized: "Constructeur de requête (⌘B)"))

    private(set) var fields: QueryFields?
    private(set) var group = FilterGroup()
    /// The selected rule or group, by its path of item indices.
    private(set) var selected: [Int]?
    private var mode = Mode.rules
    private let catalog = FieldCatalog()
    /// The fields of the collection on screen, as of the last rebuild.
    private var fieldCache: [FieldInfo] = []
    /// The filter text the rules stand for: loaded from the field, or written to it.
    private var lastText = "{}"
    private var pendingLoad: DispatchWorkItem?
    /// The collection the fields were read for.
    private var contextKey: String?
    /// The rules as of the last change, which ⌘Z goes back to.
    private var committedGroup = FilterGroup()
    /// The rule whose value is being typed: one undo step for the whole of it.
    private var undoCoalescingPath: [Int]?
    /// The text the rules last wrote, and for which collection: read back, it keeps the rules as they are, with
    /// their disabled and incomplete rules, which the text does not hold.
    private var written: (text: String, key: String?)?

    private let content = NSStackView()
    private let banner = NSTextField(wrappingLabelWithString: "")
    private let linesStack = FlippedStack()
    private let linesScroll = NSScrollView()
    private var linesHeight: NSLayoutConstraint!
    private var collapsedHeight: NSLayoutConstraint!
    private let labelsControl = NSSegmentedControl(
        labels: [String(localized: "Lisibles"), String(localized: "Mongo")], trackingMode: .selectOne, target: nil, action: nil
    )
    private let footer = NSStackView()
    /// « Libellés : Lisibles | Mongo », at the end of the top group's line.
    private let labelsBox = NSStackView()
    private let preview = QueryPreviewView()
    private let sortBar = SortProjectionBar()
    /// « ≈ 1 234 documents », a second after the filter last changed.
    private let countLabel = NSTextField(labelWithString: "")
    /// A read-only or production favorite counts only on demand.
    private let countButton = NSButton(title: String(localized: "Compter"), target: nil, action: nil)
    private var countWork: DispatchWorkItem?
    private var countToken = 0
    /// The rule under the mouse, lit in the preview.
    fileprivate private(set) var hovered: [Int]?

    enum Mode: Equatable {
        case rules
        /// Read, but not shown by rules: `$expr`, `$where`…
        case advanced
        /// Not read: a syntax error, while typing say.
        case unreadable(String)
    }

    static let lineHeight: CGFloat = 26
    /// Open on demand (⌘B): closed until the user opens it once.
    private static let openKey = "Lucarne.builderOpen"
    private static let mongoLabelsKey = "Lucarne.builderMongoLabels"

    static var mongoLabels: Bool {
        get { UserDefaults.standard.bool(forKey: mongoLabelsKey) }
        set { UserDefaults.standard.set(newValue, forKey: mongoLabelsKey) }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.borderWidth = 1
        layer?.borderColor = NSColor.separatorColor.cgColor
        layer?.cornerRadius = 6
        registerForDraggedTypes([fieldDragType, ruleDragType])

        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 4
        content.edgeInsets = NSEdgeInsets(top: 4, left: 4, bottom: 4, right: 4)
        content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(content)

        banner.font = .systemFont(ofSize: 12, weight: .medium)
        banner.textColor = .secondaryLabelColor
        banner.isHidden = true

        linesStack.orientation = .vertical
        linesStack.alignment = .leading
        linesStack.spacing = 0
        linesStack.translatesAutoresizingMaskIntoConstraints = false
        linesScroll.documentView = linesStack
        linesScroll.drawsBackground = false
        linesScroll.hasVerticalScroller = true
        linesScroll.autohidesScrollers = true
        linesScroll.translatesAutoresizingMaskIntoConstraints = false
        linesHeight = linesScroll.heightAnchor.constraint(equalToConstant: Self.lineHeight)

        labelsControl.controlSize = .small
        labelsControl.font = .systemFont(ofSize: 12.5)
        labelsControl.selectedSegment = Self.mongoLabels ? 1 : 0
        labelsControl.target = self
        labelsControl.action = #selector(labelsChanged(_:))
        labelsControl.toolTip = String(localized: "Libellés des règles : lisibles (≥) ou Mongo ($gte)")
        labelsControl.setAccessibilityLabel(String(localized: "Libellés des règles"))
        let labelsTitle = NSTextField(labelWithString: String(localized: "Libellés"))
        labelsTitle.font = .systemFont(ofSize: 12.5)
        labelsTitle.textColor = .tertiaryLabelColor
        labelsBox.orientation = .horizontal
        labelsBox.spacing = 4
        labelsBox.addArrangedSubview(labelsTitle)
        labelsBox.addArrangedSubview(labelsControl)
        footer.orientation = .horizontal
        footer.distribution = .fill
        footer.addArrangedSubview(sortBar)
        footer.addArrangedSubview(flexibleSpace())
        countLabel.font = .monospacedDigitSystemFont(ofSize: 12.5, weight: .regular)
        countLabel.textColor = .secondaryLabelColor
        countButton.bezelStyle = .accessoryBarAction
        countButton.controlSize = .small
        countButton.font = .systemFont(ofSize: 12.5)
        countButton.target = self
        countButton.action = #selector(countClicked(_:))
        countButton.toolTip = String(localized: "Compter les documents du filtre (favori protégé : jamais automatiquement)")
        countButton.isHidden = true
        // [sort, space, projection, count, Compter]: each in its own place, the count never covered.
        countLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        countLabel.setContentHuggingPriority(.required, for: .horizontal)
        countButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        footer.addArrangedSubview(sortBar.projectionGroup)
        footer.addArrangedSubview(countLabel)
        footer.addArrangedSubview(countButton)
        sortBar.fieldList = { [weak self] in self?.currentFields() ?? [] }
        sortBar.onChange = { [weak self] in self?.refreshPreview() }
        footer.spacing = 12
        footer.setCustomSpacing(6, after: countLabel)
        footer.translatesAutoresizingMaskIntoConstraints = false

        content.addArrangedSubview(banner)
        content.addArrangedSubview(linesScroll)
        content.addArrangedSubview(preview)
        content.addArrangedSubview(footer)
        preview.onSelectRule = { [weak self] path in
            guard let self else { return }
            self.select(path)
            self.scrollToLine(path)
        }
        preview.onCopy = { [weak self] format in self?.copyQuery(format) }
        preview.onPaste = { [weak self] in self?.paste(nil) }
        preview.onEdit = { [weak self] in
            guard let self else { return }
            if let onEditText = self.onEditText { return onEditText() }
            guard let field = self.fields?.filter else { return }
            self.window?.makeFirstResponder(field)
        }

        collapsedHeight = heightAnchor.constraint(equalToConstant: 0)
        // Broken while the panel is collapsed to no height.
        let bottom = content.bottomAnchor.constraint(equalTo: bottomAnchor)
        bottom.priority = .init(999)
        clipsToBounds = true
        NSLayoutConstraint.activate([
            bottom,
            content.topAnchor.constraint(equalTo: topAnchor),
            content.leadingAnchor.constraint(equalTo: leadingAnchor),
            content.trailingAnchor.constraint(equalTo: trailingAnchor),
            linesHeight,
            linesScroll.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 4),
            linesScroll.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -4),
            linesStack.leadingAnchor.constraint(equalTo: linesScroll.contentView.leadingAnchor),
            linesStack.trailingAnchor.constraint(equalTo: linesScroll.contentView.trailingAnchor),
            linesStack.topAnchor.constraint(equalTo: linesScroll.contentView.topAnchor),
            banner.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 8),
            banner.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -8),
            preview.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 4),
            preview.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -4),
            footer.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 4),
            footer.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -4),
        ])

        toggleButton.target = self
        toggleButton.action = #selector(toggle(_:))
        setCollapsed(!UserDefaults.standard.bool(forKey: Self.openKey))
        rebuild()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// The query form's fields: the builder reads the filter field as it is typed, and the projection and sort.
    func attach(_ fields: QueryFields) {
        self.fields = fields
        NotificationCenter.default.addObserver(
            self, selector: #selector(filterTyped(_:)), name: NSControl.textDidChangeNotification, object: fields.filter
        )
        sortBar.attach(fields)
        for field in [fields.projection, fields.sort, fields.limit] {
            NotificationCenter.default.addObserver(
                self, selector: #selector(optionsTyped(_:)), name: NSControl.textDidChangeNotification, object: field
            )
        }
    }

    /// Projection, sort or limit typed: the preview shows them at once.
    @objc private func optionsTyped(_ notification: Notification) {
        refreshPreview()
        sortBar.refresh()
    }

    /// A click on a column header of the results: that field sorts first, or its order flips.
    func toggleSort(_ path: String) {
        sortBar.toggleSort(path)
    }

    /// Projection, sort and limit as the preview shows them; the default limit (50) is left out.
    private func options() -> MongoQuery {
        guard let fields else { return MongoQuery() }
        var query = MongoQuery()
        query.projection = try? QueryFields.optionalObject(fields.projection.stringValue, label: "")
        query.sort = try? QueryFields.optionalObject(fields.sort.stringValue, label: "")
        if let limit = Int(fields.limit.stringValue.trimmingCharacters(in: .whitespaces)), limit != 50 { query.limit = limit }
        return query
    }

    private func refreshPreview() {
        switch mode {
        case .rules: preview.show(group: group, options: options())
        default: preview.show(text: fields?.filter.stringValue ?? lastText, options: options())
        }
        preview.highlight(selected: selected, hovered: hovered)
    }

    fileprivate func hover(_ path: [Int]?) {
        guard hovered != path else { return }
        hovered = path
        preview.highlight(selected: selected, hovered: hovered)
    }

    private func scrollToLine(_ path: [Int]) {
        for case let line as BuilderLine in linesStack.arrangedSubviews where line.path == path {
            line.scrollToVisible(line.bounds)
        }
    }

    /// The whole query on the clipboard, in `format`.
    func copyQuery(_ format: QueryCopyFormat) {
        guard let fields else { return }
        let result = fields.copy(format, collection: context?()?.collection)
        onStatus?(result.status, result.ok)
    }

    // MARK: Open and closed

    var isCollapsed: Bool { collapsedHeight.isActive }

    @objc func toggle(_ sender: Any?) {
        setCollapsed(!isCollapsed)
        UserDefaults.standard.set(!isCollapsed, forKey: Self.openKey)
    }

    func open() {
        guard isCollapsed else { return }
        toggle(nil)
    }

    /// « Éditer » under the preview: the window opens the multi-line query editor.
    var onEditText: (() -> Void)?

    /// Told when the panel opens or closes, so its place in the form can go away with it.
    var onCollapse: ((Bool) -> Void)? {
        didSet { onCollapse?(isCollapsed) }
    }

    private func setCollapsed(_ collapsed: Bool) {
        defer {
            if !collapsed { scheduleCount() }
            onCollapse?(collapsed)
        }
        collapsedHeight.isActive = collapsed
        content.isHidden = collapsed
        layer?.borderWidth = collapsed ? 0 : 1
        toggleButton.state = collapsed ? .off : .on
        toggleButton.contentTintColor = collapsed ? nil : .controlAccentColor
    }

    // MARK: Text to rules

    /// The filter field changed: read it after a pause in the typing.
    @objc private func filterTyped(_ notification: Notification) {
        pendingLoad?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, let text = self.fields?.filter.stringValue else { return }
            self.load(text: text)
        }
        pendingLoad = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
    }

    /// Shows the filter `text` as rules, or says why it cannot. Never writes the filter field.
    func load(text: String) {
        pendingLoad?.cancel()
        // Another collection: same filter maybe, but other fields to offer.
        let key = context?()?.key
        if text == lastText, mode == .rules, key == contextKey { return }
        contextKey = key
        lastText = text
        if let written, written.text == text, written.key == key {
            // The text the rules wrote: the rules stay, disabled and incomplete ones with them.
            mode = .rules
        } else {
            do {
                let filter = try QueryFields.filterObject(text)
                if let decoded = FilterModel.decode(filter) {
                    group = decoded
                    mode = .rules
                } else {
                    mode = .advanced
                }
            } catch let error as QueryFieldError {
                mode = .unreadable(error.message)
            } catch {
                mode = .unreadable(error.localizedDescription)
            }
        }
        committedGroup = group
        undoCoalescingPath = nil
        if let selected, item(at: selected) == nil { self.selected = nil }
        rebuild()
        scheduleCount()
        // The projection, sort and limit of a tab or a saved query are written just after its filter.
        DispatchQueue.main.async { [weak self] in
            self?.refreshPreview()
            self?.sortBar.refresh()
        }
    }

    // MARK: Rules to text

    /// A change made in the builder: the filter field gets the rules' filter.
    private func modelChanged(rebuildLines: Bool = true) {
        guard mode == .rules else { return rebuild() }
        // Text typed in the filter field and not read yet wins over an edit made on the rules it replaces.
        if let field = fields?.filter, field.stringValue != lastText {
            load(text: field.stringValue)
            return
        }
        registerUndo(coalescing: rebuildLines ? nil : selected)
        if rebuildLines { rebuild() }
        let text = MongoQueryText.format(FilterModel.encode(group), style: .shellCompact)
        written = (text, context?()?.key ?? contextKey)
        if text != lastText {
            lastText = text
            onChange?(text)
            scheduleCount()
        }
        if !rebuildLines { refreshPreview() }
    }

    // MARK: Undo

    /// ⌘Z after a change of the rules: back to the rules before it. Typing in one rule's value is one step.
    private func registerUndo(coalescing path: [Int]?) {
        defer { committedGroup = group }
        guard committedGroup != group, let undo = window?.undoManager else {
            undoCoalescingPath = nil
            return
        }
        if let path, path == undoCoalescingPath, !undo.isUndoing, !undo.isRedoing { return }
        undoCoalescingPath = path
        let previous = committedGroup
        undo.registerUndo(withTarget: self) { builder in builder.restore(previous) }
        undo.setActionName(String(localized: "Modifier les règles"))
    }

    private func restore(_ previous: FilterGroup) {
        // What the field holds is replaced on purpose, as by a paste.
        lastText = fields?.filter.stringValue ?? lastText
        mode = .rules
        group = previous
        selected = nil
        undoCoalescingPath = nil
        modelChanged()
    }

    // MARK: Lines

    private func rebuild() {
        linesStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        switch mode {
        case .rules:
            banner.isHidden = true
        case .advanced:
            banner.stringValue = String(localized: "Filtre avancé : modifiable en texte uniquement")
            banner.isHidden = false
        case .unreadable(let message):
            banner.stringValue = String(localized: "Filtre illisible, modifiable en texte uniquement : \(message)")
            banner.isHidden = false
        }
        // An advanced filter has no rules to show. While the text does not read (typing, say), the last rules
        // stay, dimmed and read-only, so the panel does not jump at each pause.
        linesScroll.isHidden = mode == .advanced
        fieldCache = currentFields()
        if mode != .advanced {
            addLines(for: group, path: [], depth: 0, fields: fieldCache)
        }
        linesStack.alphaValue = mode == .rules ? 1 : 0.45
        if mode != .rules { Self.disableControls(in: linesStack) }
        let count = CGFloat(linesStack.arrangedSubviews.count)
        linesHeight.constant = min(max(1, count), 10) * Self.lineHeight
        // No rule yet: only the header and its hint, no `{}` preview nor sort line to read.
        let empty = mode == .rules && group.items.isEmpty
        preview.isHidden = empty
        footer.isHidden = empty
        updateSelection()
        refreshPreview()
    }

    private static func disableControls(in view: NSView) {
        for subview in view.subviews {
            (subview as? NSControl)?.isEnabled = false
            disableControls(in: subview)
        }
    }

    private func addLines(for group: FilterGroup, path: [Int], depth: Int, fields: [FieldInfo]) {
        let header = GroupHeaderLine(group: group, path: path, depth: depth, builder: self, accessory: depth == 0 ? labelsBox : nil)
        linesStack.addArrangedSubview(header)
        header.widthAnchor.constraint(equalTo: linesStack.widthAnchor).isActive = true
        if group.items.isEmpty, depth == 0 {
            let hint = HintLine(depth: depth + 1, builder: self)
            linesStack.addArrangedSubview(hint)
            hint.widthAnchor.constraint(equalTo: linesStack.widthAnchor).isActive = true
        }
        for (index, item) in group.items.enumerated() {
            switch item {
            case .rule(let rule):
                let line = RuleLine(rule: rule, path: path + [index], depth: depth + 1, fields: fields, builder: self)
                linesStack.addArrangedSubview(line)
                line.widthAnchor.constraint(equalTo: linesStack.widthAnchor).isActive = true
            case .group(let child):
                addLines(for: child, path: path + [index], depth: depth + 1, fields: fields)
            }
        }
    }

    private func currentFields() -> [FieldInfo] {
        guard let context = context?() else { return [] }
        return catalog.fields(context) { [weak self] in self?.fieldsArrived() }
    }

    private func fieldsArrived() {
        fieldCache = currentFields()
        for case let line as RuleLine in linesStack.arrangedSubviews {
            line.setFields(fieldCache)
        }
    }

    /// The collection's fields, as the builder last read them.
    var knownFields: [FieldInfo] { fieldCache }

    /// The fields now, the page on screen included: for a field list about to open.
    fileprivate func freshFields() -> [FieldInfo] {
        fieldCache = currentFields()
        return fieldCache
    }

    private func updateSelection() {
        for case let line as BuilderLine in linesStack.arrangedSubviews {
            line.isSelected = line.path == selected
        }
        preview.highlight(selected: selected, hovered: hovered)
    }

    fileprivate func select(_ path: [Int]?) {
        guard selected != path else { return }
        selected = path
        updateSelection()
    }

    // MARK: Edits

    fileprivate func ruleChanged(_ rule: FilterRule, at path: [Int]) {
        guard canEdit else { return }
        update(at: path) { $0 = .rule(rule) }
        selected = path
        modelChanged(rebuildLines: false)
        updateSelection()
    }

    fileprivate func setKind(_ kind: FilterGroup.Kind, at path: [Int]) {
        guard canEdit else { return }
        updateGroup(at: path) { $0.kind = kind }
        modelChanged()
    }

    /// A new rule at the end of the group at `path`; a field given, its operator and value too.
    fileprivate func addRule(in path: [Int], _ rule: FilterRule = FilterRule(path: "", op: .eq)) {
        guard mode == .rules else { return }
        var count = 0
        updateGroup(at: path) {
            $0.items.append(.rule(rule))
            count = $0.items.count
        }
        selected = path + [count - 1]
        modelChanged()
        focusField(of: path + [count - 1])
    }

    fileprivate func addGroup(in path: [Int]) {
        guard mode == .rules, path.count < 2 else { return }
        var count = 0
        updateGroup(at: path) {
            $0.items.append(.group(FilterGroup(kind: .or, items: [.rule(FilterRule(path: "", op: .eq))])))
            count = $0.items.count
        }
        selected = path + [count - 1, 0]
        modelChanged()
        focusField(of: path + [count - 1, 0])
    }

    fileprivate func remove(at path: [Int]) {
        guard canEdit, !path.isEmpty else { return }
        removeItem(at: path)
        selected = nil
        modelChanged()
    }

    fileprivate func duplicate(at path: [Int]) {
        guard canEdit, let item = item(at: path) else { return }
        insertItem(item, at: path.dropLast() + [path.last! + 1])
        selected = path.dropLast() + [path.last! + 1]
        modelChanged()
    }

    /// Moves the item at `source` to `target` (a position among its new siblings); a group never goes into itself.
    fileprivate func move(from source: [Int], to target: [Int]) {
        guard canEdit, source != target, !target.starts(with: source), let item = item(at: source) else { return }
        if case .group = item, target.count > 2 { return }
        var destination = target
        // Taking the item out shifts the later siblings on its way.
        if source.count <= destination.count, Array(destination.prefix(source.count - 1)) == Array(source.dropLast()),
           destination[source.count - 1] > source.last! {
            destination[source.count - 1] -= 1
        }
        removeItem(at: source)
        insertItem(item, at: destination)
        selected = destination
        modelChanged()
    }

    fileprivate func moveBy(_ offset: Int, at path: [Int]) {
        guard let last = path.last, let parent = groupAt(Array(path.dropLast())) else { return }
        let next = last + offset
        guard parent.items.indices.contains(next) else { return }
        move(from: path, to: path.dropLast() + [offset > 0 ? next + 1 : next])
    }

    private func focusField(of path: [Int]) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            for case let line as RuleLine in self.linesStack.arrangedSubviews where line.path == path {
                self.window?.makeFirstResponder(line.fieldBox)
            }
        }
    }

    @objc private func labelsChanged(_ sender: NSSegmentedControl) {
        Self.mongoLabels = sender.selectedSegment == 1
        rebuild()
    }

    fileprivate var canEdit: Bool { mode == .rules }

    /// Return in the builder: the query runs, unless a rule is incomplete; that rule is then shown and focused.
    fileprivate func runIfComplete() {
        guard mode == .rules, let path = Self.firstIncomplete(in: group, prefix: []) else {
            onExecute?()
            return
        }
        NSSound.beep()
        select(path)
        scrollToLine(path)
        for case let line as RuleLine in linesStack.arrangedSubviews where line.path == path {
            line.focusProblem()
        }
        onStatus?(String(localized: "règle incomplète : complétez-la ou désactivez-la"), false)
    }

    private static func firstIncomplete(in group: FilterGroup, prefix: [Int]) -> [Int]? {
        for (index, item) in group.items.enumerated() {
            switch item {
            case .rule(let rule) where rule.isIncomplete: return prefix + [index]
            case .group(let child): if let path = firstIncomplete(in: child, prefix: prefix + [index]) { return path }
            default: break
            }
        }
        return nil
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 36 || event.keyCode == 76 {
            runIfComplete()
            return
        }
        if event.keyCode == 51 || event.keyCode == 117, let selected {
            remove(at: selected)
            return
        }
        super.keyDown(with: event)
    }

    override var acceptsFirstResponder: Bool { true }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.action == #selector(paste(_:)) { return NSPasteboard.general.string(forType: .string) != nil }
        return true
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        select(nil)
    }

    // MARK: Live count

    /// Counts the filter's documents a second after its last change, the server giving up after 2 s. Never on
    /// its own for a read-only or production favorite: a button counts there.
    private func scheduleCount() {
        countWork?.cancel()
        countToken += 1
        countLabel.textColor = .tertiaryLabelColor
        countButton.isHidden = true
        guard !isCollapsed else { return }
        // The collection is read when the count starts: a new one is chosen just after its filter is set.
        let work = DispatchWorkItem { [weak self] in
            guard let self, let context = self.context?(), (try? QueryFields.filterObject(self.lastText)) != nil else {
                self?.countLabel.stringValue = ""
                return
            }
            if context.isProtected {
                self.countLabel.stringValue = ""
                self.countButton.isHidden = false
            } else {
                self.count()
            }
        }
        countWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: work)
    }

    @objc private func countClicked(_ sender: Any?) {
        countButton.isHidden = true
        count()
    }

    private func count() {
        guard let context = context?(), let filter = try? QueryFields.filterObject(lastText) else { return }
        let token = countToken
        countLabel.stringValue = String(localized: "comptage…")
        let params: [String: Any] = [
            "connection": context.connection, "database": context.database, "collection": context.collection,
            "filter": filter.any, "maxTimeMS": 2000,
        ]
        context.engine.request(method: "documents.count", params: params) { [weak self] result in
            DispatchQueue.main.async {
                guard let self, token == self.countToken else { return }
                self.countLabel.textColor = .secondaryLabelColor
                switch result {
                case .success(let value):
                    let count = intValue((value as? [String: Any])?["count"]) ?? 0
                    self.countLabel.stringValue = "≈ " + countText(count, one: String(localized: "document"), many: String(localized: "documents"))
                    self.countLabel.toolTip = nil
                case .failure(let error):
                    let reason = Self.countFailure(error.localizedDescription)
                    self.countLabel.stringValue = String(localized: "≈ ? documents (\(reason))")
                    self.countLabel.toolTip = error.localizedDescription
                }
            }
        }
    }

    /// A word on why the count failed; the tooltip has the whole error.
    private static func countFailure(_ message: String) -> String {
        let text = message.lowercased()
        if ["maxtimems", "time limit", "timed out", "timeout", "operation exceeded", "délai"].contains(where: text.contains) {
            return String(localized: "trop long")
        }
        return String(localized: "échec")
    }

    // MARK: From the results

    /// « Filtrer sur cette valeur », « Exclure… », « ≥… », « ≤… »: a rule on `path`, added to the filter (all to be
    /// true); a rule of the top group on the same field and operator gets the new value instead. Opens the panel.
    /// False when the filter does not read: nothing is changed.
    @discardableResult
    func addRule(path: String, value: Any, op raw: String) -> Bool {
        open()
        if let field = fields?.filter, field.stringValue != lastText { load(text: field.stringValue) }
        let value = MongoValue(any: value)
        let op = FilterOperator(rawValue: raw) ?? .eq
        let rule = op == .eq && value == .null ? FilterRule(path: path, op: .isNull) : FilterRule(path: path, op: op, values: [value])
        switch mode {
        case .rules:
            if group.kind != .and { group = FilterGroup(kind: .and, items: [.group(group)]) }
            let same = group.items.firstIndex {
                if case .rule(let existing) = $0 { return existing.path == path && existing.op == rule.op }
                return false
            }
            if let same {
                group.items[same] = .rule(rule)
                selected = [same]
            } else {
                group.items.append(.rule(rule))
                selected = [group.items.count - 1]
            }
            modelChanged()
            return true
        case .advanced:
            // The filter stays as written, the rule added beside it.
            guard let current = try? QueryFields.filterObject(lastText), let fragment = FilterModel.fragment(rule) else { return false }
            let text = MongoQueryText.format(MongoObject([("$and", .array([.object(current), .object(fragment)]))]), style: .shellCompact)
            onChange?(text)
            load(text: text)
            return true
        case .unreadable(let message):
            onStatus?(String(localized: "filtre invalide : \(message)"), false)
            return false
        }
    }

    // MARK: Copy and paste

    /// A selected rule: its fragment, `{ status: "active" }`; a selected group: its filter; else the whole query.
    @objc func copy(_ sender: Any?) {
        guard let selected, let item = item(at: selected) else { return copyQuery(.remembered) }
        let fragment: MongoObject?
        switch item {
        case .rule(let rule): fragment = FilterModel.fragment(rule)
        case .group(let group): fragment = FilterModel.encode(group)
        }
        guard let fragment else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(MongoQueryText.format(fragment, style: .shellCompact), forType: .string)
        onStatus?(String(localized: "règle copiée"), true)
    }

    /// Any form the query reader takes: on a selected rule, its rules come right after it; else the query goes
    /// to the builder (replacing its rules or added to them), a `find(…)` spread over the four fields.
    @objc func paste(_ sender: Any?) {
        guard let text = NSPasteboard.general.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return }
        let query: MongoQuery
        do {
            query = try MongoQueryText.parse(text)
        } catch MongoQueryText.Error.syntax(let message) {
            onStatus?(String(localized: "Presse-papiers illisible comme requête : \(message)"), false)
            return
        } catch {
            return
        }
        let isFind = text.hasPrefix("db.") || text.hasPrefix("find(")
        if !isFind, mode == .rules, let selected, case .rule? = item(at: selected), let pasted = FilterModel.decode(query.filter) {
            let items = pasted.kind == .and ? pasted.items : [.group(pasted)]
            guard !items.isEmpty else { return }
            for (offset, item) in items.enumerated() {
                insertItem(item, at: selected.dropLast() + [selected.last! + 1 + offset])
            }
            self.selected = selected.dropLast() + [selected.last! + items.count]
            modelChanged()
            return
        }
        let pasted = FilterModel.decode(query.filter)
        // The filter there: the rules', or the field's when the rules cannot show it (nil when it does not read).
        let current = mode == .rules ? FilterModel.encode(group) : try? QueryFields.filterObject(fields?.filter.stringValue ?? "")
        let hasFilter = mode == .rules ? !group.items.isEmpty : current.map { !$0.isEmpty } ?? true
        guard hasFilter, let window else {
            applyPasted(query, pasted: pasted, adding: nil, isFind: isFind)
            return
        }
        let alert = NSAlert()
        alert.messageText = mode == .rules
            ? String(localized: "Le constructeur a déjà des règles") : String(localized: "Le champ Filtre a déjà un filtre avancé")
        alert.informativeText = String(localized: "Remplacer le filtre par la requête collée, ou l’ajouter à celui-ci (tout doit être vrai) ?")
        alert.addButton(withTitle: String(localized: "Remplacer"))
        let canAdd = current != nil
        if canAdd { alert.addButton(withTitle: String(localized: "Ajouter (ET)")) }
        alert.addButton(withTitle: String(localized: "Annuler")).keyEquivalent = "\u{1b}"
        alert.beginSheetModal(for: window) { [weak self] response in
            switch response {
            case .alertFirstButtonReturn:
                self?.applyPasted(query, pasted: pasted, adding: nil, isFind: isFind)
            case .alertSecondButtonReturn where canAdd:
                self?.applyPasted(query, pasted: pasted, adding: current, isFind: isFind)
            default:
                break
            }
        }
    }

    /// The pasted query in place of the filter, or `adding` it to the filter `current` there (all to be true).
    /// What the rules cannot show goes to the filter field as text, and the builder says so.
    private func applyPasted(_ query: MongoQuery, pasted: FilterGroup?, adding current: MongoObject?, isFind: Bool) {
        if let pasted, current == nil {
            replaceRules(with: pasted)
        } else if let pasted, mode == .rules {
            replaceRules(with: Self.combined(group, pasted))
        } else {
            let filter = current.map { MongoObject([("$and", .array([.object($0), .object(query.filter)]))]) } ?? query.filter
            let text = MongoQueryText.format(filter, style: .shellCompact)
            onChange?(text)
            load(text: text)
        }
        pasteOptions(query, isFind: isFind)
    }

    private func replaceRules(with pasted: FilterGroup) {
        // The field may hold text not read yet: what is pasted replaces it on purpose.
        lastText = fields?.filter.stringValue ?? lastText
        mode = .rules
        group = pasted
        selected = nil
        modelChanged()
    }

    /// Both: the rules there, then the pasted ones, all to be true.
    static func combined(_ current: FilterGroup, _ pasted: FilterGroup) -> FilterGroup {
        var root = current.kind == .and ? current : FilterGroup(kind: .and, items: [.group(current)])
        if pasted.kind == .and {
            root.items += pasted.items
        } else {
            root.items.append(.group(pasted))
        }
        return root
    }

    /// The projection, sort and limit of a pasted `find(…)`: a sort or projection it lacks is emptied.
    private func pasteOptions(_ query: MongoQuery, isFind: Bool) {
        guard let fields, isFind || query.hasOptions else { return }
        fields.projection.stringValue = query.projection.map { MongoQueryText.format($0, style: .shellCompact) } ?? ""
        fields.sort.stringValue = query.sort.map { MongoQueryText.format($0, style: .shellCompact) } ?? ""
        if let limit = query.limit { fields.limit.stringValue = String(limit) }
        refreshPreview()
        onStatus?(String(localized: "requête collée"), true)
    }

    // MARK: Drops: a cell of the results, or a line moved

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        canEdit && sender.draggingPasteboard.availableType(from: [fieldDragType]) != nil ? .copy : []
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard canEdit, let drag = fieldDrag(from: sender.draggingPasteboard) else { return false }
        addRule(in: [], FilterRule(path: drag.key, op: .eq, values: [MongoValue(any: drag.value)]))
        return true
    }

    fileprivate func drop(_ sender: NSDraggingInfo, on path: [Int], isGroup: Bool) -> Bool {
        guard canEdit else { return false }
        let pasteboard = sender.draggingPasteboard
        if let source = pasteboard.string(forType: ruleDragType).map(Self.path(from:)) {
            move(from: source, to: isGroup ? path + [groupAt(path)?.items.count ?? 0] : path)
            return true
        }
        guard let drag = fieldDrag(from: pasteboard) else { return false }
        let value = MongoValue(any: drag.value)
        if !isGroup, case .rule(var rule)? = item(at: path) {
            // On a rule: its value replaced, its operator kept.
            if rule.path.isEmpty { rule.path = drag.key }
            rule.values = rule.op.arity == 0 ? rule.values : (rule.op.arity == nil ? [value] : Array(repeating: value, count: rule.op.arity ?? 1))
            update(at: path) { $0 = .rule(rule) }
            selected = path
            modelChanged()
        } else {
            addRule(in: isGroup ? path : Array(path.dropLast()), FilterRule(path: drag.key, op: .eq, values: [value]))
        }
        return true
    }

    static func path(from text: String) -> [Int] {
        text.split(separator: ",").compactMap { Int($0) }
    }

    // MARK: The model by path

    func item(at path: [Int]) -> FilterItem? {
        guard let last = path.last, let parent = groupAt(Array(path.dropLast())), parent.items.indices.contains(last) else { return nil }
        return parent.items[last]
    }

    func groupAt(_ path: [Int]) -> FilterGroup? {
        var current = group
        for index in path {
            guard current.items.indices.contains(index), case .group(let child) = current.items[index] else { return nil }
            current = child
        }
        return current
    }

    private func updateGroup(at path: [Int], _ change: (inout FilterGroup) -> Void) {
        func visit(_ group: inout FilterGroup, _ rest: ArraySlice<Int>) {
            guard let index = rest.first else { return change(&group) }
            guard group.items.indices.contains(index), case .group(var child) = group.items[index] else { return }
            visit(&child, rest.dropFirst())
            group.items[index] = .group(child)
        }
        visit(&group, path[...])
    }

    private func update(at path: [Int], _ change: (inout FilterItem) -> Void) {
        guard let last = path.last else { return }
        updateGroup(at: Array(path.dropLast())) { parent in
            guard parent.items.indices.contains(last) else { return }
            change(&parent.items[last])
        }
    }

    private func removeItem(at path: [Int]) {
        guard let last = path.last else { return }
        updateGroup(at: Array(path.dropLast())) { parent in
            if parent.items.indices.contains(last) { parent.items.remove(at: last) }
        }
    }

    private func insertItem(_ item: FilterItem, at path: [Int]) {
        guard let last = path.last else { return }
        updateGroup(at: Array(path.dropLast())) { parent in
            parent.items.insert(item, at: min(last, parent.items.count))
        }
    }
}

let ruleDragType = NSPasteboard.PasteboardType("app.lucarne.filter-item")

/// The readable and Mongo labels of the operators, and which ones a field's type offers first.
enum OperatorLabels {
    static func readable(_ op: FilterOperator) -> String {
        switch op {
        case .eq: return "="
        case .ne: return "≠"
        case .gt: return ">"
        case .gte: return "≥"
        case .lt: return "<"
        case .lte: return "≤"
        case .between: return String(localized: "entre")
        case .contains: return String(localized: "contient")
        case .startsWith: return String(localized: "commence par")
        case .endsWith: return String(localized: "finit par")
        case .oneOf: return String(localized: "est parmi")
        case .noneOf: return String(localized: "n’est parmi aucun")
        case .exists: return String(localized: "existe")
        case .notExists: return String(localized: "n’existe pas")
        case .isNull: return String(localized: "est null")
        case .all: return String(localized: "contient tous")
        case .isEmpty: return String(localized: "est vide")
        case .type: return String(localized: "est de type")
        }
    }

    static func title(_ op: FilterOperator) -> String {
        FilterBuilderView.mongoLabels ? op.mongoLabel : readable(op)
    }

    /// Six to eight operators first; the rest under « Plus ».
    static func primary(for kind: ValueKind) -> [FilterOperator] {
        switch kind {
        case .text: return [.eq, .ne, .contains, .startsWith, .endsWith, .oneOf, .exists]
        case .number: return [.eq, .ne, .gt, .gte, .lt, .lte, .between, .oneOf]
        case .date: return [.eq, .gt, .gte, .lt, .lte, .between, .exists]
        case .objectId: return [.eq, .ne, .oneOf, .noneOf, .exists]
        case .bool: return [.eq, .ne, .exists, .isNull]
        case .array: return [.all, .oneOf, .isEmpty, .eq, .exists]
        case .other: return [.eq, .ne, .gt, .gte, .lt, .lte, .oneOf, .exists]
        }
    }
}

// MARK: - Lines

/// A line of the builder: a group's header or a rule, indented by its depth.
class BuilderLine: NSStackView {
    let path: [Int]
    weak var builder: FilterBuilderView?
    var isSelected = false {
        didSet { layer?.backgroundColor = isSelected ? NSColor.selectedContentBackgroundColor.withAlphaComponent(0.18).cgColor : nil }
    }

    init(path: [Int], depth: Int, builder: FilterBuilderView) {
        self.path = path
        self.builder = builder
        super.init(frame: .zero)
        orientation = .horizontal
        alignment = .centerY
        distribution = .fill
        spacing = 4
        edgeInsets = NSEdgeInsets(top: 0, left: 4 + CGFloat(depth) * 20, bottom: 0, right: 4)
        wantsLayer = true
        layer?.cornerRadius = 4
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: FilterBuilderView.lineHeight).isActive = true
        registerForDraggedTypes([fieldDragType, ruleDragType])
    }

    @available(*, unavailable)
    required init(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    var isGroupLine: Bool { false }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(builder)
        builder?.select(path)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
    }

    override func mouseEntered(with event: NSEvent) {
        builder?.hover(path)
    }

    override func mouseExited(with event: NSEvent) {
        if builder?.hovered == path { builder?.hover(nil) }
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard builder?.canEdit == true else { return [] }
        layer?.borderWidth = 1
        layer?.borderColor = NSColor.controlAccentColor.cgColor
        return sender.draggingPasteboard.availableType(from: [ruleDragType]) != nil ? .move : .copy
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        layer?.borderWidth = 0
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        layer?.borderWidth = 0
        return builder?.drop(sender, on: path, isGroup: isGroupLine) ?? false
    }

    func smallButton(_ title: String, symbol: String? = nil, tip: String, action: Selector) -> NSButton {
        let button = symbol.map { NSButton(title: title, image: NSImage(systemSymbolName: $0, accessibilityDescription: tip) ?? NSImage(), target: self, action: action) }
            ?? NSButton(title: title, target: self, action: action)
        button.bezelStyle = .accessoryBarAction
        button.controlSize = .small
        button.font = .systemFont(ofSize: 12.5)
        button.imagePosition = title.isEmpty ? .imageOnly : .imageLeading
        button.toolTip = tip
        button.setAccessibilityLabel(tip)
        button.setContentHuggingPriority(.required, for: .horizontal)
        return button
    }
}

/// `[Tous ▾] les critères suivants  + Règle  + Groupe`.
private final class GroupHeaderLine: BuilderLine {
    init(group: FilterGroup, path: [Int], depth: Int, builder: FilterBuilderView, accessory: NSView?) {
        super.init(path: path, depth: depth, builder: builder)
        let kind = NSPopUpButton()
        kind.controlSize = .small
        kind.font = .systemFont(ofSize: 12, weight: .medium)
        kind.addItems(withTitles: [String(localized: "Tous"), String(localized: "Au moins un"), String(localized: "Aucun")])
        kind.selectItem(at: FilterGroup.Kind.allCases.firstIndex(of: group.kind) ?? 0)
        kind.target = self
        kind.action = #selector(kindChosen(_:))
        kind.toolTip = String(localized: "Tous : $and · Au moins un : $or · Aucun : $nor")
        kind.setAccessibilityLabel(String(localized: "Combinaison des règles du groupe"))
        let label = NSTextField(labelWithString: String(localized: "les critères suivants"))
        label.font = .systemFont(ofSize: 13)
        label.textColor = .secondaryLabelColor
        let addRule = smallButton(String(localized: "Règle"), symbol: "plus", tip: String(localized: "Ajouter une règle"), action: #selector(addRuleClicked(_:)))
        let addGroup = smallButton(String(localized: "Groupe"), symbol: "plus", tip: String(localized: "Ajouter un groupe"), action: #selector(addGroupClicked(_:)))
        addGroup.isEnabled = path.count < 2
        var views: [NSView] = [kind, label, addRule, addGroup, flexibleSpace()]
        if let accessory { views.append(accessory) }
        if !path.isEmpty {
            views.append(smallButton("", symbol: "xmark", tip: String(localized: "Supprimer le groupe"), action: #selector(removeClicked(_:))))
        }
        views.forEach(addArrangedSubview)
    }

    @available(*, unavailable)
    required init(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isGroupLine: Bool { true }

    @objc private func kindChosen(_ sender: NSPopUpButton) {
        builder?.setKind(FilterGroup.Kind.allCases[max(0, sender.indexOfSelectedItem)], at: path)
    }

    @objc private func addRuleClicked(_ sender: Any?) {
        builder?.addRule(in: path)
    }

    @objc private func addGroupClicked(_ sender: Any?) {
        builder?.addGroup(in: path)
    }

    @objc private func removeClicked(_ sender: Any?) {
        builder?.remove(at: path)
    }
}

/// What to do in an empty builder.
private final class HintLine: BuilderLine {
    init(depth: Int, builder: FilterBuilderView) {
        super.init(path: [-1], depth: depth, builder: builder)
        let label = NSTextField(labelWithString: String(localized: "Aucune règle : tous les documents. Ajouter une règle, ou glisser une cellule des résultats ici."))
        label.font = .systemFont(ofSize: 12.5)
        label.textColor = .tertiaryLabelColor
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        addArrangedSubview(label)
    }

    @available(*, unavailable)
    required init(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isGroupLine: Bool { true }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        layer?.borderWidth = 0
        return builder?.drop(sender, on: [], isGroup: true) ?? false
    }
}

/// `☑ createdAt [date]  ≥  1 juin 2025 19:00  ×`.
private final class RuleLine: BuilderLine, NSComboBoxDelegate {
    private var rule: FilterRule
    let fieldBox = NSComboBox()
    private let badge = NSTextField(labelWithString: "")
    private let opButton = NSPopUpButton(frame: .zero, pullsDown: true)
    private var editor: RuleValueEditor
    private var fields: [FieldInfo]
    /// Shown while the rule is left out of the filter for want of a field or a value.
    private let warning = NSImageView()
    /// Shown when the field is not in the collection's sample: a click takes the path suggested, if any.
    private let absentMark = NSButton()
    private var suggestedPath: String?

    init(rule: FilterRule, path: [Int], depth: Int, fields: [FieldInfo], builder: FilterBuilderView) {
        self.rule = rule
        self.fields = fields
        editor = RuleValueEditor(rule: rule, fieldKind: .other, raw: FilterBuilderView.mongoLabels)
        super.init(path: path, depth: depth, builder: builder)

        let grip = GripView(path: path)
        let enabled = NSButton(checkboxWithTitle: "", target: self, action: #selector(enabledChanged(_:)))
        enabled.state = rule.enabled ? .on : .off
        enabled.toolTip = String(localized: "Activer ou désactiver la règle")
        enabled.setAccessibilityLabel(String(localized: "Règle active"))

        fieldBox.controlSize = .small
        fieldBox.font = .systemFont(ofSize: 13)
        fieldBox.completes = true
        fieldBox.numberOfVisibleItems = 14
        fieldBox.stringValue = rule.path
        fieldBox.placeholderString = String(localized: "champ")
        fieldBox.delegate = self
        fieldBox.setAccessibilityLabel(String(localized: "Champ"))
        fieldBox.translatesAutoresizingMaskIntoConstraints = false
        fieldBox.widthAnchor.constraint(equalToConstant: 170).isActive = true

        badge.font = .monospacedSystemFont(ofSize: 9, weight: .medium)
        badge.textColor = .secondaryLabelColor
        badge.alignment = .center
        badge.wantsLayer = true
        badge.layer?.cornerRadius = 3
        badge.layer?.backgroundColor = NSColor.quaternaryLabelColor.withAlphaComponent(0.3).cgColor
        badge.translatesAutoresizingMaskIntoConstraints = false
        badge.widthAnchor.constraint(equalToConstant: 34).isActive = true

        opButton.controlSize = .small
        opButton.font = .systemFont(ofSize: 12, weight: .medium)
        opButton.bezelStyle = .accessoryBarAction
        opButton.setContentHuggingPriority(.required, for: .horizontal)

        warning.image = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: nil)
        warning.contentTintColor = .systemOrange
        warning.symbolConfiguration = .init(pointSize: 11, weight: .medium)
        warning.setContentHuggingPriority(.required, for: .horizontal)

        absentMark.image = NSImage(systemSymbolName: "questionmark.circle", accessibilityDescription: nil)
        absentMark.symbolConfiguration = .init(pointSize: 11, weight: .regular)
        absentMark.isBordered = false
        absentMark.contentTintColor = .tertiaryLabelColor
        absentMark.target = self
        absentMark.action = #selector(absentClicked(_:))
        absentMark.setContentHuggingPriority(.required, for: .horizontal)
        absentMark.isHidden = true

        let remove = smallButton("", symbol: "xmark", tip: String(localized: "Supprimer la règle"), action: #selector(removeClicked(_:)))
        [grip, enabled, fieldBox, absentMark, badge, opButton, editor, warning, flexibleSpace(), remove].forEach(addArrangedSubview)
        setFields(fields)
        installEditor()
        updateWarning()
        menu = lineMenu()
    }

    /// The mark of a rule left out of the filter: incomplete, so ignored.
    private func updateWarning() {
        warning.isHidden = !rule.isIncomplete
        let text = rule.path.isEmpty
            ? String(localized: "Règle ignorée : choisissez un champ")
            : String(localized: "Règle ignorée : valeur incomplète ou invalide")
        warning.toolTip = text
        warning.setAccessibilityLabel(text)
    }

    /// The control to fill for the rule to run: its field, else its value.
    func focusProblem() {
        if rule.path.isEmpty {
            window?.makeFirstResponder(fieldBox)
        } else {
            editor.focusValue()
        }
    }

    @available(*, unavailable)
    required init(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private var kind: ValueKind {
        fields.first { $0.path == rule.path }?.kind ?? .other
    }

    func setFields(_ fields: [FieldInfo]) {
        self.fields = fields
        fieldBox.removeAllItems()
        fieldBox.addItems(withObjectValues: fields.map(\.path))
        updateBadge()
        updateAbsent()
        fillOperators()
    }

    /// A field the sample does not have (a typo, or `city` for `address.city`): a discreet mark, and the dotted
    /// path ending with the same name when there is one. `$exists: false` looks for its absence: no mark.
    private func updateAbsent() {
        let path = rule.path
        let known = Set(fields.map(\.path))
        // `items.0.name` and `items.$.name` are `items.name` in the sample.
        let normalized = path.split(separator: ".").filter { part in
            !(part.allSatisfy(\.isNumber) || part == "$" || (part.hasPrefix("$[") && part.hasSuffix("]")))
        }.joined(separator: ".")
        let absent = !path.isEmpty && !fields.isEmpty && rule.op != .notExists && !path.hasPrefix("$")
            && !known.contains(path) && !known.contains(normalized)
            && !known.contains { $0.hasPrefix(normalized + ".") }
        suggestedPath = absent
            ? fields.map(\.path).filter { $0.hasSuffix("." + normalized) }.min { $0.count < $1.count }
            : nil
        absentMark.isHidden = !absent
        let text: String
        if let suggestedPath {
            text = String(localized: "Champ absent de l’échantillon. Vouliez-vous dire « \(suggestedPath) » ? Cliquez pour l’utiliser.")
        } else {
            text = String(localized: "Champ absent de l’échantillon")
        }
        absentMark.toolTip = text
        absentMark.setAccessibilityLabel(text)
        absentMark.contentTintColor = suggestedPath == nil ? .tertiaryLabelColor : .systemOrange
    }

    @objc private func absentClicked(_ sender: Any?) {
        guard let suggestedPath else { return }
        fieldBox.stringValue = suggestedPath
        pathChanged(suggestedPath)
    }

    private func updateBadge() {
        let type = fields.first { $0.path == rule.path }?.dominantType
        badge.stringValue = type.map(Self.shortType) ?? ""
        badge.isHidden = type == nil
        badge.toolTip = type
    }

    private static func shortType(_ type: String) -> String {
        switch type {
        case "string": return "str"
        case "objectId": return "oid"
        case "double": return "dbl"
        case "decimal": return "dec"
        case "array": return "[ ]"
        case "object": return "{ }"
        default: return type
        }
    }

    private func fillOperators() {
        let menu = NSMenu()
        menu.addItem(NSMenuItem(title: OperatorLabels.title(rule.op), action: nil, keyEquivalent: ""))
        let primary = OperatorLabels.primary(for: kind)
        for op in primary { menu.addItem(operatorItem(op)) }
        let more = NSMenu()
        for op in FilterOperator.allCases where !primary.contains(op) { more.addItem(operatorItem(op)) }
        let moreItem = NSMenuItem(title: String(localized: "Plus"), action: nil, keyEquivalent: "")
        moreItem.submenu = more
        menu.addItem(.separator())
        menu.addItem(moreItem)
        opButton.menu = menu
        opButton.toolTip = "\(OperatorLabels.readable(rule.op))   \(rule.op.mongoLabel)"
    }

    /// `≥   $gte`: both forms, the Mongo one quiet.
    private func operatorItem(_ op: FilterOperator) -> NSMenuItem {
        let item = NSMenuItem(title: OperatorLabels.readable(op), action: #selector(operatorChosen(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = op.rawValue
        item.state = op == rule.op ? .on : .off
        let style = NSMutableParagraphStyle()
        style.tabStops = [NSTextTab(textAlignment: .left, location: 130)]
        let title = NSMutableAttributedString(string: OperatorLabels.readable(op) + "\t", attributes: [.font: NSFont.menuFont(ofSize: 13), .paragraphStyle: style])
        title.append(NSAttributedString(string: op.mongoLabel, attributes: [
            .font: NSFont.monospacedSystemFont(ofSize: 12.5, weight: .regular), .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: style,
        ]))
        item.attributedTitle = title
        return item
    }

    private func installEditor(raw: Bool? = nil) {
        let next = RuleValueEditor(rule: rule, fieldKind: kind, raw: raw ?? editor.raw)
        next.onChange = { [weak self] rule in self?.changed(rule) }
        next.onExecute = { [weak self] in self?.builder?.runIfComplete() }
        next.onFocus = { [weak self] in
            guard let self else { return }
            self.builder?.select(self.path)
        }
        if let index = arrangedSubviews.firstIndex(of: editor) {
            removeArrangedSubview(editor)
            editor.removeFromSuperview()
            insertArrangedSubview(next, at: index)
        }
        editor = next
        // A rule still without value takes the one its editor shows (today's date, a type). A complete rule, as
        // read from the filter field, is never changed by being shown.
        if rule.values.isEmpty, next.rule != rule { changed(next.rule) }
    }

    private static func isString(_ value: MongoValue) -> Bool {
        if case .string = value { return true }
        return false
    }

    private func changed(_ next: FilterRule) {
        rule = next
        updateWarning()
        builder?.ruleChanged(next, at: path)
    }

    @objc private func enabledChanged(_ sender: NSButton) {
        rule.enabled = sender.state == .on
        changed(rule)
    }

    @objc private func operatorChosen(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let op = FilterOperator(rawValue: raw), op != rule.op else { return }
        let old = rule.op
        rule.op = op
        // Keep what still makes sense: one value to one, a list to a list.
        if op.arity == 0 {
            rule.values = []
        } else if op.arity == nil, old.arity != nil {
            rule.values = Array(rule.values.prefix(1))
        } else if op.arity == 2 {
            rule.values = rule.values.count >= 1 ? [rule.values[0], rule.values.count > 1 ? rule.values[1] : rule.values[0]] : []
        } else if op.arity == 1 {
            rule.values = Array(rule.values.prefix(1))
        }
        // Text operators and `$type` take a string: another value would not show in their editor.
        if op.isText || op == .type, !rule.values.allSatisfy(Self.isString) {
            rule.values = []
        }
        changed(rule)
        updateAbsent()
        fillOperators()
        installEditor()
    }

    func controlTextDidBeginEditing(_ obj: Notification) {
        builder?.select(path)
    }

    func controlTextDidChange(_ obj: Notification) {
        pathChanged(fieldBox.stringValue)
    }

    func comboBoxWillPopUp(_ notification: Notification) {
        if let fresh = builder?.freshFields(), fresh != fields { setFields(fresh) }
    }

    func comboBoxSelectionDidChange(_ notification: Notification) {
        guard let path = fieldBox.objectValueOfSelectedItem as? String else { return }
        pathChanged(path)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            builder?.runIfComplete()
            return true
        }
        return false
    }

    private func pathChanged(_ path: String) {
        let trimmed = path.trimmingCharacters(in: .whitespaces)
        guard trimmed != rule.path else { return }
        let oldKind = kind
        rule.path = trimmed
        changed(rule)
        updateBadge()
        updateAbsent()
        if kind != oldKind {
            fillOperators()
            if rule.values.isEmpty { installEditor() }
        }
    }

    @objc private func removeClicked(_ sender: Any?) {
        builder?.remove(at: path)
    }

    private func lineMenu() -> NSMenu {
        let menu = NSMenu()
        for (title, action) in [
            (String(localized: "Dupliquer la règle"), #selector(duplicateClicked(_:))),
            (String(localized: "Monter"), #selector(upClicked(_:))),
            (String(localized: "Descendre"), #selector(downClicked(_:))),
            (String(localized: "Supprimer la règle"), #selector(removeClicked(_:))),
        ] {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            menu.addItem(item)
        }
        return menu
    }

    @objc private func duplicateClicked(_ sender: Any?) {
        builder?.duplicate(at: path)
    }

    @objc private func upClicked(_ sender: Any?) {
        builder?.moveBy(-1, at: path)
    }

    @objc private func downClicked(_ sender: Any?) {
        builder?.moveBy(1, at: path)
    }
}

/// The handle a rule is dragged by, to another place or another group.
private final class GripView: NSImageView, NSDraggingSource {
    let path: [Int]

    init(path: [Int]) {
        self.path = path
        super.init(frame: .zero)
        image = NSImage(systemSymbolName: "line.3.horizontal", accessibilityDescription: String(localized: "Déplacer la règle"))
        contentTintColor = .tertiaryLabelColor
        toolTip = String(localized: "Glisser pour déplacer la règle")
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: 14).isActive = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func mouseDown(with event: NSEvent) {}

    override func mouseDragged(with event: NSEvent) {
        let item = NSPasteboardItem()
        item.setString(path.map(String.init).joined(separator: ","), forType: ruleDragType)
        let dragging = NSDraggingItem(pasteboardWriter: item)
        let line = superview ?? self
        let image = NSImage(size: line.bounds.size, flipped: false) { _ in
            line.bitmapImageRepForCachingDisplay(in: line.bounds).map { rep in
                line.cacheDisplay(in: line.bounds, to: rep)
                rep.draw()
            }
            return true
        }
        dragging.setDraggingFrame(convert(line.bounds, from: line), contents: image)
        beginDraggingSession(with: [dragging], event: event, source: self)
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .withinApplication ? .move : []
    }
}

/// Takes the room left in a line, pushing what follows to its end.
func flexibleSpace() -> NSView {
    let view = NSView()
    view.translatesAutoresizingMaskIntoConstraints = false
    view.setContentHuggingPriority(.init(1), for: .horizontal)
    view.setContentCompressionResistancePriority(.init(1), for: .horizontal)
    return view
}

private final class FlippedStack: NSStackView {
    override var isFlipped: Bool { true }
}

extension FilterRule {
    /// Started but left out of the filter: a field without its value (or an unreadable one), or values without a
    /// field. A blank new rule is not, nor a disabled one.
    var isIncomplete: Bool {
        enabled && !isComplete && !(path.isEmpty && values.isEmpty)
    }
}
