import AppKit

final class WelcomeView: NSView {
    var onOpen: () -> Void = {}
    var onCreate: () -> Void = {}
    var onImport: () -> Void = {}
    /// A recent connection was clicked: connect to that favorite.
    var onConnect: (String) -> Void = { _ in }

    private let icon = NSImageView(image: NSApp.applicationIconImage ?? NSImage())
    private let tagline = NSTextField(wrappingLabelWithString: "")
    private let subtitle = NSTextField(wrappingLabelWithString: "")
    private let recentCard = WelcomeCard()
    private let recentList = NSStackView()
    private let buttons = NSStackView()
    private let openButton = NSButton(title: String(localized: "Ouvrir une connexion…"), target: nil, action: nil)
    private let createButton = NSButton(title: String(localized: "Nouvelle connexion…"), target: nil, action: nil)
    private let importButton = NSButton(title: String(localized: "Importer des connexions…"), target: nil, action: nil)
    private var iconSize: [NSLayoutConstraint] = []

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        icon.imageScaling = .scaleProportionallyUpOrDown
        iconSize = [icon.widthAnchor.constraint(equalToConstant: 112), icon.heightAnchor.constraint(equalToConstant: 112)]
        NSLayoutConstraint.activate(iconSize)
        icon.setAccessibilityElement(false)
        icon.shadow = {
            let shadow = NSShadow()
            shadow.shadowColor = NSColor.black.withAlphaComponent(0.25)
            shadow.shadowBlurRadius = 14
            shadow.shadowOffset = NSSize(width: 0, height: -6)
            return shadow
        }()

        let title = NSTextField(labelWithString: About.name)
        title.font = Self.rounded(40, .bold)
        title.textColor = .labelColor
        tagline.stringValue = String(localized: "Une fenêtre claire sur vos bases MongoDB.")
        tagline.font = Self.rounded(17, .medium)
        tagline.textColor = .secondaryLabelColor
        tagline.alignment = .center
        subtitle.font = .systemFont(ofSize: 13)
        subtitle.textColor = .secondaryLabelColor
        subtitle.alignment = .center
        subtitle.widthAnchor.constraint(lessThanOrEqualToConstant: 420).isActive = true

        let chips = NSStackView(views: [
            Self.chip("line.3.horizontal.decrease.circle", String(localized: "Requêtes sans JSON")),
            Self.chip("lock.shield", String(localized: "Tunnels SSH")),
            Self.chip("arrow.uturn.backward.circle", String(localized: "Écritures annulables")),
            Self.chip("square.and.arrow.up.on.square", String(localized: "Import et export")),
        ])
        chips.spacing = 8

        let recentTitle = NSTextField(labelWithString: String(localized: "Reprendre là où vous en étiez"))
        recentTitle.font = .systemFont(ofSize: 12, weight: .semibold)
        recentTitle.textColor = .secondaryLabelColor
        recentList.orientation = .vertical
        recentList.alignment = .leading
        recentList.spacing = 2
        recentList.setAccessibilityLabel(String(localized: "Connexions récentes"))
        let recent = NSStackView(views: [recentTitle, recentList])
        recent.orientation = .vertical
        recent.alignment = .leading
        recent.spacing = 8
        recent.edgeInsets = NSEdgeInsets(top: 14, left: 12, bottom: 12, right: 12)
        recent.translatesAutoresizingMaskIntoConstraints = false
        recentCard.addSubview(recent)
        NSLayoutConstraint.activate([
            recent.topAnchor.constraint(equalTo: recentCard.topAnchor),
            recent.bottomAnchor.constraint(equalTo: recentCard.bottomAnchor),
            recent.leadingAnchor.constraint(equalTo: recentCard.leadingAnchor),
            recent.trailingAnchor.constraint(equalTo: recentCard.trailingAnchor),
            recentList.widthAnchor.constraint(equalToConstant: 460),
        ])

