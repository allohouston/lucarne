import AppKit

/// Confirms a paste of documents: where they go (connection in its own color, database, collection), what to
/// do with the `_id`s already there, and, in production, the database's name typed out.
final class PasteSheet: NSWindowController, NSTextFieldDelegate {
    private let database: String
    private let production: Bool
    private let pasteButton = NSButton(title: String(localized: "Coller"), target: nil, action: nil)
    private let skipRadio = NSButton(radioButtonWithTitle: String(localized: "Ignorer les existants (ils restent tels quels)"), target: nil, action: nil)
    private let replaceRadio = NSButton(radioButtonWithTitle: String(localized: "Remplacer les existants (enregistrés d’abord dans le journal)"), target: nil, action: nil)
    private let confirmField = NSTextField()
    private var done: ((String?) -> Void)?

    init(count: Int, existing: Int, favorite: Favorite, database: String, collection: String) {
        self.database = database
        production = favorite.production
        let window = ReturnSheetWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 200), styleMask: [.titled], backing: .buffered, defer: true)
        super.init(window: window)
        build(count: count, existing: existing, favorite: favorite, collection: collection)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// `done` gets the paste mode ("skip" or "replace"), or nil when the user cancels.
    func present(on parent: NSWindow, done: @escaping (String?) -> Void) {
        self.done = done
        guard let window, let content = window.contentView else { return }
        content.layoutSubtreeIfNeeded()
        window.setContentSize(content.fittingSize)
        parent.beginSheet(window)
    }

    private func build(count: Int, existing: Int, favorite: Favorite, collection: String) {
        guard let window else { return }
        let accent = favoriteColor(favorite.color)

        // A band of the connection's color across the top, as under its tabs.
        let band = NSView()
        band.wantsLayer = true
        band.layer?.backgroundColor = (accent ?? .clear).cgColor
        band.isHidden = accent == nil
        band.translatesAutoresizingMaskIntoConstraints = false

        let icon = NSImageView(image: NSImage(systemSymbolName: "doc.on.clipboard", accessibilityDescription: nil) ?? NSImage())
        icon.symbolConfiguration = .init(pointSize: 26, weight: .regular)
        icon.contentTintColor = accent ?? .secondaryLabelColor
        icon.setContentHuggingPriority(.required, for: .horizontal)
        let documents = countText(count, one: String(localized: "document"), many: String(localized: "documents"))
        let title = NSTextField(labelWithString: String(localized: "Coller \(documents)"))
        title.font = .systemFont(ofSize: 15, weight: .semibold)
        let subtitle = NSTextField(labelWithString: String(localized: "Depuis le presse-papiers, dans :"))
        subtitle.font = .systemFont(ofSize: 12)
        subtitle.textColor = .secondaryLabelColor
        let titles = NSStackView(views: [title, subtitle])
        titles.orientation = .vertical
        titles.alignment = .leading
        titles.spacing = 2
        let header = NSStackView(views: [icon, titles])
        header.alignment = .centerY
        header.spacing = 12

        var rows: [NSView] = [header, destination(favorite, collection: collection)]

        if existing > 0 {
            let already = countText(existing, one: String(localized: "document a"), many: String(localized: "documents ont"))
            let warning = label(String(localized: "\(already) un _id déjà présent dans la collection."), symbol: "exclamationmark.triangle.fill", tint: .systemOrange)
            skipRadio.target = self
            skipRadio.action = #selector(modeChanged(_:))
            replaceRadio.target = self
            replaceRadio.action = #selector(modeChanged(_:))
            skipRadio.state = .on
            let choices = NSStackView(views: [skipRadio, replaceRadio])
            choices.orientation = .vertical
            choices.alignment = .leading
            choices.spacing = 4
            choices.edgeInsets = NSEdgeInsets(top: 0, left: 20, bottom: 0, right: 0)
            let box = NSStackView(views: [warning, choices])
            box.orientation = .vertical
            box.alignment = .leading
            box.spacing = 6
            rows.append(box)
        }

        if production {
            let prompt = label(
                String(localized: "Production : tapez « \(database) » pour confirmer."),
                symbol: "exclamationmark.shield.fill", tint: .systemRed
            )
            confirmField.placeholderString = database
            confirmField.delegate = self
            confirmField.setAccessibilityLabel(String(localized: "Nom de la base de données"))
            confirmField.translatesAutoresizingMaskIntoConstraints = false
            let box = NSStackView(views: [prompt, confirmField])
            box.orientation = .vertical
            box.alignment = .leading
            box.spacing = 6
            rows.append(box)
            confirmField.widthAnchor.constraint(equalTo: box.widthAnchor).isActive = true
            box.setContentHuggingPriority(.defaultLow, for: .horizontal)
        }

        let cancel = NSButton(title: String(localized: "Annuler"), target: self, action: #selector(cancel(_:)))
        cancel.keyEquivalent = "\u{1b}"
        pasteButton.target = self
        pasteButton.action = #selector(paste(_:))
        pasteButton.keyEquivalent = "\r"
        pasteButton.isEnabled = !production
        // Return pastes and Escape cancels, from any field: AppKit drops the key equivalent of a sheet's button.
        (window as? ReturnSheetWindow)?.returnButton = pasteButton
        (window as? ReturnSheetWindow)?.cancelButton = cancel
        let buttons = NSStackView(views: [NSView(), cancel, pasteButton])
        buttons.spacing = 8
        rows.append(buttons)

        let stack = NSStackView(views: rows)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 16
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 18, right: 20)
        stack.translatesAutoresizingMaskIntoConstraints = false
        for row in rows where row !== header {
            row.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -40).isActive = true
        }

        let content = NSView()
        content.addSubview(band)
        content.addSubview(stack)
        window.contentView = content
        NSLayoutConstraint.activate([
            band.topAnchor.constraint(equalTo: content.topAnchor),
            band.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            band.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            band.heightAnchor.constraint(equalToConstant: 5),
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            content.widthAnchor.constraint(equalToConstant: 480),
        ])
        window.initialFirstResponder = production ? confirmField : pasteButton
    }

    private func destination(_ favorite: Favorite, collection: String) -> NSView {
        connectionPathView(favorite, database: database, collection: collection, title: String(localized: "Destination"))
    }

    private func label(_ string: String, symbol: String, tint: NSColor) -> NSView {
        let field = NSTextField(wrappingLabelWithString: string)
        field.font = .systemFont(ofSize: 12)
        let row = NSStackView(views: [symbolView(symbol, tint: tint, size: 12), field])
        row.alignment = .firstBaseline
        row.spacing = 6
        return row
    }

    private func symbolView(_ name: String, tint: NSColor, size: CGFloat) -> NSImageView {
        let view = NSImageView(image: NSImage(systemSymbolName: name, accessibilityDescription: nil) ?? NSImage())
        view.symbolConfiguration = .init(pointSize: size, weight: .semibold)
        view.contentTintColor = tint
        view.setContentHuggingPriority(.required, for: .horizontal)
        return view
    }



    @objc private func modeChanged(_ sender: NSButton) {
        skipRadio.state = sender === skipRadio ? .on : .off
        replaceRadio.state = sender === replaceRadio ? .on : .off
    }

    func controlTextDidChange(_ obj: Notification) {
        pasteButton.isEnabled = confirmField.stringValue == database
    }

    @objc private func paste(_ sender: Any?) {
        guard !production || confirmField.stringValue == database else { return }
        finish(replaceRadio.state == .on ? "replace" : "skip")
    }

    @objc private func cancel(_ sender: Any?) {
        finish(nil)
    }

    private func finish(_ mode: String?) {
        guard let window else { return }
        window.sheetParent?.endSheet(window)
        let done = self.done
        self.done = nil
        done?(mode)
    }
}

