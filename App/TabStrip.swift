import AppKit

/// The color that marks a connection everywhere: the one chosen for it, never another. A connection
/// without a color stays neutral gray.
func connectionAccent(_ favorite: Favorite?) -> NSColor {
    favoriteColor(favorite?.color) ?? .systemGray
}

/// The color of a connection's name in text: its own, else the text color.
func connectionTextColor(_ color: String?) -> NSColor {
    favoriteColor(color) ?? .labelColor
}

/// The PROD mark, the same everywhere: a small red capsule with « PROD » in white, 10 pt bold. `onColor`: set
/// on a colored fill (a connection pill), it gets a white ring so that it stays apart from a red connection.
final class ProdBadge: NSView {
    init(onColor: Bool = false) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.backgroundColor = NSColor.systemRed.cgColor
        layer?.cornerRadius = 7
        if onColor {
            layer?.borderWidth = 1
            layer?.borderColor = NSColor.white.cgColor
        }
        let label = NSTextField(labelWithString: "PROD")
        label.font = .systemFont(ofSize: 10, weight: .bold)
        label.textColor = .white
        label.alignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        label.setAccessibilityElement(false)
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            heightAnchor.constraint(equalToConstant: 14),
        ])
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        toolTip = String(localized: "Connexion de production")
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityLabel(String(localized: "production"))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

/// Whether a connection's name already says production (`Client PROD`, `api-prod`): the PROD badge is then left
/// out, not shown twice. `preprod` and `product` are other words.
func nameMentionsProduction(_ name: String) -> Bool {
    name.lowercased().split { !$0.isLetter && !$0.isNumber }.contains { $0 == "prod" || $0 == "production" }
}

/// The fill and text colors of a pill in a connection's color, with a text contrast of at least 4.5:1: white
/// on the color, darkened as much as needed, or near-black on a light color (yellow, light green).
func connectionPillColors(_ color: NSColor) -> (fill: NSColor, text: NSColor) {
    guard let rgb = color.usingColorSpace(.sRGB) else { return (color, .white) }
    func linear(_ c: CGFloat) -> CGFloat { c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
    func luminance(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat) -> CGFloat {
        0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b)
    }
    let r = rgb.redComponent, g = rgb.greenComponent, b = rgb.blueComponent
    let base = luminance(r, g, b)
    // Near-black text (luminance ≈ 0.01) reads at 4.5:1 from 0.22 up; keep a margin.
    if base >= 0.40 {
        return (rgb, NSColor(srgbRed: 0.08, green: 0.08, blue: 0.09, alpha: 1))
    }
    // White reads at 4.5:1 up to a luminance of 0.183.
    var factor: CGFloat = 1
    while factor > 0.2, luminance(r * factor, g * factor, b * factor) > 0.175 { factor -= 0.04 }
    return (NSColor(srgbRed: r * factor, green: g * factor, blue: b * factor, alpha: 1), .white)
}

/// The result tabs, grouped by connection: each group opens with a pill in the connection's color and keeps
/// a band of that color under its tabs; each tab names its collection and, below, its connection and database.
final class TabStrip: NSView {
    struct Item {
        var index: Int
        var title: String
        var subtitle: String
        var isCollection: Bool
        var tooltip: String
        /// An unpinned tab that the next single click in the sidebar replaces: its title is in italics.
        var isPreview = false
    }

    struct Group {
        var name: String?
        var color: NSColor
        var production: Bool
        var readOnly: Bool
        var items: [Item]
    }

    var onSelect: (Int) -> Void = { _ in }
    var onClose: (Int) -> Void = { _ in }
    var onNew: () -> Void = {}

    static let height: CGFloat = 46
    fileprivate static let tabHeight: CGFloat = 38

