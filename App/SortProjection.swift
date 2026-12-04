import AppKit
import Engine

/// The sort as chips (`createdAt ↓`: a click flips it, a drag reorders, the menu removes) and the projection
/// as fields to tick, kept in step with the Sort and Projection fields of the query form.
final class SortProjectionBar: NSStackView {
    /// The sort or projection field was rewritten.
    var onChange: (() -> Void)?
    /// The fields to offer.
    var fieldList: (() -> [FieldInfo])?
    private weak var fields: QueryFields?
    private let chips = ChipStack()
    private let addSort = NSPopUpButton(frame: .zero, pullsDown: true)
    private let sortNote = NSTextField(labelWithString: "")
    private let projectionButton = NSButton()
    /// « Projection : tous les champs », laid out by the builder's footer, after its flexible space (not in this
    /// stack, so the sort and the projection never overlap the count).
    let projectionGroup = NSStackView()
    private var popover: NSPopover?

    init() {
        super.init(frame: .zero)
        orientation = .horizontal
        alignment = .centerY
        spacing = 4
        translatesAutoresizingMaskIntoConstraints = false

        let sortTitle = Self.title(String(localized: "Tri"))
        chips.orientation = .horizontal
        chips.spacing = 4
        chips.onMove = { [weak self] from, to in self?.moveSort(from: from, to: to) }

        addSort.bezelStyle = .accessoryBarAction
        addSort.controlSize = .small
        (addSort.cell as? NSPopUpButtonCell)?.arrowPosition = .noArrow
        addSort.toolTip = String(localized: "Trier sur un champ")
        addSort.menu = NSMenu()
        addSort.menu?.delegate = self

        sortNote.font = .systemFont(ofSize: 12.5)
        sortNote.textColor = .tertiaryLabelColor

        let projectionTitle = Self.title(String(localized: "Projection"))
        projectionButton.bezelStyle = .accessoryBarAction
        projectionButton.controlSize = .small
        projectionButton.font = .systemFont(ofSize: 12.5)
        projectionButton.target = self
        projectionButton.action = #selector(showProjection(_:))
        projectionButton.toolTip = String(localized: "Choisir les champs affichés")
        (projectionButton.cell as? NSButtonCell)?.lineBreakMode = .byTruncatingTail
        projectionButton.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        for view in [sortTitle, chips, sortNote, addSort] { addArrangedSubview(view) }
        // Too narrow: the chips are clipped rather than drawn over what follows.
        setClippingResistancePriority(.defaultLow, for: .horizontal)
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        projectionGroup.orientation = .horizontal
        projectionGroup.alignment = .centerY
        projectionGroup.spacing = 4
        projectionGroup.translatesAutoresizingMaskIntoConstraints = false
        projectionGroup.addArrangedSubview(projectionTitle)
        projectionGroup.addArrangedSubview(projectionButton)
        projectionGroup.setClippingResistancePriority(.defaultLow, for: .horizontal)
        projectionGroup.setContentCompressionResistancePriority(.init(600), for: .horizontal)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func attach(_ fields: QueryFields) {
        self.fields = fields
        refresh()
    }

    private static func title(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 12.5, weight: .medium)
        label.textColor = .secondaryLabelColor
        return label
    }

    // MARK: Sort

    /// The sort field as (path, direction) pairs; nil when it holds more than 1 and -1 (`$meta`, say).
    private func sortPairs() -> [(String, Int)]? {
        guard let fields else { return [] }
        guard let object = try? QueryFields.optionalObject(fields.sort.stringValue, label: "") else {
            return fields.sort.stringValue.trimmingCharacters(in: .whitespaces).isEmpty ? [] : nil
        }
        var pairs: [(String, Int)] = []
        for (key, value) in object.pairs {
            switch value {
            case .int(let number) where number == 1 || number == -1: pairs.append((key, number))
            case .int32(let number) where number == 1 || number == -1: pairs.append((key, Int(number)))
            case .double(let number) where number == 1 || number == -1: pairs.append((key, Int(number)))
            default: return nil
            }
        }
        return pairs
    }

    private func writeSort(_ pairs: [(String, Int)]) {
        guard let fields else { return }
        fields.sort.stringValue = pairs.isEmpty ? "" : MongoQueryText.format(MongoObject(pairs.map { ($0.0, .int($0.1)) }), style: .shellCompact)
        refresh()
        onChange?()
    }

