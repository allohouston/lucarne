import AppKit

final class MainWindowController: NSWindowController {
    private let status = NSTextField(labelWithString: "connexion au sidecar…")

    init() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 960, height: 640),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "MongoExplorer"
        window.minSize = NSSize(width: 640, height: 400)
        window.setFrameAutosaveName("MainWindow")
        window.center()
        super.init(window: window)

        let split = NSSplitView()
        split.isVertical = true
        split.dividerStyle = .thin
        split.translatesAutoresizingMaskIntoConstraints = false
        split.addSubview(NSView(frame: NSRect(x: 0, y: 0, width: 240, height: 600)))
        split.addSubview(NSView(frame: NSRect(x: 0, y: 0, width: 720, height: 600)))

        status.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        status.textColor = .secondaryLabelColor
        status.translatesAutoresizingMaskIntoConstraints = false

        let content = NSView()
        content.addSubview(split)
        content.addSubview(status)
        window.contentView = content

        NSLayoutConstraint.activate([
            split.topAnchor.constraint(equalTo: content.topAnchor),
            split.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            split.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            status.topAnchor.constraint(equalTo: split.bottomAnchor, constant: 6),
            status.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            status.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
            status.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -8),
        ])

        content.layoutSubtreeIfNeeded()
        split.setPosition(240, ofDividerAt: 0)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func showStatus(_ text: String, ok: Bool) {
        status.stringValue = text
        status.textColor = ok ? .labelColor : .systemRed
    }
}
