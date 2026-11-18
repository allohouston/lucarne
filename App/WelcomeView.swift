import AppKit

final class WelcomeView: NSView {
    var onOpen: () -> Void = {}
    var onCreate: () -> Void = {}
    var onImport: () -> Void = {}
    /// A recent connection was clicked: connect to that favorite.
    var onConnect: (String) -> Void = { _ in }

    private let icon = NSImageView(image: NSApp.applicationIconImage ?? NSImage())
    private let subtitle = NSTextField(wrappingLabelWithString: "")
    private let recentTitle = NSTextField(labelWithString: String(localized: "Connexions récentes"))
    private let recentList = NSStackView()
    private let buttons = NSStackView()
    private let openButton = NSButton(title: String(localized: "Ouvrir une connexion…"), target: nil, action: nil)
    private let createButton = NSButton(title: String(localized: "Nouvelle connexion…"), target: nil, action: nil)
    private let importButton = NSButton(title: String(localized: "Importer des connexions…"), target: nil, action: nil)
    private var iconSize: [NSLayoutConstraint] = []
    private var buttonWidths: [NSLayoutConstraint] = []

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        icon.imageScaling = .scaleProportionallyUpOrDown
        iconSize = [icon.widthAnchor.constraint(equalToConstant: 88), icon.heightAnchor.constraint(equalToConstant: 88)]
        NSLayoutConstraint.activate(iconSize)
        icon.setAccessibilityElement(false)
        let title = NSTextField(labelWithString: String(localized: "Bienvenue dans \(About.name)"))
        title.font = .systemFont(ofSize: 22, weight: .semibold)
        subtitle.font = .systemFont(ofSize: 13)
        subtitle.textColor = .secondaryLabelColor
        subtitle.alignment = .center
        subtitle.widthAnchor.constraint(lessThanOrEqualToConstant: 380).isActive = true
        recentTitle.font = .systemFont(ofSize: 11, weight: .semibold)
        recentTitle.textColor = .secondaryLabelColor
        recentList.orientation = .vertical
        recentList.alignment = .leading
        recentList.spacing = 2
        recentList.setAccessibilityLabel(String(localized: "Connexions récentes"))
        let recent = NSStackView(views: [recentTitle, recentList])
        recent.orientation = .vertical
        recent.alignment = .leading
        recent.spacing = 6
        recent.edgeInsets = NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0)
        recentList.widthAnchor.constraint(equalToConstant: 420).isActive = true
        for (button, action) in [
            (openButton, #selector(open(_:))), (createButton, #selector(create(_:))), (importButton, #selector(importConnections(_:))),
        ] {
            button.target = self
            button.action = action
            button.bezelStyle = .rounded
            button.controlSize = .large
            buttonWidths.append(button.widthAnchor.constraint(equalToConstant: 260))
        }
        NSLayoutConstraint.activate(buttonWidths)
        buttons.setViews([openButton, createButton, importButton], in: .center)
        buttons.spacing = 10
        let stack = NSStackView(views: [icon, title, subtitle, recent, buttons])
        stack.orientation = .vertical
        stack.spacing = 10
        stack.setCustomSpacing(18, after: subtitle)
        stack.setCustomSpacing(18, after: recent)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor, constant: -20),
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

    override func updateLayer() {
        layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
    }

    /// With recent connections, the page shows them first and gets more compact: smaller icon, buttons on one row.
    func update(hasFavorites: Bool, recent: [Favorite]) {
        subtitle.stringValue = hasFavorites
            ? String(localized: "Ouvrez une connexion enregistrée, ou créez-en une nouvelle.")
            : String(localized: "Créez une première connexion (MongoDB local proposé par défaut), ou importez vos connexions existantes.")
        openButton.isHidden = !hasFavorites
        openButton.keyEquivalent = hasFavorites && recent.isEmpty ? "\r" : ""
        createButton.keyEquivalent = hasFavorites ? "" : "\r"

        let compact = !recent.isEmpty
        subtitle.isHidden = compact
        recentTitle.superview?.isHidden = !compact
        for constraint in iconSize { constraint.constant = compact ? 64 : 88 }
        for constraint in buttonWidths { constraint.isActive = !compact }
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
    }

    @objc private func open(_ sender: Any?) { onOpen() }
    @objc private func create(_ sender: Any?) { onCreate() }
    @objc private func importConnections(_ sender: Any?) { onImport() }
}

/// One recent connection: its color, its name and where it points. A click connects.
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
        dot.layer?.cornerRadius = 4
        dot.layer?.backgroundColor = (favoriteColor(favorite.color) ?? .tertiaryLabelColor).cgColor
        dot.widthAnchor.constraint(equalToConstant: 8).isActive = true
        dot.heightAnchor.constraint(equalToConstant: 8).isActive = true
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
            badge.font = .systemFont(ofSize: 9, weight: .bold)
            badge.textColor = .systemRed
            views.insert(badge, at: 2)
        }
        let stack = NSStackView(views: views)
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 30),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        toolTip = String(localized: "Se connecter à \(favorite.name)")
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(String(localized: "Se connecter à \(favorite.name)"))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// The host of the URI, without the credentials, and the SSH host when the connection goes through a tunnel.
    static func detail(of favorite: Favorite) -> String {
        // By hand: URLComponents rejects the host lists of replica sets (`h1:27017,h2:27017`).
        var rest = Substring(favorite.uri)
        if let scheme = rest.range(of: "://") { rest = rest[scheme.upperBound...] }
        rest = rest.prefix { $0 != "/" && $0 != "?" }
        if let at = rest.lastIndex(of: "@") { rest = rest[rest.index(after: at)...] }
        let host = String(rest)
        guard let ssh = favorite.ssh, !ssh.host.isEmpty else { return host }
        return String(localized: "\(host) via \(ssh.host)")
    }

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