    private let scroll = NSScrollView()
    private let stack = NSStackView()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        scroll.drawsBackground = false
        scroll.hasHorizontalScroller = true
        scroll.hasVerticalScroller = false
        scroll.autohidesScrollers = true
        scroll.horizontalScrollElasticity = .allowed
        scroll.verticalScrollElasticity = .none
        scroll.scrollerStyle = .overlay
        scroll.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .horizontal
        stack.alignment = .bottom
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 8, bottom: 0, right: 8)
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.setHuggingPriority(.required, for: .horizontal)
        let document = FlippedView()
        document.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(stack)
        scroll.documentView = document
        addSubview(scroll)
        let fitWidth = document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor)
        fitWidth.priority = .defaultLow
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: topAnchor),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            document.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            document.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            document.heightAnchor.constraint(equalTo: scroll.contentView.heightAnchor),
            document.widthAnchor.constraint(greaterThanOrEqualTo: scroll.contentView.widthAnchor),
            stack.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            // Tabs stay on the left; the document only grows past the visible width to scroll.
            stack.trailingAnchor.constraint(lessThanOrEqualTo: document.trailingAnchor),
            fitWidth,
            stack.bottomAnchor.constraint(equalTo: document.bottomAnchor),
            stack.heightAnchor.constraint(equalToConstant: Self.tabHeight),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.stripBackground.setFill()
        bounds.fill()
        NSColor.separatorColor.setFill()
        NSRect(x: 0, y: 0, width: bounds.width, height: 1).fill()
    }

    func show(groups: [Group], selected: Int) {
        stack.arrangedSubviews.forEach {
            stack.removeArrangedSubview($0)
            $0.removeFromSuperview()
        }
        let closable = groups.reduce(0) { $0 + $1.items.count } > 1
        var selectedView: NSView?
        for group in groups {
            let view = TabGroupView(group: group, selected: selected, closable: closable, strip: self)
            stack.addArrangedSubview(view)
            if group.items.contains(where: { $0.index == selected }) { selectedView = view.selectedTab }
        }
        let add = HoverButton(symbol: "plus", label: String(localized: "Nouvel onglet"), size: 26) { [weak self] in
            self?.onNew()
        }
        let addWrapper = NSView()
        addWrapper.translatesAutoresizingMaskIntoConstraints = false
        addWrapper.addSubview(add)
        NSLayoutConstraint.activate([
            addWrapper.heightAnchor.constraint(equalToConstant: Self.tabHeight),
            addWrapper.widthAnchor.constraint(equalToConstant: 28),
            add.centerXAnchor.constraint(equalTo: addWrapper.centerXAnchor),
            add.centerYAnchor.constraint(equalTo: addWrapper.centerYAnchor, constant: -2),
        ])
        stack.addArrangedSubview(addWrapper)
        if let selectedView {
            layoutSubtreeIfNeeded()
            selectedView.scrollToVisible(selectedView.bounds.insetBy(dx: -24, dy: 0))
        }
    }
}

private final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

private extension NSColor {
    /// A step darker than the window, so that the selected tab, drawn in the window color, joins the content.
    static let stripBackground = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(white: 0.11, alpha: 1)
            : NSColor(white: 0.89, alpha: 1)
    }
}

/// One connection: its pill, then its tabs, over a light band of its color with a strong line at the bottom.
private final class TabGroupView: NSView {
    private let color: NSColor
    private(set) var selectedTab: NSView?

    init(group: TabStrip.Group, selected: Int, closable: Bool, strip: TabStrip) {
        color = group.color
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .bottom
        row.spacing = 0
        row.setHuggingPriority(.required, for: .horizontal)
        row.translatesAutoresizingMaskIntoConstraints = false
        if let name = group.name {
            row.addArrangedSubview(GroupPill(name: name, color: group.color, production: group.production, readOnly: group.readOnly))
        }
        for item in group.items {
            let tab = TabItemView(item: item, color: group.color, selected: item.index == selected, closable: closable)
            tab.onSelect = { [weak strip] in strip?.onSelect(item.index) }
            tab.onClose = { [weak strip] in strip?.onClose(item.index) }
            row.addArrangedSubview(tab)
            if item.index == selected { selectedTab = tab }
        }
        addSubview(row)
        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: topAnchor),
            row.leadingAnchor.constraint(equalTo: leadingAnchor),
            row.trailingAnchor.constraint(equalTo: trailingAnchor),
            row.bottomAnchor.constraint(equalTo: bottomAnchor),
            heightAnchor.constraint(equalToConstant: TabStrip.tabHeight),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func draw(_ dirtyRect: NSRect) {
        let band = NSBezierPath(roundedRect: bounds.insetBy(dx: 0, dy: 0), xRadius: 8, yRadius: 8)
        color.withAlphaComponent(0.10).setFill()
        band.fill()
        NSRect(x: 0, y: 0, width: bounds.width, height: 8).fill()
        color.setFill()
        NSRect(x: 0, y: 0, width: bounds.width, height: 3).fill()
    }

    override var isFlipped: Bool { false }
}

