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
        let headline = NSTextField(labelWithString: Self.headline(summary))
        headline.font = .systemFont(ofSize: 17, weight: .semibold)
        headline.textColor = summary.collectionScan ? .systemRed : (summary.indexes.isEmpty ? .labelColor : .systemGreen)
        headline.lineBreakMode = .byWordWrapping
        headline.maximumNumberOfLines = 2
        headline.setAccessibilityLabel(Self.headline(summary))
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
            Self.row(String(localized: "Documents examinés"), summary.docsExamined.map(Self.number) ?? "—", alert: summary.collectionScan),
            Self.row(String(localized: "Clés d’index examinées"), summary.keysExamined.map(Self.number) ?? "—"),
            Self.row(String(localized: "Examinés par document renvoyé"), summary.examinedPerReturned.map { String(format: "%.1f", $0) } ?? "—"),
            Self.row(String(localized: "Temps d’exécution"), summary.milliseconds.map { String(localized: "\($0) ms") } ?? "—"),
            Self.row(String(localized: "Étapes"), summary.stages.isEmpty ? "—" : summary.stages.joined(separator: " ← ")),
            Self.row(String(localized: "Plans écartés"), String(summary.rejectedPlans)),
        ])
        figures.column(at: 0).xPlacement = .trailing
        figures.rowSpacing = 6
        figures.columnSpacing = 12

        rawButton.target = self
        rawButton.action = #selector(toggleRaw(_:))
        rawButton.bezelStyle = .rounded
        let close = NSButton(title: String(localized: "Fermer"), target: self, action: #selector(closePanel(_:)))
        close.bezelStyle = .rounded
        close.keyEquivalent = "\r"
        let buttons = NSStackView(views: [rawButton, NSView(), close])
        buttons.orientation = .horizontal

        let textView = rawScroll.documentView as? NSTextView
        textView?.isEditable = false
        textView?.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        textView?.string = prettyJSON(explain)
        rawScroll.borderType = .bezelBorder
        rawScroll.isHidden = true

        let content = NSStackView(views: [headline, filterLabel, advice, figures, rawScroll, buttons])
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
            headline.widthAnchor.constraint(equalTo: content.widthAnchor, constant: -32),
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

    @objc private func closePanel(_ sender: Any?) {
        close()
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