/// Connection › database › collection; the connection in a pill of its color (with PROD), or plain when it has none.
/// `title` names the row for VoiceOver (« Destination », « Source »…).
func connectionPathView(_ favorite: Favorite, database: String, collection: String, title: String) -> NSView {
    func symbolView(_ name: String, tint: NSColor, size: CGFloat) -> NSImageView {
        let view = NSImageView(image: NSImage(systemSymbolName: name, accessibilityDescription: nil) ?? NSImage())
        view.symbolConfiguration = .init(pointSize: size, weight: .semibold)
        view.contentTintColor = tint
        view.setContentHuggingPriority(.required, for: .horizontal)
        return view
    }
    func text(_ string: String, color: NSColor, weight: NSFont.Weight) -> NSTextField {
        let field = NSTextField(labelWithString: string)
        field.font = .systemFont(ofSize: 12, weight: weight)
        field.textColor = color
        field.lineBreakMode = .byTruncatingMiddle
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return field
    }
    func badge(_ string: String, text color: NSColor, back: NSColor) -> NSView {
        let field = NSTextField(labelWithString: string)
        field.font = .systemFont(ofSize: 9, weight: .heavy)
        field.textColor = color
        let box = NSStackView(views: [field])
        box.edgeInsets = NSEdgeInsets(top: 1, left: 4, bottom: 1, right: 4)
        box.wantsLayer = true
        box.layer?.backgroundColor = back.cgColor
        box.layer?.cornerRadius = 3
        return box
    }
    var views: [NSView] = []
    if let color = favoriteColor(favorite.color) {
        let pill = NSStackView(views: [symbolView("server.rack", tint: .white, size: 10), text(favorite.name, color: .white, weight: .bold)])
        if favorite.production { pill.addArrangedSubview(badge("PROD", text: .systemRed, back: .white)) }
        pill.spacing = 5
        pill.edgeInsets = NSEdgeInsets(top: 3, left: 8, bottom: 3, right: 8)
        pill.wantsLayer = true
        pill.layer?.backgroundColor = color.cgColor
        pill.layer?.cornerRadius = 6
        views.append(pill)
    } else {
        views.append(symbolView("server.rack", tint: .secondaryLabelColor, size: 11))
        views.append(text(favorite.name, color: .labelColor, weight: .semibold))
        if favorite.production { views.append(badge("PROD", text: .white, back: .systemRed)) }
    }
    views.append(symbolView("chevron.right", tint: .tertiaryLabelColor, size: 9))
    views.append(symbolView("cylinder", tint: .secondaryLabelColor, size: 11))
    views.append(text(database, color: .labelColor, weight: .regular))
    views.append(symbolView("chevron.right", tint: .tertiaryLabelColor, size: 9))
    views.append(symbolView("tablecells", tint: .secondaryLabelColor, size: 11))
    views.append(text(collection, color: .labelColor, weight: .semibold))
    let row = NSStackView(views: views)
    row.alignment = .centerY
    row.spacing = 6
    row.edgeInsets = NSEdgeInsets(top: 8, left: 10, bottom: 8, right: 10)
    row.wantsLayer = true
    row.layer?.backgroundColor = NSColor.quaternaryLabelColor.withAlphaComponent(0.08).cgColor
    row.layer?.cornerRadius = 8
    row.layer?.borderWidth = 1
    row.layer?.borderColor = NSColor.separatorColor.cgColor
    row.setAccessibilityElement(true)
    row.setAccessibilityLabel("\(title) : \(favorite.name), \(database), \(collection)")
    return row
}