/// The connection's name, white on its color, with PROD and read-only marks.
private final class GroupPill: NSView {
    init(name: String, color: NSColor, production: Bool, readOnly: Bool) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let capsule = NSView()
        capsule.wantsLayer = true
        capsule.translatesAutoresizingMaskIntoConstraints = false
        let colors = connectionPillColors(color)
        capsule.layer?.cornerRadius = 6
        capsule.layer?.backgroundColor = colors.fill.cgColor

        let icon = NSImageView(image: NSImage(systemSymbolName: "server.rack", accessibilityDescription: nil) ?? NSImage())
        icon.symbolConfiguration = .init(pointSize: 10, weight: .semibold)
        icon.contentTintColor = colors.text
        let label = NSTextField(labelWithString: name)
        label.font = .systemFont(ofSize: 11.5, weight: .bold)
        label.textColor = colors.text
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        label.widthAnchor.constraint(lessThanOrEqualToConstant: 170).isActive = true
        var views: [NSView] = [icon, label]
        if production, !nameMentionsProduction(name) { views.append(ProdBadge(onColor: true)) }
        if readOnly {
            let lock = NSImageView(image: NSImage(systemSymbolName: "lock.fill", accessibilityDescription: String(localized: "lecture seule")) ?? NSImage())
            lock.symbolConfiguration = .init(pointSize: 9, weight: .semibold)
            lock.contentTintColor = colors.text.withAlphaComponent(0.85)
            lock.toolTip = String(localized: "lecture seule")
            views.append(lock)
        }
        let content = NSStackView(views: views)
        content.orientation = .horizontal
        content.alignment = .centerY
        content.spacing = 5
        content.edgeInsets = NSEdgeInsets(top: 0, left: 8, bottom: 0, right: 8)
        content.translatesAutoresizingMaskIntoConstraints = false
        capsule.addSubview(content)
        addSubview(capsule)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: TabStrip.tabHeight),
            capsule.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            capsule.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            capsule.centerYAnchor.constraint(equalTo: centerYAnchor, constant: -1),
            capsule.heightAnchor.constraint(equalToConstant: 22),
            content.leadingAnchor.constraint(equalTo: capsule.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: capsule.trailingAnchor),
            content.centerYAnchor.constraint(equalTo: capsule.centerYAnchor),
        ])
        setContentHuggingPriority(.required, for: .horizontal)
        setAccessibilityElement(true)
        var spoken = [name]
        if production { spoken.append(String(localized: "production")) }
        if readOnly { spoken.append(String(localized: "lecture seule")) }
        setAccessibilityLabel(spoken.joined(separator: ", "))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

/// A tab: icon and collection on the first line, database on the second. The selected one is raised in
/// the window color with the connection's color across its top; the others light up on hover.
private final class TabItemView: NSView {
    var onSelect: () -> Void = {}
    var onClose: () -> Void = {}

    private let color: NSColor
    private let selected: Bool
    private let closable: Bool
    private let close: HoverButton
    private var hovering = false {
        didSet {
            needsDisplay = true
            close.isHidden = !closable || !(hovering || selected)
        }
    }

