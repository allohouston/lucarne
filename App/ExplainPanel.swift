import AppKit
import Engine

/// An explain made readable: the index used or the full collection scan, the documents examined and returned,
/// the time. The raw JSON stays one click away.
final class ExplainPanelController: NSWindowController {
    private let rawScroll = NSTextView.scrollableTextView()
    private let rawButton = NSButton(title: String(localized: "Afficher le JSON brut"), target: nil, action: nil)
    private var rawHeight: NSLayoutConstraint?

    init(explain: [String: Any], namespace: String, filter: String) {
        let window = EscapeWindow(
            contentRect: NSRect(x: 0, y: 0, width: 620, height: 300),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = String(localized: "Explain · \(namespace)")
        window.minSize = NSSize(width: 480, height: 240)
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.onEscape = { [weak window] in
            window?.close()
            return true
        }

        let summary = ExplainSummary(explain: explain)
        let headline = NSTextField(wrappingLabelWithString: Self.headline(summary))
        headline.font = .systemFont(ofSize: 15, weight: .semibold)
        headline.textColor = .labelColor
        headline.maximumNumberOfLines = 2
        headline.setAccessibilityLabel(Self.headline(summary))
        headline.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        // The color is in the mark beside the title, not in its text: orange for a full scan, green for an index.
        var headViews: [NSView] = []
        let markSymbol: (name: String, tint: NSColor)? = summary.collectionScan
            ? ("exclamationmark.triangle.fill", .systemOrange)
            : (summary.indexes.isEmpty ? nil : ("checkmark.circle.fill", .systemGreen))
        if let (symbol, tint) = markSymbol.map({ ($0.name, $0.tint) }) {
            let mark = NSImageView(image: NSImage(systemSymbolName: symbol, accessibilityDescription: nil) ?? NSImage())
            mark.symbolConfiguration = .init(pointSize: 15, weight: .semibold)
            mark.contentTintColor = tint
            mark.setAccessibilityElement(false)
            mark.setContentHuggingPriority(.required, for: .horizontal)
            headViews.append(mark)
        }
        headViews.append(headline)
        let head = NSStackView(views: headViews)
        head.orientation = .horizontal
        head.alignment = .firstBaseline
        head.spacing = 8
        let advice = NSTextField(wrappingLabelWithString: Self.advice(summary))
        advice.font = .systemFont(ofSize: 12)
        advice.textColor = .secondaryLabelColor

        let filterLabel = NSTextField(labelWithString: filter)
        filterLabel.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        filterLabel.textColor = .secondaryLabelColor
        filterLabel.lineBreakMode = .byTruncatingTail
        filterLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let figures = NSGridView(views: [
            Self.row(String(localized: "Documents renvoyés"), summary.returned.map(Self.number) ?? "—"),
            Self.row(String(localized: "Documents examinés"), summary.docsExamined.map(Self.number) ?? "—", alert: Self.wasteful(summary)),
            Self.row(String(localized: "Clés d’index examinées"), summary.keysExamined.map(Self.number) ?? "—"),
            Self.row(String(localized: "Examinés par document renvoyé"), summary.examinedPerReturned.map { String(format: "%.1f", $0) } ?? "—"),
            Self.row(String(localized: "Temps d’exécution"), summary.milliseconds.map { String(localized: "\($0) ms") } ?? "—"),
            Self.row(String(localized: "Étapes"), summary.stages.isEmpty ? "—" : summary.stages.joined(separator: " ← ")),
            Self.row(String(localized: "Plans écartés"), String(summary.rejectedPlans)),
        ])
        figures.column(at: 0).xPlacement = .leading
        figures.column(at: 1).xPlacement = .leading
        figures.rowSpacing = 6
        figures.columnSpacing = 12

        rawButton.target = self
        rawButton.action = #selector(toggleRaw(_:))
        rawButton.bezelStyle = .rounded
        // No « Fermer »: the close box, Escape and ⌘W close the window.
        let buttons = NSStackView(views: [rawButton, NSView()])
        buttons.orientation = .horizontal

        let textView = rawScroll.documentView as? NSTextView
        textView?.isEditable = false
        textView?.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        textView?.string = prettyJSON(explain)
        rawScroll.borderType = .bezelBorder
        rawScroll.isHidden = true

        let content = NSStackView(views: [head, filterLabel, advice, figures, rawScroll, buttons])
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 10
        content.edgeInsets = NSEdgeInsets(top: 16, left: 16, bottom: 12, right: 16)
        content.translatesAutoresizingMaskIntoConstraints = false
        let contentView = NSView()
        window.contentView = contentView
        contentView.addSubview(content)
        let rawHeight = rawScroll.heightAnchor.constraint(equalToConstant: 0)
        self.rawHeight = rawHeight
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: contentView.topAnchor),
            content.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
            content.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            head.widthAnchor.constraint(equalTo: content.widthAnchor, constant: -32),
            advice.widthAnchor.constraint(equalTo: content.widthAnchor, constant: -32),
            filterLabel.widthAnchor.constraint(lessThanOrEqualTo: content.widthAnchor, constant: -32),
            rawScroll.widthAnchor.constraint(equalTo: content.widthAnchor, constant: -32),
            buttons.widthAnchor.constraint(equalTo: content.widthAnchor, constant: -32),
            rawHeight,
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    static func headline(_ summary: ExplainSummary) -> String {
        if summary.collectionScan {
            return String(localized: "COLLSCAN : parcours complet de la collection, sans index")
        }
        if !summary.indexes.isEmpty {
            let names = summary.indexes.joined(separator: ", ")
            return String(localized: "IXSCAN : index \(names)")
        }
        if summary.stages.contains("EOF") { return String(localized: "Collection inexistante : rien à lire") }
        return summary.stages.first.map { String(localized: "Plan : \($0)") } ?? String(localized: "Plan inconnu")
    }

    /// Worth a red figure: many documents read (over 1 000), and over 100 for each one returned.
    private static func wasteful(_ summary: ExplainSummary) -> Bool {
        guard let examined = summary.docsExamined, examined > 1000 else { return false }
        guard let ratio = summary.examinedPerReturned else { return summary.returned == 0 }
        return ratio > 100
    }

    /// The advice that goes with each case of `headline`.
    private static func advice(_ summary: ExplainSummary) -> String {
        if summary.collectionScan {
            return String(localized: "Chaque document de la collection est lu pour trouver ceux qui correspondent. Sur une grosse collection, un index sur les champs du filtre évite ce parcours.")
        }
        if !summary.indexes.isEmpty {
            if let ratio = summary.examinedPerReturned, ratio > 10 {
                let average = Int(ratio)
                return String(localized: "L’index ne filtre qu’en partie : le serveur examine en moyenne \(average) documents par document renvoyé. Un index qui couvre plus de champs du filtre serait plus sélectif.")
            }
            return String(localized: "Le filtre est servi par un index.")
        }
        if summary.stages.contains("EOF") {
            return String(localized: "La collection n’existe pas dans cette base : vérifiez son nom. Aucun document n’est lu.")
        }
        if summary.stages.contains("IDHACK") || summary.stages.contains("EXPRESS_IXSCAN") || summary.stages.contains("EXPRESS_CLUSTERED_IXSCAN") {
            return String(localized: "Recherche directe sur _id : le serveur va droit au document, sans parcours.")
        }
        if !summary.stages.isEmpty {
            return String(localized: "Le plan ne nomme pas d’index : voyez ses étapes ci-dessous, et le JSON brut pour le détail.")
        }
        return String(localized: "Le serveur n’a pas renvoyé de plan lisible : le JSON brut montre sa réponse.")
    }

    private static func row(_ title: String, _ value: String, alert: Bool = false) -> [NSView] {
        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: 12)
        label.textColor = .secondaryLabelColor
        let figure = NSTextField(labelWithString: value)
        figure.font = .monospacedDigitSystemFont(ofSize: 12, weight: alert ? .semibold : .regular)
        figure.textColor = alert ? .systemRed : .labelColor
        figure.isSelectable = true
        figure.lineBreakMode = .byTruncatingTail
        return [label, figure]
    }

    private static func number(_ value: Int) -> String {
        grouped(value)
    }

    @objc private func toggleRaw(_ sender: Any?) {
        guard let window else { return }
        let show = rawScroll.isHidden
        rawScroll.isHidden = !show
        rawHeight?.constant = show ? 260 : 0
        rawButton.title = show ? String(localized: "Masquer le JSON brut") : String(localized: "Afficher le JSON brut")
        var frame = window.frame
        let delta: CGFloat = show ? 270 : -270
        frame.size.height += delta
        frame.origin.y -= delta
        window.setFrame(frame, display: true, animate: true)
    }
}

/// A window that offers Escape to its owner before anything else: `onEscape` answers whether it took the key.
final class EscapeWindow: NSWindow {
    var onEscape: (() -> Bool)?

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, event.keyCode == 53, attachedSheet == nil,
           event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty,
           onEscape?() == true {
            return
        }
        super.sendEvent(event)
    }
}