        for (button, action) in [
            (openButton, #selector(open(_:))), (createButton, #selector(create(_:))), (importButton, #selector(importConnections(_:))),
        ] {
            button.target = self
            button.action = action
            button.bezelStyle = .rounded
            button.controlSize = .large
        }
        buttons.setViews([openButton, createButton, importButton], in: .center)
        buttons.spacing = 10

        let stack = NSStackView(views: [icon, title, tagline, chips, subtitle, recentCard, buttons])
        stack.orientation = .vertical
        stack.spacing = 10
        stack.setCustomSpacing(14, after: icon)
        stack.setCustomSpacing(4, after: title)
        stack.setCustomSpacing(18, after: tagline)
        stack.setCustomSpacing(24, after: chips)
        stack.setCustomSpacing(22, after: subtitle)
        stack.setCustomSpacing(22, after: recentCard)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor, constant: -10),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -16),
            stack.topAnchor.constraint(greaterThanOrEqualTo: topAnchor, constant: 16),
        ])
        update(hasFavorites: false, recent: [])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    static func rounded(_ size: CGFloat, _ weight: NSFont.Weight) -> NSFont {
        let base = NSFont.systemFont(ofSize: size, weight: weight)
        guard let descriptor = base.fontDescriptor.withDesign(.rounded) else { return base }
        return NSFont(descriptor: descriptor, size: size) ?? base
    }

    /// A small pill: a symbol in the lit window's amber, and a few words.
    private static func chip(_ symbol: String, _ text: String) -> NSView {
        let image = NSImageView(image: NSImage(systemSymbolName: symbol, accessibilityDescription: nil) ?? NSImage())
        image.symbolConfiguration = .init(pointSize: 11, weight: .semibold)
        image.contentTintColor = NSColor(srgbRed: 0.95, green: 0.6, blue: 0.22, alpha: 1)
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 11.5, weight: .medium)
        label.textColor = .secondaryLabelColor
        let pill = WelcomeCard(radius: 11)
        let row = NSStackView(views: [image, label])
        row.spacing = 5
        row.edgeInsets = NSEdgeInsets(top: 4, left: 9, bottom: 4, right: 10)
        row.translatesAutoresizingMaskIntoConstraints = false
        pill.addSubview(row)
        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: pill.topAnchor),
            row.bottomAnchor.constraint(equalTo: pill.bottomAnchor),
            row.leadingAnchor.constraint(equalTo: pill.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: pill.trailingAnchor),
        ])
        return pill
    }

    private var isDark: Bool { effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    /// Light: warm paper. Dark: the icon's night sky. Both with a few stars and the lit window's glow behind the icon.
    override func draw(_ dirtyRect: NSRect) {
        let dark = isDark
        func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> NSColor {
            NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
        }
        let colors = dark ? [color(0x16213F), color(0x14374A), color(0x0F3F3A)] : [color(0xFCF9F3), color(0xF6EFE3), color(0xF0E6D4)]
        NSGradient(colors: colors)?.draw(in: bounds, angle: -90)
        if let iconFrame = icon.superview.map({ convert(icon.frame, from: $0) }) {
            let center = NSPoint(x: iconFrame.midX, y: iconFrame.midY)
            NSGradient(colors: [color(0xFFC25C, dark ? 0.22 : 0.28), color(0xFFC25C, 0)])?
                .draw(fromCenter: center, radius: 0, toCenter: center, radius: 220, options: [])
        }
        // Stars placed by fractions of the view, so they stay put when it resizes.
        let stars: [(CGFloat, CGFloat, CGFloat)] = [
            (0.08, 0.86, 1.6), (0.17, 0.62, 1.1), (0.26, 0.92, 1.3), (0.78, 0.88, 1.7), (0.88, 0.7, 1.2),
            (0.93, 0.92, 1.0), (0.12, 0.28, 1.2), (0.85, 0.22, 1.4), (0.68, 0.08, 1.0), (0.32, 0.12, 1.1),
        ]
        (dark ? NSColor.white.withAlphaComponent(0.55) : color(0xE0A84A, 0.45)).setFill()
        for (x, y, r) in stars {
            NSBezierPath(ovalIn: NSRect(x: bounds.width * x - r, y: bounds.height * y - r, width: r * 2, height: r * 2)).fill()
        }
    }

    override func layout() {
        super.layout()
        needsDisplay = true
    }

    /// With recent connections, the page shows them in a card; without, it says how to start.
    func update(hasFavorites: Bool, recent: [Favorite]) {
        subtitle.stringValue = hasFavorites
            ? String(localized: "Ouvrez une connexion enregistrée, ou créez-en une nouvelle.")
            : String(localized: "Créez une première connexion (MongoDB local proposé par défaut), ou importez vos connexions Studio 3T et Compass.")
        openButton.isHidden = !hasFavorites
        // The main action is the blue button: open when there are favorites, create otherwise.
        openButton.keyEquivalent = hasFavorites ? "\r" : ""
        createButton.keyEquivalent = hasFavorites ? "" : "\r"

        let compact = !recent.isEmpty
        subtitle.isHidden = compact
        recentCard.isHidden = !compact
        for constraint in iconSize { constraint.constant = compact ? 96 : 112 }
        buttons.orientation = compact ? .horizontal : .vertical
        for button in [openButton, createButton, importButton] {
            button.controlSize = compact ? .regular : .large
        }

        for row in recentList.arrangedSubviews {
            recentList.removeArrangedSubview(row)
            row.removeFromSuperview()
        }
        for favorite in recent {
            let row = RecentConnectionRow(favorite: favorite)
            row.onClick = { [weak self] in self?.onConnect(favorite.id) }
            recentList.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: recentList.widthAnchor).isActive = true
        }
        needsDisplay = true
        // The rows just added take their place in the Tab order.
        window?.recalculateKeyViewLoop()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.recalculateKeyViewLoop()
    }

    @objc private func open(_ sender: Any?) { onOpen() }
    @objc private func create(_ sender: Any?) { onCreate() }
    @objc private func importConnections(_ sender: Any?) { onImport() }
}

