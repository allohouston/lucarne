import AppKit

/// Shown in place of the results while no connection is open: open a favorite, create one, or import some.
final class WelcomeView: NSView {
    var onOpen: () -> Void = {}
    var onCreate: () -> Void = {}
    var onImport: () -> Void = {}

    private let subtitle = NSTextField(wrappingLabelWithString: "")
    private let openButton = NSButton(title: String(localized: "Ouvrir une connexion…"), target: nil, action: nil)
    private let createButton = NSButton(title: String(localized: "Nouvelle connexion…"), target: nil, action: nil)
    private let importButton = NSButton(title: String(localized: "Importer des connexions…"), target: nil, action: nil)

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        let icon = NSImageView(image: NSApp.applicationIconImage ?? NSImage())
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.widthAnchor.constraint(equalToConstant: 88).isActive = true
        icon.heightAnchor.constraint(equalToConstant: 88).isActive = true
        icon.setAccessibilityElement(false)
        let title = NSTextField(labelWithString: String(localized: "Bienvenue dans \(About.name)"))
        title.font = .systemFont(ofSize: 22, weight: .semibold)
        subtitle.font = .systemFont(ofSize: 13)
        subtitle.textColor = .secondaryLabelColor
        subtitle.alignment = .center
        subtitle.widthAnchor.constraint(lessThanOrEqualToConstant: 380).isActive = true
        for (button, action) in [
            (openButton, #selector(open(_:))), (createButton, #selector(create(_:))), (importButton, #selector(importConnections(_:))),
        ] {
            button.target = self
            button.action = action
            button.bezelStyle = .rounded
            button.controlSize = .large
            button.widthAnchor.constraint(equalToConstant: 260).isActive = true
        }
        let stack = NSStackView(views: [icon, title, subtitle, openButton, createButton, importButton])
        stack.orientation = .vertical
        stack.spacing = 10
        stack.setCustomSpacing(18, after: subtitle)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor, constant: -20),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -16),
        ])
        update(hasFavorites: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func updateLayer() {
        layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
    }

    /// The first button is the likeliest next step: open a saved favorite, else create one.
    func update(hasFavorites: Bool) {
        subtitle.stringValue = hasFavorites
            ? String(localized: "Ouvrez une connexion enregistrée, ou créez-en une nouvelle.")
            : String(localized: "Créez une première connexion (MongoDB local proposé par défaut), ou importez vos connexions existantes.")
        openButton.isHidden = !hasFavorites
        openButton.keyEquivalent = hasFavorites ? "\r" : ""
        createButton.keyEquivalent = hasFavorites ? "" : "\r"
    }

    @objc private func open(_ sender: Any?) { onOpen() }
    @objc private func create(_ sender: Any?) { onCreate() }
    @objc private func importConnections(_ sender: Any?) { onImport() }
}