    /// A click on a column header: its field sorts first, ascending, or flips when already sorted on.
    func toggleSort(_ path: String) {
        guard var pairs = sortPairs() else { return }
        if let index = pairs.firstIndex(where: { $0.0 == path }) {
            pairs[index].1 = -pairs[index].1
        } else {
            pairs.insert((path, 1), at: 0)
        }
        writeSort(pairs)
    }

    private func moveSort(from: Int, to: Int) {
        guard var pairs = sortPairs(), pairs.indices.contains(from) else { return }
        let pair = pairs.remove(at: from)
        pairs.insert(pair, at: min(max(0, to > from ? to - 1 : to), pairs.count))
        writeSort(pairs)
    }

    private func chipClicked(_ index: Int) {
        guard var pairs = sortPairs(), pairs.indices.contains(index) else { return }
        pairs[index].1 = -pairs[index].1
        writeSort(pairs)
    }

    @objc private func removeSort(_ sender: NSMenuItem) {
        guard var pairs = sortPairs(), pairs.indices.contains(sender.tag) else { return }
        pairs.remove(at: sender.tag)
        writeSort(pairs)
    }

    @objc private func addSortChosen(_ sender: NSMenuItem) {
        guard let path = sender.representedObject as? String, var pairs = sortPairs() else { return }
        pairs.removeAll { $0.0 == path }
        pairs.append((path, 1))
        writeSort(pairs)
    }

