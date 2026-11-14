import AppKit

enum About {
    static var name: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "Lucarne"
    }

    static var version: String {
        let short = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        return "\(short) (\(build))"
    }

    /// The standard About panel, with the version and where the third-party licenses are.
    static func show() {
        let libraries = ThirdPartyLicenses.all.count
        let credits = NSAttributedString(
            string: String(localized: "Client MongoDB natif pour macOS.\nIl s’appuie sur \(libraries) bibliothèques open source : menu \(name) › Licences tierces…"),
            attributes: [
                .font: NSFont.systemFont(ofSize: 11),
                .foregroundColor: NSColor.secondaryLabelColor,
            ]
        )
        NSApp.orderFrontStandardAboutPanel(options: [.credits: credits])
        NSApp.activate()
    }
}

/// The license and notice of every package the app is built with, from `ThirdPartyLicenses.swift`.
final class LicensesController: NSWindowController, NSTableViewDataSource, NSTableViewDelegate {
    private let table = NSTableView()
    private let textScroll = NSTextView.scrollableTextView()
    private var textView: NSTextView { textScroll.documentView as! NSTextView }
    private let licenses = ThirdPartyLicenses.all

    init() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 820, height: 520),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = String(localized: "Licences tierces")
        window.minSize = NSSize(width: 560, height: 320)
        window.isReleasedWhenClosed = false
        super.init(window: window)

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("package"))
        column.title = String(localized: "Bibliothèque")
        table.addTableColumn(column)
        table.headerView = nil
        table.dataSource = self
        table.delegate = self
        table.rowHeight = 34
        table.setAccessibilityLabel(String(localized: "Bibliothèques open source"))
        let listScroll = NSScrollView()
        listScroll.documentView = table
        listScroll.hasVerticalScroller = true
        listScroll.borderType = .bezelBorder
        textView.isEditable = false
        textView.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        textView.textContainerInset = NSSize(width: 8, height: 8)
        textScroll.borderType = .bezelBorder

        let split = NSSplitView()
        split.isVertical = true
        split.dividerStyle = .thin
        split.addArrangedSubview(listScroll)
        split.addArrangedSubview(textScroll)
        split.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView()
        content.addSubview(split)
        window.contentView = content
        NSLayoutConstraint.activate([
            split.topAnchor.constraint(equalTo: content.topAnchor, constant: 12),
            split.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -12),
            split.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            split.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
            listScroll.widthAnchor.constraint(equalToConstant: 240),
        ])
        table.reloadData()
        table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func numberOfRows(in tableView: NSTableView) -> Int {
        licenses.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let license = licenses[row]
        let name = NSTextField(labelWithString: license.name)
        name.font = .systemFont(ofSize: 12, weight: .medium)
        let version = NSTextField(labelWithString: license.version)
        version.font = .systemFont(ofSize: 11)
        version.textColor = .secondaryLabelColor
        let stack = NSStackView(views: [name, version])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 1
        stack.edgeInsets = NSEdgeInsets(top: 2, left: 4, bottom: 2, right: 4)
        stack.setAccessibilityElement(true)
        stack.setAccessibilityLabel("\(license.name) \(license.version)")
        return stack
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard licenses.indices.contains(table.selectedRow) else { return }
        let license = licenses[table.selectedRow]
        textView.string = "\(license.name) \(license.version)\n\(license.url)\n\n\(license.text)\n"
        textView.scrollToBeginningOfDocument(nil)
    }
}