    init(item: TabStrip.Item, color: NSColor, selected: Bool, closable: Bool) {
        self.color = color
        self.selected = selected
        self.closable = closable
        var closeAction: () -> Void = {}
        close = HoverButton(symbol: "xmark", label: String(localized: "Fermer l’onglet \(item.title)"), size: 16, pointSize: 8) {
            closeAction()
        }
        super.init(frame: .zero)
        closeAction = { [weak self] in self?.onClose() }
        translatesAutoresizingMaskIntoConstraints = false
        toolTip = item.isPreview
            ? item.tooltip + "\n" + String(localized: "Aperçu : un clic sur une autre collection le remplace. Double-cliquez la collection dans la barre latérale pour le garder.")
            : item.tooltip

        let icon = NSImageView(image: NSImage(
            systemSymbolName: item.isCollection ? "tablecells" : "text.magnifyingglass", accessibilityDescription: nil
        ) ?? NSImage())
        icon.symbolConfiguration = .init(pointSize: 11, weight: .medium)
        icon.contentTintColor = color
        icon.setContentHuggingPriority(.required, for: .horizontal)
        let title = NSTextField(labelWithString: item.title)
        let font = NSFont.systemFont(ofSize: 12, weight: selected ? .semibold : .medium)
        title.font = item.isPreview ? NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask) : font
        title.textColor = selected ? .labelColor : .secondaryLabelColor
        title.lineBreakMode = .byTruncatingTail
        // Below the tab's own width (750) but above the stacks' hugging, so the text only truncates at the cap.
        title.setContentCompressionResistancePriority(NSLayoutConstraint.Priority(740), for: .horizontal)
        let subtitle = NSTextField(labelWithString: item.subtitle)
        subtitle.font = .systemFont(ofSize: 10, weight: .regular)
        subtitle.textColor = .tertiaryLabelColor
        subtitle.lineBreakMode = .byTruncatingTail
        subtitle.setContentCompressionResistancePriority(NSLayoutConstraint.Priority(739), for: .horizontal)
        let firstLine = NSStackView(views: [icon, title])
        firstLine.orientation = .horizontal
        firstLine.alignment = .centerY
        firstLine.spacing = 5
        let lines = NSStackView(views: item.subtitle.isEmpty ? [firstLine] : [firstLine, subtitle])
        lines.orientation = .vertical
        lines.alignment = .leading
        lines.spacing = 0
        lines.translatesAutoresizingMaskIntoConstraints = false
        close.isHidden = !closable || !selected
        addSubview(lines)
        addSubview(close)
        if !item.subtitle.isEmpty {
            subtitle.leadingAnchor.constraint(equalTo: title.leadingAnchor).isActive = true
        }
        // The text sets the width (it only truncates past the 230 cap): its compression (740) beats this pull.
        let fit = lines.trailingAnchor.constraint(equalTo: close.leadingAnchor, constant: -4)
        fit.priority = NSLayoutConstraint.Priority(700)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: TabStrip.tabHeight),
            widthAnchor.constraint(greaterThanOrEqualToConstant: 120),
            widthAnchor.constraint(lessThanOrEqualToConstant: 230),
            fit,
            lines.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            lines.centerYAnchor.constraint(equalTo: centerYAnchor, constant: 1),
            lines.trailingAnchor.constraint(lessThanOrEqualTo: close.leadingAnchor, constant: -4),
            close.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            close.centerYAnchor.constraint(equalTo: centerYAnchor, constant: 1),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.radioButton)
        setAccessibilityLabel(
            item.isPreview ? String(localized: "\(item.title), \(item.subtitle), aperçu") : "\(item.title), \(item.subtitle)"
        )
        setAccessibilityValue(selected)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self))
    }

    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }

    override func mouseDown(with event: NSEvent) {
        if !selected { onSelect() }
    }

    override func otherMouseUp(with event: NSEvent) {
        if event.buttonNumber == 2, closable { onClose() }
    }

    override func accessibilityPerformPress() -> Bool {
        onSelect()
        return true
    }

    override func draw(_ dirtyRect: NSRect) {
        let rect = bounds.insetBy(dx: 1, dy: 0)
        if selected {
            let shape = NSBezierPath()
            let r: CGFloat = 7
            shape.move(to: NSPoint(x: rect.minX, y: rect.minY))
            shape.line(to: NSPoint(x: rect.minX, y: rect.maxY - r - 2))
            shape.appendArc(withCenter: NSPoint(x: rect.minX + r, y: rect.maxY - r - 2), radius: r, startAngle: 180, endAngle: 90, clockwise: true)
            shape.line(to: NSPoint(x: rect.maxX - r, y: rect.maxY - 2))
            shape.appendArc(withCenter: NSPoint(x: rect.maxX - r, y: rect.maxY - r - 2), radius: r, startAngle: 90, endAngle: 0, clockwise: true)
            shape.line(to: NSPoint(x: rect.maxX, y: rect.minY))
            shape.close()
            NSGraphicsContext.saveGraphicsState()
            let shadow = NSShadow()
            shadow.shadowColor = NSColor.black.withAlphaComponent(0.18)
            shadow.shadowBlurRadius = 3
            shadow.shadowOffset = NSSize(width: 0, height: 0)
            shadow.set()
            NSColor.windowBackgroundColor.setFill()
            shape.fill()
            NSGraphicsContext.restoreGraphicsState()
            NSGraphicsContext.saveGraphicsState()
            shape.addClip()
            color.setFill()
            NSRect(x: rect.minX, y: rect.maxY - 5, width: rect.width, height: 3).fill()
            NSGraphicsContext.restoreGraphicsState()
        } else if hovering {
            color.withAlphaComponent(0.16).setFill()
            NSBezierPath(roundedRect: rect.insetBy(dx: 1, dy: 6).offsetBy(dx: 0, dy: 1), xRadius: 6, yRadius: 6).fill()
        } else {
            NSColor.separatorColor.setFill()
            NSRect(x: bounds.maxX - 1, y: 12, width: 1, height: bounds.height - 22).fill()
        }
    }
}