/// A translucent rounded panel over the welcome background, readable in light and dark.
private final class WelcomeCard: NSView {
    private let radius: CGFloat

    init(radius: CGFloat = 12) {
        self.radius = radius
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: radius, yRadius: radius)
        (dark ? NSColor.white.withAlphaComponent(0.07) : NSColor.white.withAlphaComponent(0.72)).setFill()
        path.fill()
        (dark ? NSColor.white.withAlphaComponent(0.12) : NSColor.black.withAlphaComponent(0.08)).setStroke()
        path.lineWidth = 1
        path.stroke()
    }
}

/// One recent connection: its color, its name and where it points. A click connects, and so do Return and Space once
/// Tab has reached it; the arrows go to the row above or below.
private final class RecentConnectionRow: NSView {
    var onClick: () -> Void = {}
    private var hovered = false { didSet { needsDisplay = true } }
    private var pressed = false { didSet { needsDisplay = true } }
    private let name: String

    init(favorite: Favorite) {
        name = favorite.name
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let dot = NSView()
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 5
        dot.layer?.backgroundColor = (favoriteColor(favorite.color) ?? .tertiaryLabelColor).cgColor
        dot.widthAnchor.constraint(equalToConstant: 10).isActive = true
        dot.heightAnchor.constraint(equalToConstant: 10).isActive = true
        let title = NSTextField(labelWithString: favorite.name)
        title.font = .systemFont(ofSize: 13, weight: .medium)
        title.lineBreakMode = .byTruncatingTail
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let detail = NSTextField(labelWithString: Self.detail(of: favorite))
        detail.font = .systemFont(ofSize: 11)
        detail.textColor = .secondaryLabelColor
        detail.lineBreakMode = .byTruncatingMiddle
        detail.alignment = .right
        detail.setContentCompressionResistancePriority(.defaultLow - 1, for: .horizontal)
        detail.setContentHuggingPriority(.defaultLow, for: .horizontal)
        var views: [NSView] = [dot, title, detail]
        if favorite.production {
            let badge = NSTextField(labelWithString: String(localized: "PROD"))
            badge.font = .systemFont(ofSize: 9, weight: .heavy)
            badge.textColor = .white
            badge.drawsBackground = true
            badge.backgroundColor = .systemRed
            badge.wantsLayer = true
            badge.layer?.cornerRadius = 3
            badge.layer?.masksToBounds = true
            views.insert(badge, at: 2)
        }
        let stack = NSStackView(views: views)
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 32),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        toolTip = String(localized: "Se connecter à \(favorite.name)")
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        // VoiceOver: the name, then what the badges and the read-only mode say, then where it points.
        var spoken = [favorite.name]
        if favorite.production { spoken.append(String(localized: "production")) }
        if favorite.readOnly { spoken.append(String(localized: "lecture seule")) }
        setAccessibilityLabel(spoken.joined(separator: ", "))
        setAccessibilityValue(Self.detail(of: favorite))
        setAccessibilityHelp(String(localized: "Se connecter à \(favorite.name)"))
    }

    override var acceptsFirstResponder: Bool { true }
    override var canBecomeKeyView: Bool { true }
    override var focusRingMaskBounds: NSRect { bounds }

    override func drawFocusRingMask() {
        NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill()
    }

    /// Return on the focused row connects to it, before the window's default button (« Ouvrir une connexion… ») gets it.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self, event.keyCode == 36 || event.keyCode == 76,
              event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.numericPad, .function]).isEmpty
        else { return super.performKeyEquivalent(with: event) }
        onClick()
        return true
    }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 36, 76, 49: // Return, Enter, Space
            onClick()
        case 125, 126: // Down, Up
            guard let siblings = superview?.subviews.compactMap({ $0 as? RecentConnectionRow }),
                  let index = siblings.firstIndex(where: { $0 === self }) else { return }
            let next = index + (event.keyCode == 125 ? 1 : -1)
            if siblings.indices.contains(next) { window?.makeFirstResponder(siblings[next]) } else { NSSound.beep() }
        default:
            super.keyDown(with: event)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    static func detail(of favorite: Favorite) -> String { favoriteSummary(favorite) }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
    }

    override func draw(_ dirtyRect: NSRect) {
        guard hovered || pressed else { return }
        (pressed ? NSColor.tertiaryLabelColor : NSColor.quaternaryLabelColor).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill()
    }

    override func mouseEntered(with event: NSEvent) { hovered = true; NSCursor.pointingHand.set() }
    override func mouseExited(with event: NSEvent) { hovered = false; pressed = false; NSCursor.arrow.set() }
    override func mouseDown(with event: NSEvent) { pressed = true }

    override func mouseUp(with event: NSEvent) {
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        pressed = false
        if inside { onClick() }
    }

    override func accessibilityPerformPress() -> Bool {
        onClick()
        return true
    }
}

/// The host of the URI, without the credentials, and the SSH host when the connection goes through a tunnel.
func favoriteSummary(_ favorite: Favorite) -> String {
    // By hand: URLComponents rejects the host lists of replica sets (`h1:27017,h2:27017`).
    var rest = Substring(favorite.uri)
    if let scheme = rest.range(of: "://") { rest = rest[scheme.upperBound...] }
    rest = rest.prefix { $0 != "/" && $0 != "?" }
    if let at = rest.lastIndex(of: "@") { rest = rest[rest.index(after: at)...] }
    let host = String(rest)
    guard let ssh = favorite.ssh, !ssh.host.isEmpty else { return host }
    return String(localized: "\(host) via \(ssh.host)")
}
