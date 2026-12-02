import AppKit
import Engine

/// The query the builder writes, as the shell reads it, kept in step with the rules: the selected or hovered
/// rule's fragment is lit, and a click on a fragment selects its rule. Disabled rules show as comments.
final class QueryPreviewView: NSView {
    var onSelectRule: (([Int]) -> Void)?
    var onCopy: ((QueryCopyFormat) -> Void)?
    var onEdit: (() -> Void)?
    var onPaste: (() -> Void)?
    private let textView = PreviewTextView()
    private let scroll = NSScrollView()
    private var height: NSLayoutConstraint!
    /// Each written rule's place in the text, by its path.
    private var ranges: [(path: [Int], range: NSRange)] = []
    private var selected: [Int]?
    private var hovered: [Int]?

    private static let font = NSFont.monospacedSystemFont(ofSize: 12.5, weight: .regular)
    private static let lineHeight: CGFloat = 15

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false

        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = true
        textView.drawsBackground = false
        textView.textContainerInset = NSSize(width: 4, height: 3)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.setAccessibilityLabel(String(localized: "Aperçu de la requête"))
        textView.onClick = { [weak self] index in self?.clicked(at: index) }
        textView.onPaste = { [weak self] in self?.onPaste?() }

        scroll.documentView = textView
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = true
        scroll.backgroundColor = .textBackgroundColor
        scroll.wantsLayer = true
        scroll.layer?.cornerRadius = 4
        scroll.translatesAutoresizingMaskIntoConstraints = false