/// A borderless symbol button with a hover background, for the + and the tab close buttons.
private final class HoverButton: NSView {
    private let action: () -> Void
    private let image = NSImageView()
    private var hovering = false { didSet { needsDisplay = true } }

    init(symbol: String, label: String, size: CGFloat, pointSize: CGFloat = 12, action: @escaping () -> Void) {
        self.action = action
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        image.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
        image.symbolConfiguration = .init(pointSize: pointSize, weight: .bold)
        image.contentTintColor = .secondaryLabelColor
        image.translatesAutoresizingMaskIntoConstraints = false
        addSubview(image)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: size),
            heightAnchor.constraint(equalToConstant: size),
            image.centerXAnchor.constraint(equalTo: centerXAnchor),
            image.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        toolTip = label
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(label)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self))
    }

    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { action() }
    }

    override func accessibilityPerformPress() -> Bool {
        action()
        return true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard hovering else { return }
        NSColor.labelColor.withAlphaComponent(0.1).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: bounds.width / 2, yRadius: bounds.height / 2).fill()
    }
}

/// Under the tabs, where the current tab points: connection › database › collection, in the connection's color.
final class LocationBar: NSView {
    private let row = NSStackView()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 6
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            row.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -12),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func show(connection: Favorite?, database: String?, collection: String?) {
        row.arrangedSubviews.forEach {
            row.removeArrangedSubview($0)
            $0.removeFromSuperview()
        }
        guard let connection else {
            row.addArrangedSubview(text(String(localized: "Aucune connexion"), color: .secondaryLabelColor, weight: .regular))
            return
        }
        let color = connectionTextColor(connection.color)
        row.addArrangedSubview(symbol("server.rack", color: color))
        row.addArrangedSubview(text(connection.name, color: color, weight: .semibold))
        if let database {
            row.addArrangedSubview(symbol("chevron.right", color: .tertiaryLabelColor, size: 9))
            row.addArrangedSubview(symbol("cylinder", color: .secondaryLabelColor))
            row.addArrangedSubview(text(database, color: .labelColor, weight: .regular))
        }
        if let collection {
            row.addArrangedSubview(symbol("chevron.right", color: .tertiaryLabelColor, size: 9))
            row.addArrangedSubview(symbol("tablecells", color: .secondaryLabelColor))
            row.addArrangedSubview(text(collection, color: .labelColor, weight: .semibold))
        }
        if connection.production, !nameMentionsProduction(connection.name) { row.addArrangedSubview(ProdBadge()) }
        if connection.readOnly { row.addArrangedSubview(tag(String(localized: "lecture seule").uppercased(), color: .secondaryLabelColor)) }
    }

    private func symbol(_ name: String, color: NSColor, size: CGFloat = 11) -> NSView {
        let view = NSImageView(image: NSImage(systemSymbolName: name, accessibilityDescription: nil) ?? NSImage())
        view.symbolConfiguration = .init(pointSize: size, weight: .medium)
        view.contentTintColor = color
        view.setContentHuggingPriority(.required, for: .horizontal)
        return view
    }

    private func text(_ string: String, color: NSColor, weight: NSFont.Weight) -> NSView {
        let label = NSTextField(labelWithString: string)
        label.font = .systemFont(ofSize: 12, weight: weight)
        label.textColor = color
        label.lineBreakMode = .byTruncatingMiddle
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return label
    }

    private func tag(_ string: String, color: NSColor) -> NSView {
        let label = NSTextField(labelWithString: string)
        label.font = .systemFont(ofSize: 9, weight: .bold)
        label.textColor = color
        label.translatesAutoresizingMaskIntoConstraints = false
        let box = NSView()
        box.wantsLayer = true
        box.layer?.cornerRadius = 4
        box.layer?.borderWidth = 1
        box.layer?.borderColor = color.withAlphaComponent(0.6).cgColor
        box.layer?.backgroundColor = color.withAlphaComponent(0.08).cgColor
        box.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 5),
            label.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -5),
            label.centerYAnchor.constraint(equalTo: box.centerYAnchor),
            box.heightAnchor.constraint(equalToConstant: 16),
        ])
        return box
    }
}