    /// Chips, add button and projection title, from the fields.
    func refresh() {
        chips.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let pairs = sortPairs()
        sortNote.isHidden = pairs != nil
        sortNote.stringValue = String(localized: "avancé, en texte")
        addSort.isEnabled = pairs != nil
        for (index, pair) in (pairs ?? []).enumerated() {
            let chip = SortChip(title: "\(pair.0) \(pair.1 > 0 ? "↑" : "↓")", index: index)
            chip.toolTip = pair.1 > 0
                ? String(localized: "Croissant : cliquer pour inverser, glisser pour changer l’ordre")
                : String(localized: "Décroissant : cliquer pour inverser, glisser pour changer l’ordre")
            chip.onClick = { [weak self] in self?.chipClicked(index) }
            let menu = NSMenu()
            let remove = NSMenuItem(title: String(localized: "Retirer du tri"), action: #selector(removeSort(_:)), keyEquivalent: "")
            remove.target = self
            remove.tag = index
            menu.addItem(remove)
            chip.menu = menu
            chips.addArrangedSubview(chip)
        }
        let plus = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        plus.image = NSImage(systemSymbolName: "plus", accessibilityDescription: String(localized: "Trier sur un champ"))
        addSort.menu?.removeAllItems()
        addSort.menu?.addItem(plus)
        projectionButton.title = projectionSummary()
    }

    // MARK: Projection

    private enum Projection {
        /// Only the ticked fields; `_id` too unless unticked.
        case include(Set<String>, id: Bool)
        /// Every field but the ticked ones.
        case exclude(Set<String>)
        /// Expressions (`$slice`, `$elemMatch`…): text only.
        case advanced
    }

    private func projection() -> Projection {
        guard let fields else { return .include([], id: true) }
        let text = fields.projection.stringValue.trimmingCharacters(in: .whitespaces)
        if text.isEmpty { return .include([], id: true) }
        guard let object = try? QueryFields.optionalObject(text, label: "") else { return .advanced }
        func flag(_ value: MongoValue) -> Bool? {
            switch value {
            case .int(let number): return number == 0 ? false : number == 1 ? true : nil
            case .int32(let number): return number == 0 ? false : number == 1 ? true : nil
            case .double(let number): return number == 0 ? false : number == 1 ? true : nil
            case .bool(let value): return value
            default: return nil
            }
        }
        var included: Set<String> = []
        var excluded: Set<String> = []
        var id = true
        for (key, value) in object.pairs {
            guard let shown = flag(value) else { return .advanced }
            if key == "_id" {
                id = shown
            } else if shown {
                included.insert(key)
            } else {
                excluded.insert(key)
            }
        }
        if !included.isEmpty, !excluded.isEmpty { return .advanced }
        if !excluded.isEmpty { return id ? .exclude(excluded) : .exclude(excluded.union(["_id"])) }
        if included.isEmpty, !id { return .exclude(["_id"]) }
        return .include(included, id: id)
    }

    private func writeProjection(_ projection: Projection, order: [String]) {
        guard let fields else { return }
        var pairs: [(String, MongoValue)] = []
        switch projection {
        case .include(let shown, let id):
            pairs = order.filter { shown.contains($0) && $0 != "_id" }.map { ($0, .int(1)) }
            if !id { pairs.append(("_id", .int(0))) }
        case .exclude(let hidden):
            pairs = order.filter { hidden.contains($0) }.map { ($0, .int(0)) }
        case .advanced:
            return
        }
        fields.projection.stringValue = pairs.isEmpty ? "" : MongoQueryText.format(MongoObject(pairs), style: .shellCompact)
        refresh()
        onChange?()
    }

    private func projectionSummary() -> String {
        switch projection() {
        case .include(let shown, let id):
            if shown.isEmpty { return id ? String(localized: "tous les champs") : String(localized: "tous sauf _id") }
            return countText(shown.count + (id ? 1 : 0), one: String(localized: "champ"), many: String(localized: "champs"))
        case .exclude(let hidden):
            return countText(hidden.count, one: String(localized: "masqué"), many: String(localized: "masqués"))
        case .advanced:
            return String(localized: "avancée, en texte")
        }
    }

    @objc private func showProjection(_ sender: NSButton) {
        if let popover, popover.isShown { return popover.close() }
        let controller = ProjectionPicker(fields: (fieldList?() ?? []).map(\.path), current: projection())
        controller.onChange = { [weak self] projection, order in self?.writeProjection(projection, order: order) }
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = controller
        popover.show(relativeTo: sender.bounds, of: sender, preferredEdge: .maxY)
        self.popover = popover
    }

    /// The fields to tick, in their order, with a choice between « show only » and « hide ».
    private final class ProjectionPicker: NSViewController {
        var onChange: ((Projection, [String]) -> Void)?
        private let paths: [String]
        private var current: Projection
        private let mode = NSSegmentedControl(
            labels: [String(localized: "Tout masquer sauf…"), String(localized: "Masquer…")], trackingMode: .selectOne, target: nil, action: nil
        )
        private var boxes: [NSButton] = []

        init(fields: [String], current: Projection) {
            var paths = fields
            if !paths.contains("_id") { paths.insert("_id", at: 0) }
            self.paths = paths
            self.current = current
            super.init(nibName: nil, bundle: nil)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override func loadView() {
            let stack = NSStackView()
            stack.orientation = .vertical
            stack.alignment = .leading
            stack.spacing = 6
            stack.edgeInsets = NSEdgeInsets(top: 10, left: 10, bottom: 10, right: 10)
            if case .advanced = current {
                let note = NSTextField(wrappingLabelWithString: String(localized: "Projection avancée : modifiable en texte uniquement, dans le champ Projection."))
                note.font = .systemFont(ofSize: 13)
                note.preferredMaxLayoutWidth = 240
                stack.addArrangedSubview(note)
                view = stack
                return
            }
            mode.controlSize = .small
            mode.target = self
            mode.action = #selector(changed(_:))
            if case .exclude = current { mode.selectedSegment = 1 } else { mode.selectedSegment = 0 }
            stack.addArrangedSubview(mode)

            let list = NSStackView()
            list.orientation = .vertical
            list.alignment = .leading
            list.spacing = 2
            for path in paths {
                let box = NSButton(checkboxWithTitle: path, target: self, action: #selector(changed(_:)))
                box.font = .monospacedSystemFont(ofSize: 12.5, weight: .regular)
                box.state = isTicked(path) ? .on : .off
                boxes.append(box)
                list.addArrangedSubview(box)
            }
            let scroll = NSScrollView()
            let document = FlippedView()
            document.translatesAutoresizingMaskIntoConstraints = false
            list.translatesAutoresizingMaskIntoConstraints = false
            document.addSubview(list)
            scroll.documentView = document
            scroll.hasVerticalScroller = true
            scroll.drawsBackground = false
            scroll.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                list.topAnchor.constraint(equalTo: document.topAnchor),
                list.leadingAnchor.constraint(equalTo: document.leadingAnchor),
                list.trailingAnchor.constraint(equalTo: document.trailingAnchor),
                list.bottomAnchor.constraint(equalTo: document.bottomAnchor),
                document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
                scroll.widthAnchor.constraint(equalToConstant: 260),
                scroll.heightAnchor.constraint(equalToConstant: min(320, CGFloat(paths.count) * 20 + 4)),
            ])
            stack.addArrangedSubview(scroll)
            let clear = NSButton(title: String(localized: "Tout afficher"), target: self, action: #selector(clearAll(_:)))
            clear.controlSize = .small
            clear.bezelStyle = .rounded
            stack.addArrangedSubview(clear)
            view = stack
        }

        private func isTicked(_ path: String) -> Bool {
            switch current {
            case .include(let shown, let id): return path == "_id" ? id && !shown.isEmpty : shown.contains(path)
            case .exclude(let hidden): return hidden.contains(path)
            case .advanced: return false
            }
        }

        @objc private func changed(_ sender: Any?) {
            let ticked = Set(zip(paths, boxes).filter { $0.1.state == .on }.map(\.0))
            if mode.selectedSegment == 0 {
                // « Tout masquer sauf… »: _id stays unless unticked once another field is ticked.
                let shown = ticked.subtracting(["_id"])
                current = .include(shown, id: shown.isEmpty || ticked.contains("_id"))
            } else {
                current = .exclude(ticked)
            }
            onChange?(current, paths)
        }

        @objc private func clearAll(_ sender: Any?) {
            boxes.forEach { $0.state = .off }
            current = .include([], id: true)
            onChange?(current, paths)
        }
    }
}

extension SortProjectionBar: NSMenuDelegate {
    /// The fields to sort on, those already in the sort left out.
    func menuNeedsUpdate(_ menu: NSMenu) {
        let used = Set((sortPairs() ?? []).map(\.0))
        while menu.items.count > 1 { menu.removeItem(at: 1) }
        for field in fieldList?() ?? [] where !used.contains(field.path) {
            let item = NSMenuItem(title: field.path, action: #selector(addSortChosen(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = field.path
            menu.addItem(item)
        }
    }
}

/// `createdAt ↓`: a click flips it, a drag moves it among the others.
private final class SortChip: NSView, NSDraggingSource {
    var onClick: (() -> Void)?
    let index: Int
    private let label: NSTextField
    private var dragged = false

    init(title: String, index: Int) {
        self.index = index
        label = NSTextField(labelWithString: title)
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.15).cgColor
        label.font = .monospacedSystemFont(ofSize: 12.5, weight: .regular)
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 7),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -7),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            heightAnchor.constraint(equalToConstant: 18),
        ])
        setAccessibilityRole(.button)
        setAccessibilityLabel(title)
        setAccessibilityHelp(String(localized: "Inverser le sens du tri"))
    }

    // Reachable with Tab, flipped with Space or Return, and by VoiceOver's press.
    override var acceptsFirstResponder: Bool { true }
    override var canBecomeKeyView: Bool { true }
    override var focusRingMaskBounds: NSRect { bounds }

    override func drawFocusRingMask() {
        NSBezierPath(roundedRect: bounds, xRadius: 8, yRadius: 8).fill()
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 49 || event.keyCode == 36 || event.keyCode == 76 {
            onClick?()
            return
        }
        super.keyDown(with: event)
    }

    override func accessibilityPerformPress() -> Bool {
        onClick?()
        return true
    }

    override func isAccessibilityElement() -> Bool { true }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func mouseDown(with event: NSEvent) {
        dragged = false
    }

    override func mouseDragged(with event: NSEvent) {
        guard !dragged else { return }
        dragged = true
        let item = NSPasteboardItem()
        item.setString(String(index), forType: sortDragType)
        let dragging = NSDraggingItem(pasteboardWriter: item)
        let image = NSImage(size: bounds.size, flipped: false) { [weak self] _ in
            guard let self, let rep = self.bitmapImageRepForCachingDisplay(in: self.bounds) else { return false }
            self.cacheDisplay(in: self.bounds, to: rep)
            return rep.draw()
        }
        dragging.setDraggingFrame(bounds, contents: image)
        beginDraggingSession(with: [dragging], event: event, source: self)
    }

    override func mouseUp(with event: NSEvent) {
        if !dragged { onClick?() }
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .withinApplication ? .move : []
    }
}

private let sortDragType = NSPasteboard.PasteboardType("app.lucarne.sort-key")

/// The chips; a chip dropped among them takes the place under the mouse.
private final class ChipStack: NSStackView {
    var onMove: ((Int, Int) -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes([sortDragType])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { .move }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { .move }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let from = sender.draggingPasteboard.string(forType: sortDragType).flatMap(Int.init) else { return false }
        let x = convert(sender.draggingLocation, from: nil).x
        let to = arrangedSubviews.firstIndex { $0.frame.midX > x } ?? arrangedSubviews.count
        onMove?(from, to)
        return true
    }
}

private final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}