        let copy = QueryCopyControl(keyEquivalent: false)
        copy.onCopy = { [weak self] format in self?.onCopy?(format) }
        let edit = symbolButton("pencil", title: String(localized: "Éditer"), tip: String(localized: "Éditer la requête sur plusieurs lignes (⌥⌘E)"), target: self, action: #selector(editClicked(_:)))
        edit.controlSize = .small
        let buttons = NSStackView(views: [copy, edit])
        buttons.orientation = .vertical
        buttons.alignment = .leading
        buttons.spacing = 2
        buttons.translatesAutoresizingMaskIntoConstraints = false

        addSubview(scroll)
        addSubview(buttons)
        height = scroll.heightAnchor.constraint(equalToConstant: Self.lineHeight * 2 + 6)
        // Never shorter than its buttons: the text then takes the room.
        height.priority = .defaultHigh
        NSLayoutConstraint.activate([
            bottomAnchor.constraint(greaterThanOrEqualTo: buttons.bottomAnchor),
            scroll.topAnchor.constraint(equalTo: topAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: buttons.leadingAnchor, constant: -6),
            buttons.topAnchor.constraint(equalTo: topAnchor),
            buttons.trailingAnchor.constraint(equalTo: trailingAnchor),
            height,
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// The query of the rules: `find(filter, projection).sort(sort).limit(n)` once one of these is set, the
    /// filter alone otherwise.
    func show(group: FilterGroup, options: MongoQuery) {
        let encoded = FilterModel.encode(group, style: .shell)
        var query = options
        query.filter = encoded.filter
        let layout = MongoQueryText.layout(query, style: .shell)
        var text = layout.text
        ranges = encoded.ranges.map { ($0.key, NSRange(location: layout.filterStart + $0.value.lowerBound, length: $0.value.count)) }
        // Rules not sent, as comments after the query: the disabled ones, and those still incomplete, said so.
        for (path, rule) in Self.unsentRules(group, prefix: []) {
            let comment: String
            if rule.enabled {
                comment = rule.path.isEmpty
                    ? String(localized: "// règle ignorée : champ manquant")
                    : String(localized: "// \(rule.path) ignorée : valeur incomplète")
            } else {
                guard let fragment = FilterModel.fragment(rule) else { continue }
                comment = "// " + String(MongoQueryText.format(fragment, style: .shellCompact).dropFirst(2).dropLast(2))
            }
            text += "\n"
            let start = (text as NSString).length
            text += comment
            ranges.append((path, NSRange(location: start, length: (text as NSString).length - start)))
        }
        setText(text)
    }

    /// The filter field's own text, for a filter the rules cannot show: indented when it reads, as is otherwise.
    func show(text: String, options: MongoQuery) {
        ranges = []
        var query = options
        if let filter = try? QueryFields.filterObject(text) {
            query.filter = filter
            setText(MongoQueryText.format(query, style: .shell))
        } else {
            setText(text)
        }
    }

    func highlight(selected: [Int]?, hovered: [Int]?) {
        self.selected = selected
        self.hovered = hovered
        paintHighlights()
    }

    /// The disabled rules and the incomplete ones, which the filter leaves out.
    private static func unsentRules(_ group: FilterGroup, prefix: [Int]) -> [([Int], FilterRule)] {
        group.items.enumerated().flatMap { index, item -> [([Int], FilterRule)] in
            switch item {
            case .rule(let rule): return !rule.enabled || rule.isIncomplete ? [(prefix + [index], rule)] : []
            case .group(let child): return unsentRules(child, prefix: prefix + [index])
            }
        }
    }

    private func setText(_ text: String) {
        guard let storage = textView.textStorage else { return }
        storage.setAttributedString(NSAttributedString(string: text))
        ShellHighlighter.paint(storage, font: Self.font)
        let lines = text.reduce(1) { $1 == "\n" ? $0 + 1 : $0 }
        height.constant = CGFloat(min(max(lines, 2), 10)) * Self.lineHeight + 6
        paintHighlights()
    }

    private func paintHighlights() {
        guard let layout = textView.layoutManager else { return }
        let full = NSRange(location: 0, length: (textView.string as NSString).length)
        layout.removeTemporaryAttribute(.backgroundColor, forCharacterRange: full)
        for (path, color) in [(hovered, NSColor.controlAccentColor.withAlphaComponent(0.12)), (selected, NSColor.controlAccentColor.withAlphaComponent(0.28))] {
            guard let path else { continue }
            for entry in ranges where entry.path == path && NSMaxRange(entry.range) <= full.length {
                layout.addTemporaryAttribute(.backgroundColor, value: color, forCharacterRange: entry.range)
            }
        }
        if let path = selected, let range = ranges.first(where: { $0.path == path })?.range {
            textView.scrollRangeToVisible(range)
        }
    }

    /// The rule whose fragment holds the clicked character; the innermost when fragments nest.
    private func clicked(at index: Int) {
        let hits = ranges.filter { NSLocationInRange(index, $0.range) }
        guard let hit = hits.min(by: { $0.range.length < $1.range.length }) else { return }
        onSelectRule?(hit.path)
    }

    @objc private func editClicked(_ sender: Any?) {
        onEdit?()
    }
}

/// A read-only text view that reports the character clicked and hands ⌘V to the builder.
private final class PreviewTextView: NSTextView {
    var onClick: ((Int) -> Void)?
    var onPaste: (() -> Void)?

    override func mouseDown(with event: NSEvent) {
        super.mouseDown(with: event)
        guard selectedRange().length == 0 else { return }
        let point = convert(event.locationInWindow, from: nil)
        onClick?(characterIndexForInsertion(at: point))
    }

    override func paste(_ sender: Any?) {
        onPaste?()
    }

    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(paste(_:)) { return NSPasteboard.general.string(forType: .string) != nil }
        return super.validateUserInterfaceItem(item)
    }
}

/// Colors shell syntax as the JSON editor colors JSON: keys, strings, numbers, helpers and comments.
enum ShellHighlighter {
    static func paint(_ storage: NSTextStorage, font: NSFont) {
        let text = storage.string as NSString
        let full = NSRange(location: 0, length: text.length)
        storage.beginEditing()
        storage.setAttributes([.font: font, .foregroundColor: NSColor.labelColor], range: full)
        func color(_ start: Int, _ end: Int, _ color: NSColor) {
            storage.addAttribute(.foregroundColor, value: color, range: NSRange(location: start, length: end - start))
        }
        func char(_ index: Int) -> unichar { index < text.length ? text.character(at: index) : 0 }
        func isWord(_ c: unichar) -> Bool {
            (c >= 48 && c <= 57) || (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c == 95 || c == 36
        }
        func nextNonSpace(_ index: Int) -> unichar {
            var look = index
            while look < text.length, char(look) == 32 || char(look) == 10 { look += 1 }
            return char(look)
        }
        var previous: unichar = 40  // "(": a regex may start the text
        var index = 0
        while index < text.length {
            let c = char(index)
            let start = index
            switch c {
            case 47 where char(index + 1) == 47:  // `//` comment, to the end of the line
                while index < text.length, char(index) != 10 { index += 1 }
                color(start, index, .tertiaryLabelColor)
                storage.addAttribute(.obliqueness, value: 0.12, range: NSRange(location: start, length: index - start))
            case 34, 39:  // a string, a key when a colon follows
                index += 1
                while index < text.length, char(index) != c {
                    index += char(index) == 92 ? 2 : 1
                }
                index = min(index + 1, text.length)
                color(start, index, nextNonSpace(index) == 58 ? .systemBlue : jsonStringColor)
            case 47 where [40, 91, 123, 44, 58].contains(previous):  // a regex literal
                index += 1
                var inClass = false
                while index < text.length {
                    let current = char(index)
                    if current == 92 { index += 2; continue }
                    if current == 91 { inClass = true }
                    if current == 93 { inClass = false }
                    index += 1
                    if current == 47, !inClass { break }
                }
                while index < text.length, isWord(char(index)) { index += 1 }
                color(start, index, .systemRed)
            case 45, 48 ... 57:
                index += 1
                while index < text.length, (48 ... 57).contains(char(index)) || [46, 101, 69, 43, 45].contains(char(index)) { index += 1 }
                color(start, index, .systemPurple)
            case _ where isWord(c):
                while index < text.length, isWord(char(index)) { index += 1 }
                let word = text.substring(with: NSRange(location: start, length: index - start))
                let next = nextNonSpace(index)
                if next == 58 {
                    color(start, index, .systemBlue)
                } else if next == 40 || ["true", "false", "null"].contains(word) {
                    color(start, index, .systemOrange)
                }
            default:
                index += 1
                if "{}[],:().".utf16.contains(c) { color(start, index, .secondaryLabelColor) }
            }
            if c != 32, c != 10 { previous = char(index - 1) }
        }
        storage.endEditing()
    }
}
