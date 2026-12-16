import AppKit
import Engine

private final class FavoriteNode: NSObject {
    let id: String
    let isFolder: Bool

    init(id: String, folder: Bool) {
        self.id = id
        self.isFolder = folder
    }

    override var hash: Int {
        var hasher = Hasher()
        hasher.combine(id)
        hasher.combine(isFolder)
        return hasher.finalize()
    }

    override func isEqual(_ object: Any?) -> Bool {
        guard let other = object as? FavoriteNode else { return false }
        return other.id == id && other.isFolder == isFolder
    }
}

private struct SheetError: LocalizedError {
    let message: String
    /// The field at fault, focused once the message is read.
    var field: NSView?
    var errorDescription: String? { message }
}

/// One step of a connection test: a spinner while it runs, then ✓, ✗, or – when it does not apply.
private final class TestStepRow {
    let view: NSStackView
    private let spinner = NSProgressIndicator()
    private let symbol = NSTextField(labelWithString: "")
    private let title = NSTextField(labelWithString: "")
    private let message = NSTextField(wrappingLabelWithString: "")

    init(title text: String) {
        title.stringValue = text
        title.font = .systemFont(ofSize: 12, weight: .semibold)
        message.font = .systemFont(ofSize: 11, weight: .regular)
        message.preferredMaxLayoutWidth = 280
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isIndeterminate = true
        symbol.alignment = .center
        view = NSStackView(views: [spinner, symbol, title, message])
        view.orientation = .horizontal
        view.alignment = .top
        view.spacing = 8
        for slot in [spinner, symbol] as [NSView] {
            slot.widthAnchor.constraint(equalToConstant: 16).isActive = true
        }
        title.widthAnchor.constraint(equalToConstant: 120).isActive = true
        update(status: "pending", message: nil)
    }

    func update(status: String, message text: String?) {
        let running = status == "running"
        spinner.isHidden = !running
        symbol.isHidden = running
        if running { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
        switch status {
        case "ok":
            symbol.stringValue = "✓"
            symbol.textColor = .systemGreen
        case "failed":
            symbol.stringValue = "✗"
            symbol.textColor = .systemRed
        case "skipped":
            symbol.stringValue = "–"
            symbol.textColor = .secondaryLabelColor
        default:
            symbol.stringValue = "·"
            symbol.textColor = .secondaryLabelColor
        }
        title.textColor = status == "pending" || status == "skipped" ? .secondaryLabelColor : .labelColor
        message.stringValue = text ?? (status == "skipped" ? String(localized: "non applicable") : "")
        message.textColor = status == "failed" ? .systemRed : .secondaryLabelColor
    }
}

/// The steps of a connection test as a sheet of the connection sheet.
/// Its owner keeps it while shown: the Close button's target is weak.
private final class ConnectionTestPanel: NSObject {
    let window: NSWindow
    private let list = NSStackView()
    private let content = NSView()
    private let spinner = NSProgressIndicator()
    private let status = NSTextField(wrappingLabelWithString: String(localized: "Test en cours…"))
    private var rows: [String: TestStepRow] = [:]

    override init() {
        let window = ReturnSheetWindow(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 120),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        self.window = window
        super.init()
        window.title = String(localized: "Test de connexion")
        list.orientation = .vertical
        list.alignment = .leading
        list.spacing = 8
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isIndeterminate = true
        spinner.startAnimation(nil)
        status.font = .systemFont(ofSize: 12, weight: .medium)
        status.textColor = .secondaryLabelColor
        status.preferredMaxLayoutWidth = 420
        let statusRow = NSStackView(views: [spinner, status])
        statusRow.spacing = 8
        statusRow.alignment = .centerY
        let close = NSButton(title: String(localized: "Fermer"), target: self, action: #selector(closePanel(_:)))
        close.bezelStyle = .rounded
        // Return goes through the window (a sheet loses "\r" key equivalents); Escape closes too.
        close.keyEquivalent = "\u{1b}"
        window.returnButton = close
        for view in [statusRow, list, close] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }
        NSLayoutConstraint.activate([
            content.widthAnchor.constraint(equalToConstant: 480),
            statusRow.topAnchor.constraint(equalTo: content.topAnchor, constant: 16),
            statusRow.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            statusRow.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor, constant: -16),
            list.topAnchor.constraint(equalTo: statusRow.bottomAnchor, constant: 12),
            list.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            list.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor, constant: -16),
            close.topAnchor.constraint(equalTo: list.bottomAnchor, constant: 16),
            close.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            close.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -16),
        ])
        window.contentView = content
        window.setContentSize(content.fittingSize)
    }

    func update(_ step: [String: Any]) {
        guard let id = step["step"] as? String, let status = step["status"] as? String else { return }
        let row: TestStepRow
        if let existing = rows[id] {
            row = existing
        } else {
            row = TestStepRow(title: step["title"] as? String ?? id)
            rows[id] = row
            list.addArrangedSubview(row.view)
        }
        row.update(status: status, message: step["message"] as? String)
        window.setContentSize(content.fittingSize)
    }

    /// The test is over: the spinner stops, and the line says how it ended.
    func finish(error: Error?) {
        spinner.stopAnimation(nil)
        spinner.isHidden = true
        if let error {
            status.stringValue = error.localizedDescription
            status.textColor = .systemRed
        } else {
            status.stringValue = String(localized: "Test terminé.")
            status.textColor = .secondaryLabelColor
        }
        window.setContentSize(content.fittingSize)
    }

    @objc private func closePanel(_ sender: Any?) {
        window.sheetParent?.endSheet(window)
    }
}

/// Sends Return / Enter to `onReturn` instead of beeping, so the selected connection opens from the keyboard.
final class ConnectionOutlineView: NSOutlineView {
    var onReturn: (() -> Void)?

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 36 || event.keyCode == 76, let onReturn {
            onReturn()
        } else {
            super.keyDown(with: event)
        }
    }
}

final class ConnectionSheetController: NSWindowController, NSOutlineViewDataSource, NSOutlineViewDelegate, NSTextFieldDelegate {
    var onConnect: ((Favorite, ConnectSecrets) -> Void)?
    /// Runs the test: calls the first closure with each step, and the second once it ends (with an error if it could not run).
    var onTest: ((Favorite, ConnectSecrets, @escaping ([String: Any]) -> Void, @escaping (Error?) -> Void) -> Void)?

    private let store: ConnectionStore
    private let outline = ConnectionOutlineView()
    private let nameField = NSTextField()
    private let folderPopup = NSPopUpButton()
    private let colorPopup = NSPopUpButton()
    private let uriField = NSTextField(string: "mongodb://127.0.0.1:27017")
    private let userField = NSTextField()
    private let passwordField = NSSecureTextField()
    private let passwordClearButton = NSButton(
        title: String(localized: "Retirer le mot de passe enregistré…"), target: nil, action: nil
    )
    private let readOnlyBox = NSButton(checkboxWithTitle: String(localized: "Lecture seule"), target: nil, action: nil)
    private let productionBox = NSButton(checkboxWithTitle: String(localized: "Production"), target: nil, action: nil)
    private let sshBox = NSButton(checkboxWithTitle: String(localized: "Tunnel SSH"), target: nil, action: nil)
    private let sshHostField = NSTextField()
    private let sshUserField = NSTextField()
    private let sshMongoHostField = NSTextField()
    private let sshPortField = NSTextField(string: "27017")
    private let sshKeyLabel = NSTextField(labelWithString: "")
    private let sshKeyChooseButton = NSButton(title: String(localized: "Choisir…"), target: nil, action: nil)
    private let sshKeyClearButton = NSButton(title: String(localized: "Retirer"), target: nil, action: nil)
    private let sshFolderButton = NSButton(title: String(localized: "Autoriser l’accès à ~/.ssh…"), target: nil, action: nil)
    private let connectTimeoutField = NSTextField()
    private let serverSelectionTimeoutField = NSTextField()
    private let socketTimeoutField = NSTextField()
    private let caLabel = NSTextField(labelWithString: "")
    private let caChooseButton = NSButton(title: String(localized: "Choisir…"), target: nil, action: nil)
    private let caClearButton = NSButton(title: String(localized: "Retirer"), target: nil, action: nil)
    private let headerTitle = NSTextField(labelWithString: "")
    private let headerDetail = NSTextField(labelWithString: "")
    private let headerIcon = NSImageView()
    private let headerBadge = NSTextField(labelWithString: String(localized: "PROD"))
    private var sshFolderRow: NSGridRow?
    private var sshRows: [NSGridRow] = []
    private var connectButton: NSButton?
    private var saveButton: NSButton?
    private var testButton: NSButton?
    private var deleteButton: NSButton?
    /// The connection test shown over the sheet, kept while shown (its button's target is weak).
    private var testPanel: ConnectionTestPanel?
    private let testingSpinner = NSProgressIndicator()
    private let testingLabel = NSTextField(labelWithString: String(localized: "Test en cours…"))
    /// The rows that only mean something for a connection: hidden while a folder is shown.
    private var connectionRows: [NSGridRow] = []
    private weak var newFolderField: NSTextField?
    private weak var newFolderCreate: NSButton?
    /// The form as it was shown or last saved: anything different is unsaved.
    private var baseline: [String] = []
    private let unsavedLabel = NSTextField(labelWithString: String(localized: "Modifications non enregistrées"))
    private var updateObserver: NSObjectProtocol?
    private var nodes: [String: FavoriteNode] = [:]
    private var editingId: String?
    private var folderMode = false
    private var readOnlyTouched = false
    private var identityFile: String?
    private var identityBookmark: Data?
    private var caFile: String?
    private var caBookmark: Data?
    private var uriLength = 0
    /// False while the row selected in the list is only the one shown on opening: a new connection then goes to no folder.
    private var selectionChosen = false

    init(store: ConnectionStore) {
        self.store = store
        let window = ReturnSheetWindow(
            contentRect: NSRect(x: 0, y: 0, width: 980, height: 680),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.title = String(localized: "Connexion")
        super.init(window: window)
        build()
        // After each event the window handles: compare the form with what is saved.
        updateObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didUpdateNotification, object: window, queue: .main
        ) { [weak self] _ in self?.refreshDirty() }
    }

    deinit {
        if let updateObserver { NotificationCenter.default.removeObserver(updateObserver) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    var onDismiss: (() -> Void)?

    /// Opens on `favorite`, else on the last one used.
    func present(on parent: NSWindow, select favorite: String? = nil) {
        reloadTree(select: favorite ?? store.lastFavorite()?.id, folder: false)
        // The last one used is shown, not chosen: a new connection does not go into its folder.
        selectionChosen = favorite != nil
        parent.beginSheet(window!) { [weak self] _ in
            self?.onDismiss?()
        }
    }

    /// Opens on a new favorite. On first launch it is named, so a local MongoDB connects in one more click.
    func presentNew(on parent: NSWindow) {
        present(on: parent)
        // In no folder: not in the one of the connection shown first.
        outline.deselectAll(nil)
        newFavorite(nil)
        if store.favorites.isEmpty {
            nameField.stringValue = String(localized: "Local")
            updateHeader()
            // The proposed name is not a change of the user's.
            markClean()
        }
    }

    /// Shows the sheet again as it was left, draft and unsaved changes included, with `error` over it:
    /// for a connection started from the sheet that failed.
    func presentAgain(on parent: NSWindow, error: String) {
        guard let window else { return }
        if window.sheetParent == nil {
            parent.beginSheet(window) { [weak self] _ in
                self?.onDismiss?()
            }
        }
        alert(message: error)
    }

    /// The favorite of the last « Connecter » from the sheet.
    private var lastConnectingId: String?

    /// True when the most recent « Connecter » from the sheet was for `id`.
    func wasConnecting(_ id: String) -> Bool { lastConnectingId == id }

    /// The form holds changes not saved yet, while the sheet is shown.
    var hasUnsavedChanges: Bool { window?.sheetParent != nil && isDirty }

    /// Before quitting: with unsaved changes, asks on the sheet to save, discard or cancel.
    /// `then` gets true when it may go on (saved, discarded, or nothing to save).
    func confirmDiscard(then: @escaping (Bool) -> Void) {
        guard hasUnsavedChanges else { return then(true) }
        confirmLeaving(then: { then(true) }, cancelled: { then(false) })
    }

    /// Opens straight on the choice of a file of connections to import.
    func presentImport(on parent: NSWindow) {
        present(on: parent)
        DispatchQueue.main.async { self.importConnections(nil) }
    }

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        children(of: item).count
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        children(of: item)[index]
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        (item as? FavoriteNode)?.isFolder == true
    }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let node = item as? FavoriteNode else { return nil }
        let id = NSUserInterfaceItemIdentifier("favoriteRow")
        let cell = outlineView.makeView(withIdentifier: id, owner: nil) as? FavoriteRowView ?? FavoriteRowView()
        cell.identifier = id
        if node.isFolder {
            cell.show(folder: store.folders.first { $0.id == node.id }?.name ?? "")
        } else if let favorite = store.favorites.first(where: { $0.id == node.id }) {
            cell.show(favorite: favorite)
        }
        return cell
    }

    /// Another connection or folder while the shown one has unsaved changes: ask first, then go there.
    func outlineView(_ outlineView: NSOutlineView, shouldSelectItem item: Any) -> Bool {
        selectionChosen = true
        guard isDirty, let node = item as? FavoriteNode, node.id != editingId || node.isFolder != folderMode else { return true }
        DispatchQueue.main.async { [weak self] in
            self?.confirmLeaving {
                guard let self else { return }
                self.reloadTree(select: node.id, folder: node.isFolder)
            }
        }
        return false
    }

    func outlineViewSelectionDidChange(_ notification: Notification) {
        guard let node = outline.item(atRow: outline.selectedRow) as? FavoriteNode else { return }
        if node.isFolder {
            showFolder(node.id)
        } else if let favorite = store.favorites.first(where: { $0.id == node.id }) {
            show(favorite)
        }
    }

    func controlTextDidChange(_ obj: Notification) {
        if let field = obj.object as? NSTextField, field === newFolderField {
            newFolderCreate?.isEnabled = !field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            return
        }
        if (obj.object as? NSTextField) === nameField || (obj.object as? NSTextField) === sshHostField { updateHeader() }
        guard (obj.object as? NSTextField) === uriField, !folderMode else { return }
        updateHeader()
        // More than one character at once is a paste: a pasted URI fills the user and password fields.
        if uriField.stringValue.count - uriLength > 1 { try? moveCredentialsOutOfURI() }
        uriLength = uriField.stringValue.count
        guard !readOnlyTouched else { return }
        readOnlyBox.state = Favorite.prefersReadOnly(uri: uriField.stringValue) ? .on : .off
    }

    private func build() {
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("tree"))
        column.resizingMask = .autoresizingMask
        outline.addTableColumn(column)
        outline.outlineTableColumn = column
        outline.headerView = nil
        outline.dataSource = self
        outline.delegate = self
        outline.style = .sourceList
        outline.target = self
        outline.doubleAction = #selector(connectFromList(_:))
        outline.onReturn = { [weak self] in self?.connectFromList(nil) }
        outline.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.documentView = outline

        uriField.delegate = self
        readOnlyBox.target = self
        readOnlyBox.action = #selector(readOnlyChanged(_:))
        productionBox.target = self
        productionBox.action = #selector(headerFieldChanged(_:))
        colorPopup.target = self
        colorPopup.action = #selector(headerFieldChanged(_:))
        sshBox.target = self
        sshBox.action = #selector(sshChanged(_:))
        nameField.font = .systemFont(ofSize: 13, weight: .regular)
        let textFields = [
            uriField, userField, sshHostField, sshUserField, sshMongoHostField, sshPortField,
            connectTimeoutField, serverSelectionTimeoutField, socketTimeoutField,
        ]
        for field in textFields {
            field.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        }
        passwordField.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        sshKeyLabel.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        sshKeyLabel.lineBreakMode = .byTruncatingMiddle
        sshKeyLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        sshKeyLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        sshKeyLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 140).isActive = true
        for keyButton in [sshKeyChooseButton, sshKeyClearButton] {
            keyButton.target = self
            keyButton.bezelStyle = .rounded
            keyButton.font = .systemFont(ofSize: 12, weight: .regular)
            keyButton.setContentHuggingPriority(.required, for: .horizontal)
            keyButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        }
        sshKeyChooseButton.action = #selector(chooseSSHKey(_:))
        sshKeyClearButton.action = #selector(clearSSHKey(_:))
        sshFolderButton.target = self
        sshFolderButton.action = #selector(authorizeSSHFolder(_:))
        sshFolderButton.bezelStyle = .inline
        sshFolderButton.font = .systemFont(ofSize: 11, weight: .regular)
        let sshKeyRow = NSStackView(views: [sshKeyLabel, sshKeyChooseButton, sshKeyClearButton])
        sshKeyRow.spacing = 8
        showIdentity(file: nil, bookmark: nil)
        caLabel.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        caLabel.lineBreakMode = .byTruncatingMiddle
        caLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        caLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        caLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 140).isActive = true
        for caButton in [caChooseButton, caClearButton] {
            caButton.target = self
            caButton.bezelStyle = .rounded
            caButton.font = .systemFont(ofSize: 12, weight: .regular)
            caButton.setContentHuggingPriority(.required, for: .horizontal)
            caButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        }
        caChooseButton.action = #selector(chooseCA(_:))
        caClearButton.action = #selector(clearCA(_:))
        passwordClearButton.target = self
        passwordClearButton.action = #selector(clearStoredPassword(_:))
        passwordClearButton.bezelStyle = .rounded
        passwordClearButton.font = .systemFont(ofSize: 12, weight: .regular)
        passwordClearButton.setContentHuggingPriority(.required, for: .horizontal)
        passwordClearButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        passwordClearButton.isHidden = true
        let passwordRow = NSStackView(views: [passwordField, passwordClearButton])
        passwordRow.spacing = 8
        let caRow = NSStackView(views: [caLabel, caChooseButton, caClearButton])
        caRow.spacing = 8
        showCA(file: nil, bookmark: nil)

        nameField.delegate = self
        sshHostField.delegate = self
        nameField.font = .systemFont(ofSize: 14, weight: .medium)
        sshBox.title = String(localized: "Passer par un tunnel SSH")
        // The base of `meteor run` listens next to the app's port, 3000 + 1: not where one looks first.
        let uriHint = NSTextField(wrappingLabelWithString: String(localized: "Base locale de Meteor (meteor run) : mongodb://127.0.0.1:3001/meteor"))
        uriHint.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        uriHint.textColor = .secondaryLabelColor
        uriHint.isSelectable = true
        let grid = NSGridView(views: [
            [label(String(localized: "Nom")), nameField],
            [label(String(localized: "Dossier")), folderPopup],
            [label(String(localized: "Couleur")), colorPopup],
            [label(String(localized: "URI")), uriField],
            [NSGridCell.emptyContentView, uriHint],
            [label(String(localized: "Utilisateur")), userField],
            [label(String(localized: "Mot de passe")), passwordRow],
            [NSGridCell.emptyContentView, favoriteFlagsRow()],
            [sectionTitle(String(localized: "Tunnel SSH"), symbol: "lock.shield"), NSGridCell.emptyContentView],
            [NSGridCell.emptyContentView, sshBox],
            [label(String(localized: "Hôte SSH")), sshHostField],
            [label(String(localized: "Utilisateur SSH")), sshUserField],
            [label(String(localized: "Hôte Mongo")), sshMongoHostField],
            [label(String(localized: "Port Mongo")), sshPortField],
            [label(String(localized: "Clé SSH")), sshKeyRow],
            [NSGridCell.emptyContentView, sshFolderButton],
            [sectionTitle(String(localized: "Avancé"), symbol: "slider.horizontal.3"), NSGridCell.emptyContentView],
            [label(String(localized: "Connexion (s)")), connectTimeoutField],
            [label(String(localized: "Sélection serveur (s)")), serverSelectionTimeoutField],
            [label(String(localized: "Socket (s)")), socketTimeoutField],
            [label(String(localized: "Certificat CA")), caRow],
        ])
        grid.translatesAutoresizingMaskIntoConstraints = false
        grid.rowSpacing = 10
        grid.columnSpacing = 12
        grid.rowAlignment = .firstBaseline
        // No fixed width: the column fits its longest label (« Sélection serveur (s) »).
        grid.column(at: 0).xPlacement = .trailing
        grid.column(at: 1).xPlacement = .fill
        for row in [8, 16] {
            grid.row(at: row).mergeCells(in: NSRange(location: 0, length: 2))
            grid.row(at: row).topPadding = 14
            grid.row(at: row).bottomPadding = 2
            grid.cell(atColumnIndex: 0, rowIndex: row).xPlacement = .fill
        }
        for control in [folderPopup, colorPopup] {
            control.widthAnchor.constraint(equalToConstant: 260).isActive = true
            grid.cell(for: control)?.xPlacement = .leading
        }
        sshPortField.widthAnchor.constraint(equalToConstant: 90).isActive = true
        grid.cell(for: sshPortField)?.xPlacement = .leading
        grid.cell(for: readOnlyBox)?.xPlacement = .leading
        grid.cell(for: productionBox)?.xPlacement = .leading
        grid.cell(for: sshBox)?.xPlacement = .leading
        grid.cell(for: sshFolderButton)?.xPlacement = .leading
        sshRows = (10...14).map { grid.row(at: $0) }
        sshFolderRow = grid.row(at: 15)
        connectionRows = ([1, 2, 3, 4, 5, 6, 7, 8, 9] + Array(16...20)).map { grid.row(at: $0) }
        // VoiceOver reads each control by the name of its row.
        let accessibilityNames: [(NSView, String)] = [
            (nameField, String(localized: "Nom")),
            (folderPopup, String(localized: "Dossier")),
            (colorPopup, String(localized: "Couleur")),
            (uriField, String(localized: "URI")),
            (userField, String(localized: "Utilisateur")),
            (passwordField, String(localized: "Mot de passe")),
            (sshHostField, String(localized: "Hôte SSH")),
            (sshUserField, String(localized: "Utilisateur SSH")),
            (sshMongoHostField, String(localized: "Hôte Mongo")),
            (sshPortField, String(localized: "Port Mongo")),
            (sshKeyLabel, String(localized: "Clé SSH")),
            (connectTimeoutField, String(localized: "Connexion (s)")),
            (serverSelectionTimeoutField, String(localized: "Sélection serveur (s)")),
            (socketTimeoutField, String(localized: "Socket (s)")),
            (caLabel, String(localized: "Certificat CA")),
        ]
        for (view, name) in accessibilityNames { view.setAccessibilityLabel(name) }
        outline.setAccessibilityLabel(String(localized: "Connexions"))
        updateTimeoutPlaceholders()
        for field in [nameField, uriField, userField, passwordField, sshHostField, sshUserField, sshMongoHostField, sshPortField,
                      connectTimeoutField, serverSelectionTimeoutField, socketTimeoutField] {
            field.controlSize = .large
            field.bezelStyle = .roundedBezel
        }

        // Header: who this connection is, at a glance.
        headerIcon.symbolConfiguration = .init(pointSize: 22, weight: .semibold)
        headerIcon.setContentHuggingPriority(.required, for: .horizontal)
        headerTitle.font = .systemFont(ofSize: 20, weight: .bold)
        headerTitle.lineBreakMode = .byTruncatingTail
        headerTitle.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        headerDetail.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        headerDetail.textColor = .secondaryLabelColor
        headerDetail.lineBreakMode = .byTruncatingMiddle
        headerDetail.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        headerBadge.font = .systemFont(ofSize: 10, weight: .heavy)
        headerBadge.textColor = .white
        headerBadge.drawsBackground = true
        headerBadge.backgroundColor = .systemRed
        headerBadge.wantsLayer = true
        headerBadge.layer?.cornerRadius = 3
        headerBadge.layer?.masksToBounds = true
        let titleLine = NSStackView(views: [headerTitle, headerBadge])
        titleLine.spacing = 8
        titleLine.alignment = .centerY
        let titles = NSStackView(views: [titleLine, headerDetail])
        titles.orientation = .vertical
        titles.alignment = .leading
        titles.spacing = 2
        let header = NSStackView(views: [headerIcon, titles])
        header.spacing = 12
        header.alignment = .centerY
        header.translatesAutoresizingMaskIntoConstraints = false
        let headerRule = NSBox()
        headerRule.boxType = .separator
        headerRule.translatesAutoresizingMaskIntoConstraints = false

        // The list: a sidebar of folders and connections, with its own small buttons below it.
        let sidebar = NSVisualEffectView()
        sidebar.material = .sidebar
        sidebar.blendingMode = .behindWindow
        sidebar.translatesAutoresizingMaskIntoConstraints = false
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        outline.backgroundColor = .clear
        outline.rowHeight = 26
        let folderButton = smallButton("folder.badge.plus", String(localized: "Nouveau dossier"), #selector(newFolder(_:)))
        let newButton = smallButton("plus", String(localized: "Nouvelle connexion"), #selector(newFavorite(_:)))
        let deleteButton = smallButton("minus", String(localized: "Supprimer…"), #selector(deleteSelection(_:)))
        self.deleteButton = deleteButton
        let listButtons = NSStackView(views: [newButton, deleteButton, folderButton])
        listButtons.spacing = 2
        listButtons.translatesAutoresizingMaskIntoConstraints = false
        let sidebarRule = NSBox()
        sidebarRule.boxType = .separator
        sidebarRule.translatesAutoresizingMaskIntoConstraints = false

        let importButton = button(String(localized: "Importer…"), #selector(importConnections(_:)))
        let saveButton = button(String(localized: "Enregistrer"), #selector(saveFavorite(_:)))
        self.saveButton = saveButton
        let testConnectionButton = button(String(localized: "Tester"), #selector(testConnection(_:)))
        let connect = button(String(localized: "Connecter"), #selector(connectFavorite(_:)))
        // Return connects: the blue default button.
        connect.keyEquivalent = "\r"
        connect.font = .systemFont(ofSize: 13, weight: .semibold)
        let closeButton = button(String(localized: "Fermer"), #selector(closeSheet(_:)))
        closeButton.keyEquivalent = "\u{1b}"
        connectButton = connect
        testButton = testConnectionButton
        (window as? ReturnSheetWindow)?.returnButton = connect
        for control in [importButton, saveButton, testConnectionButton, connect, closeButton] { control.controlSize = .large }
        unsavedLabel.font = .systemFont(ofSize: 12, weight: .medium)
        unsavedLabel.textColor = .systemOrange
        unsavedLabel.isHidden = true
        testingSpinner.style = .spinning
        testingSpinner.controlSize = .small
        testingSpinner.isDisplayedWhenStopped = false
        testingLabel.font = .systemFont(ofSize: 12, weight: .regular)
        testingLabel.textColor = .secondaryLabelColor
        testingLabel.isHidden = true
        let actions = NSStackView(views: [
            importButton, NSView(), testingSpinner, testingLabel, unsavedLabel, testConnectionButton, saveButton, closeButton, connect,
        ])
        actions.spacing = 8
        actions.translatesAutoresizingMaskIntoConstraints = false
        let actionsRule = NSBox()
        actionsRule.boxType = .separator
        actionsRule.translatesAutoresizingMaskIntoConstraints = false

        let content = NSView()
        for view in [sidebar, sidebarRule, header, headerRule, grid, actionsRule, actions] {
            content.addSubview(view)
        }
        for view in [scroll, listButtons] {
            view.translatesAutoresizingMaskIntoConstraints = false
            sidebar.addSubview(view)
        }
        window?.contentView = content

        NSLayoutConstraint.activate([
            sidebar.topAnchor.constraint(equalTo: content.topAnchor),
            sidebar.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            sidebar.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            sidebar.widthAnchor.constraint(equalToConstant: 250),
            sidebarRule.topAnchor.constraint(equalTo: content.topAnchor),
            sidebarRule.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            sidebarRule.leadingAnchor.constraint(equalTo: sidebar.trailingAnchor),
            sidebarRule.widthAnchor.constraint(equalToConstant: 1),
            scroll.topAnchor.constraint(equalTo: sidebar.topAnchor, constant: 10),
            scroll.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: listButtons.topAnchor, constant: -6),
            listButtons.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor, constant: 10),
            listButtons.bottomAnchor.constraint(equalTo: sidebar.bottomAnchor, constant: -10),

            header.topAnchor.constraint(equalTo: content.topAnchor, constant: 20),
            header.leadingAnchor.constraint(equalTo: sidebarRule.trailingAnchor, constant: 24),
            header.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor, constant: -24),
            headerRule.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 16),
            headerRule.leadingAnchor.constraint(equalTo: sidebarRule.trailingAnchor, constant: 24),
            headerRule.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -24),
            grid.topAnchor.constraint(equalTo: headerRule.bottomAnchor, constant: 16),
            grid.leadingAnchor.constraint(equalTo: sidebarRule.trailingAnchor, constant: 24),
            grid.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -28),
            // Required, so the sheet grows instead of the form running under the buttons when SSH is shown.
            grid.bottomAnchor.constraint(lessThanOrEqualTo: actionsRule.topAnchor, constant: -16),
            actionsRule.leadingAnchor.constraint(equalTo: sidebarRule.trailingAnchor),
            actionsRule.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            actionsRule.bottomAnchor.constraint(equalTo: actions.topAnchor, constant: -12),
            actions.leadingAnchor.constraint(equalTo: sidebarRule.trailingAnchor, constant: 20),
            actions.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            actions.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -14),
        ])
        newFavorite(nil)
    }

    private func children(of item: Any?) -> [FavoriteNode] {
        if let node = item as? FavoriteNode, !node.isFolder { return [] }
        let parentId = (item as? FavoriteNode)?.id
        let folders = store.folders
            .filter { $0.parentId == parentId }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        let favorites = store.favorites
            .filter { $0.folderId == parentId }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        return folders.map { node(id: $0.id, folder: true) } + favorites.map { node(id: $0.id, folder: false) }
    }

    private func node(id: String, folder: Bool) -> FavoriteNode {
        let key = (folder ? "f:" : "c:") + id
        if let existing = nodes[key] { return existing }
        let created = FavoriteNode(id: id, folder: folder)
        nodes[key] = created
        return created
    }

    private func reloadTree(select id: String?, folder: Bool) {
        selectionChosen = true
        outline.reloadData()
        outline.expandItem(nil, expandChildren: true)
        guard let id else {
            newFavorite(nil)
            return
        }
        for row in 0..<outline.numberOfRows {
            guard let node = outline.item(atRow: row) as? FavoriteNode else { continue }
            if node.id == id, node.isFolder == folder {
                outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
                return
            }
        }
        newFavorite(nil)
    }

    private func showFolder(_ id: String) {
        folderMode = true
        editingId = id
        nameField.isEnabled = true
        nameField.stringValue = store.folders.first { $0.id == id }?.name ?? ""
        // Nothing of the connection shown before stays behind the folder.
        for field in [uriField, userField, passwordField, sshHostField, sshUserField, sshMongoHostField,
                      connectTimeoutField, serverSelectionTimeoutField, socketTimeoutField] {
            field.stringValue = ""
        }
        passwordField.placeholderString = ""
        passwordClearButton.isHidden = true
        readOnlyBox.state = .off
        productionBox.state = .off
        sshBox.state = .off
        showIdentity(file: nil, bookmark: nil)
        showCA(file: nil, bookmark: nil)
        setDetailsEnabled(false)
        showConnectionRows(false)
        markClean()
    }

    /// A folder only has a name: the rows of a connection are hidden while it is shown.
    private func showConnectionRows(_ visible: Bool) {
        for row in connectionRows { row.isHidden = !visible }
        if !visible {
            for row in sshRows { row.isHidden = true }
            sshFolderRow?.isHidden = true
        }
        deleteButton?.isEnabled = editingId != nil
    }

    private func show(_ favorite: Favorite) {
        folderMode = false
        editingId = favorite.id
        readOnlyTouched = true
        nameField.isEnabled = true
        nameField.stringValue = favorite.name
        uriField.stringValue = favorite.uri
        userField.stringValue = favorite.user
        passwordField.stringValue = ""
        passwordField.placeholderString = favorite.hasPassword ? String(localized: "enregistré") : ""
        passwordClearButton.isHidden = !favorite.hasPassword
        readOnlyBox.state = favorite.readOnly ? .on : .off
        productionBox.state = favorite.production ? .on : .off
        fillPopups(folderId: favorite.folderId, color: favorite.color)
        sshBox.state = favorite.ssh == nil ? .off : .on
        sshHostField.stringValue = favorite.ssh?.host ?? ""
        sshUserField.stringValue = favorite.ssh?.user ?? ""
        sshMongoHostField.stringValue = favorite.ssh?.mongoHost ?? ""
        sshPortField.stringValue = favorite.ssh.map { String($0.mongoPort) } ?? "27017"
        showIdentity(file: favorite.ssh?.identityFile, bookmark: favorite.ssh?.identityBookmark)
        connectTimeoutField.stringValue = favorite.connectTimeout.map { formatTimeout($0) } ?? ""
        serverSelectionTimeoutField.stringValue = favorite.serverSelectionTimeout.map { formatTimeout($0) } ?? ""
        socketTimeoutField.stringValue = favorite.socketTimeout.map { formatTimeout($0) } ?? ""
        showCA(file: favorite.caFile, bookmark: favorite.caBookmark)
        showConnectionRows(true)
        setDetailsEnabled(true)
        markClean()
    }

    private func editedFavorite() throws -> Favorite {
        let name = trimmed(nameField)
        if name.isEmpty || trimmed(uriField).isEmpty {
            throw SheetError(message: String(localized: "Le nom et l’URI sont requis."), field: name.isEmpty ? nameField : uriField)
        }
        // Typed, not pasted: the password still must not stay in the stored URI.
        try moveCredentialsOutOfURI()
        let uri = trimmed(uriField)
        var ssh: SSHTunnel?
        if sshBox.state == .on {
            let host = trimmed(sshHostField)
            let mongoHost = trimmed(sshMongoHostField)
            if host.isEmpty || mongoHost.isEmpty {
                throw SheetError(
                    message: String(localized: "L’hôte SSH et l’hôte Mongo sont requis."), field: host.isEmpty ? sshHostField : sshMongoHostField
                )
            }
            guard let port = Int(trimmed(sshPortField)), (1...65535).contains(port) else {
                throw SheetError(message: String(localized: "Port Mongo invalide."), field: sshPortField)
            }
            ssh = SSHTunnel(
                host: host,
                user: trimmed(sshUserField),
                mongoHost: mongoHost,
                mongoPort: port,
                identityFile: identityFile,
                identityBookmark: identityBookmark
            )
        }
        let folder = folderPopup.selectedItem?.representedObject as? String
        let color = colorPopup.selectedItem?.representedObject as? String
        let previous = editingId.flatMap { id in store.favorites.first { $0.id == id } }
        return Favorite(
            id: editingId ?? UUID().uuidString,
            name: name,
            uri: uri,
            user: trimmed(userField),
            readOnly: readOnlyBox.state == .on,
            production: productionBox.state == .on,
            folderId: folder?.isEmpty == false ? folder : nil,
            color: color?.isEmpty == false ? color : nil,
            ssh: ssh,
            hasPassword: previous?.hasPassword ?? false,
            connectTimeout: try optionalTimeout(connectTimeoutField, label: String(localized: "Connexion")),
            serverSelectionTimeout: try optionalTimeout(serverSelectionTimeoutField, label: String(localized: "Sélection serveur")),
            socketTimeout: try optionalTimeout(socketTimeoutField, label: String(localized: "Socket")),
            caFile: caFile,
            caBookmark: caBookmark
        )
    }

    /// The URI keeps the hosts, the database, and the options; the user goes to its field, the password too
    /// (and from there to the Keychain), so that neither stays in `favorites.json`.
    private func moveCredentialsOutOfURI() throws {
        let parsed = try ConnectionURI.parse(uriField.stringValue)
        guard let user = parsed.user else { return }
        uriField.stringValue = parsed.uri
        userField.stringValue = user
        if let password = parsed.password { passwordField.stringValue = password }
    }

    private func resolvedSecrets(for id: String) -> ConnectSecrets {
        ConnectSecrets(
            password: typedOrStored(passwordField, id, .password),
            passphrase: ""
        )
    }

    private func typedOrStored(_ field: NSTextField, _ id: String, _ kind: SecretKind) -> String {
        if !field.stringValue.isEmpty { return field.stringValue }
        return store.secret(id, kind: kind) ?? ""
    }

    private func writeSecrets(_ id: String) throws {
        if !passwordField.stringValue.isEmpty {
            try store.setSecret(id, kind: .password, value: passwordField.stringValue)
        }
    }

    private func favoriteFlagsRow() -> NSStackView {
        let row = NSStackView(views: [readOnlyBox, productionBox])
        row.orientation = .horizontal
        row.spacing = 16
        return row
    }

    private func fillPopups(folderId: String?, color: String?) {
        folderPopup.removeAllItems()
        folderPopup.addItem(withTitle: "—")
        folderPopup.lastItem?.representedObject = ""
        for folder in store.folders.sorted(by: { folderPath($0) < folderPath($1) }) {
            folderPopup.addItem(withTitle: folderPath(folder))
            folderPopup.lastItem?.representedObject = folder.id
        }
        select(folderPopup, value: folderId)
        colorPopup.removeAllItems()
        for preset in favoriteColorPresets {
            colorPopup.addItem(withTitle: preset.title)
            colorPopup.lastItem?.representedObject = preset.hex ?? ""
        }
        if let color, !color.isEmpty, !favoriteColorPresets.contains(where: { $0.hex?.caseInsensitiveCompare(color) == .orderedSame }) {
            colorPopup.addItem(withTitle: String(localized: "Importée"))
            colorPopup.lastItem?.representedObject = color
        }
        select(colorPopup, value: color)
    }

    private func select(_ popup: NSPopUpButton, value: String?) {
        let wanted = value ?? ""
        guard let item = popup.itemArray.first(where: { ($0.representedObject as? String ?? "") == wanted }) else { return }
        popup.select(item)
    }

    private func folderPath(_ folder: FavoriteFolder) -> String {
        var names = [folder.name]
        var parent = folder.parentId
        var guardCount = 0
        while let id = parent, guardCount < 20, let next = store.folders.first(where: { $0.id == id }) {
            names.insert(next.name, at: 0)
            parent = next.parentId
            guardCount += 1
        }
        return names.joined(separator: " / ")
    }

    private func selectedParentFolderId() -> String? {
        guard selectionChosen, let node = outline.item(atRow: outline.selectedRow) as? FavoriteNode else { return nil }
        if node.isFolder { return node.id }
        return store.favorites.first { $0.id == node.id }?.folderId
    }

    private func setDetailsEnabled(_ enabled: Bool) {
        folderPopup.isEnabled = enabled
        colorPopup.isEnabled = enabled
        uriField.isEnabled = enabled
        userField.isEnabled = enabled
        passwordField.isEnabled = enabled
        passwordClearButton.isEnabled = enabled
        readOnlyBox.isEnabled = enabled
        productionBox.isEnabled = enabled
        sshBox.isEnabled = enabled
        connectButton?.isEnabled = enabled
        testButton?.isEnabled = enabled
        let sshOn = enabled && sshBox.state == .on
        for row in sshRows { row.isHidden = !sshOn }
        sshFolderRow?.isHidden = !sshOn || SSHFolderAccess.coversSSHDirectory
        for control in [sshHostField, sshUserField, sshMongoHostField, sshPortField, sshKeyChooseButton] {
            control.isEnabled = sshOn
        }
        sshKeyClearButton.isEnabled = sshOn && identityFile != nil
        for field in [connectTimeoutField, serverSelectionTimeoutField, socketTimeoutField] {
            field.isEnabled = enabled
        }
        updateTimeoutPlaceholders()
        caChooseButton.isEnabled = enabled
        caClearButton.isEnabled = enabled && caFile != nil
        updateHeader()
    }

    @objc private func headerFieldChanged(_ sender: Any?) {
        updateHeader()
    }

    private func optionalTimeout(_ field: NSTextField, label: String) throws -> Double? {
        let text = trimmed(field)
        if text.isEmpty { return nil }
        guard let value = Double(text), value.isFinite, value > 0 else {
            throw SheetError(message: String(localized: "\(label) : nombre strictement positif requis."), field: field)
        }
        return value
    }

    /// An empty timeout field shows what applies instead: the value of the Settings, else the engine's default
    /// (4 s to connect, 20 s to reach Mongo through an SSH tunnel, no limit otherwise).
    private func updateTimeoutPlaceholders() {
        func placeholder(_ setting: Double?, engineDefault: Double?) -> String {
            if let setting { return String(localized: "\(formatTimeout(setting)) s (réglage)") }
            if let engineDefault { return String(localized: "\(formatTimeout(engineDefault)) s (défaut)") }
            return String(localized: "aucun (défaut)")
        }
        connectTimeoutField.placeholderString = placeholder(AppSettings.connectTimeout, engineDefault: 4)
        serverSelectionTimeoutField.placeholderString = placeholder(
            AppSettings.serverSelectionTimeout, engineDefault: sshBox.state == .on ? 20 : nil
        )
        socketTimeoutField.placeholderString = placeholder(AppSettings.socketTimeout, engineDefault: nil)
    }

    private func formatTimeout(_ value: Double) -> String {
        value.rounded(.towardZero) == value ? String(Int(value)) : String(value)
    }

    private func trimmed(_ field: NSTextField) -> String {
        field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    @objc private func readOnlyChanged(_ sender: Any?) {
        readOnlyTouched = true
    }

    @objc private func sshChanged(_ sender: Any?) {
        guard !folderMode else { return }
        setDetailsEnabled(true)
    }

    @objc private func chooseSSHKey(_ sender: Any?) {
        let panel = NSOpenPanel()
        panel.directoryURL = URL(fileURLWithPath: SSHPaths.directory(), isDirectory: true)
        panel.showsHiddenFiles = true
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.message = String(localized: "Choisir la clé privée SSH")
        panel.prompt = String(localized: "Choisir")
        guard let window else { return }
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let self, let url = panel.url else { return }
            self.showIdentity(file: url.path, bookmark: SSHIdentityAccess.bookmark(for: url))
            self.saveIdentity()
        }
    }

    @objc private func authorizeSSHFolder(_ sender: Any?) {
        SSHFolderAccess.request(on: window) { [weak self] granted in
            guard granted, let self else { return }
            self.sshFolderRow?.isHidden = true
        }
    }

    @objc private func clearSSHKey(_ sender: Any?) {
        showIdentity(file: nil, bookmark: nil)
        saveIdentity()
    }

    /// Choosing or removing a key is kept at once, alone: the stored connection gets the new key and nothing else
    /// of the form, whose other changes stay unsaved. A tunnel not saved yet keeps the key as a change of the form.
    private func saveIdentity() {
        guard !folderMode, let id = editingId, var stored = store.favorites.first(where: { $0.id == id }), stored.ssh != nil
        else { return }
        stored.ssh?.identityFile = identityFile
        stored.ssh?.identityBookmark = identityBookmark
        do {
            try store.upsert(stored, makeLast: false)
        } catch {
            alert(error)
            return
        }
        // The saved state now has this key: the form is compared with that.
        if let slot = Self.identitySlot(in: baseline) { baseline[slot] = identityFile ?? "" }
        refreshDirty()
    }

    private func abbreviated(_ path: String) -> String {
        let home = SSHPaths.realHome
        if path == home { return "~" }
        return path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }

    private func showIdentity(file: String?, bookmark: Data?) {
        identityFile = file?.isEmpty == false ? file : nil
        identityBookmark = identityFile == nil ? nil : bookmark
        if let identityFile {
            sshKeyLabel.stringValue = abbreviated(identityFile)
            sshKeyLabel.textColor = .labelColor
            sshKeyLabel.toolTip = identityFile
        } else {
            sshKeyLabel.stringValue = String(localized: "Aucune clé choisie")
            sshKeyLabel.textColor = .secondaryLabelColor
            sshKeyLabel.toolTip = nil
        }
        sshKeyClearButton.isEnabled = identityFile != nil
    }

    @objc private func chooseCA(_ sender: Any?) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.message = String(localized: "Choisir le certificat CA du serveur (PEM, un seul certificat)")
        panel.prompt = String(localized: "Choisir")
        guard let window else { return }
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let self, let url = panel.url else { return }
            self.showCA(file: url.path, bookmark: SSHIdentityAccess.bookmark(for: url))
        }
    }

    /// Deletes the password kept in the Keychain for the connection shown, after asking (Return keeps it).
    @objc private func clearStoredPassword(_ sender: Any?) {
        guard let id = editingId, !folderMode, let window,
              let favorite = store.favorites.first(where: { $0.id == id }), favorite.hasPassword else { return NSSound.beep() }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "Retirer le mot de passe enregistré de « \(favorite.name) » ?")
        alert.informativeText = String(
            localized: "Il est supprimé du trousseau macOS. Pour vous connecter, il faudra le saisir à nouveau."
        )
        let remove = alert.addButton(withTitle: String(localized: "Retirer"))
        remove.hasDestructiveAction = true
        remove.keyEquivalent = ""
        let cancel = alert.addButton(withTitle: String(localized: "Annuler"))
        cancel.keyEquivalent = "\r"
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn, let self else { return }
            do {
                try self.store.setSecret(id, kind: .password, value: nil)
            } catch {
                self.alert(error)
                return
            }
            guard self.editingId == id, !self.folderMode else { return }
            self.passwordField.placeholderString = ""
            self.passwordClearButton.isHidden = true
        }
    }

    @objc private func clearCA(_ sender: Any?) {
        showCA(file: nil, bookmark: nil)
    }

    private func showCA(file: String?, bookmark: Data?) {
        caFile = file?.isEmpty == false ? file : nil
        caBookmark = caFile == nil ? nil : bookmark
        if let caFile {
            caLabel.stringValue = abbreviated(caFile)
            caLabel.textColor = .labelColor
            caLabel.toolTip = caFile
        } else {
            caLabel.stringValue = String(localized: "Aucun certificat choisi")
            caLabel.textColor = .secondaryLabelColor
            caLabel.toolTip = nil
        }
        caClearButton.isEnabled = caFile != nil
    }

    @objc private func newFolder(_ sender: Any?) {
        guard !isDirty else { return confirmLeaving { [weak self] in self?.newFolder(sender) } }
        let parentId = selectedParentFolderId()
        let alert = NSAlert()
        alert.messageText = String(localized: "Nouveau dossier")
        let create = alert.addButton(withTitle: String(localized: "Créer"))
        create.isEnabled = false
        alert.addButton(withTitle: String(localized: "Annuler"))
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        field.placeholderString = String(localized: "Nom du dossier")
        field.setAccessibilityLabel(String(localized: "Nom du dossier"))
        field.delegate = self
        newFolderField = field
        newFolderCreate = create
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        guard let window else { return }
        alert.window.makeFirstResponder(field)
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn, let self else { return }
            let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { return }
            do {
                let folder = try self.store.addFolder(name: name, parentId: parentId)
                self.reloadTree(select: folder.id, folder: true)
            } catch {
                self.alert(error)
            }
        }
    }

    @objc private func newFavorite(_ sender: Any?) {
        guard sender == nil || !isDirty else { return confirmLeaving { [weak self] in self?.newFavorite(sender) } }
        let parent = selectedParentFolderId()
        folderMode = false
        editingId = nil
        readOnlyTouched = false
        outline.deselectAll(nil)
        nameField.isEnabled = true
        nameField.stringValue = ""
        uriField.stringValue = "mongodb://127.0.0.1:27017"
        userField.stringValue = ""
        passwordField.stringValue = ""
        passwordField.placeholderString = ""
        passwordClearButton.isHidden = true
        readOnlyBox.state = .off
        productionBox.state = .off
        sshBox.state = .off
        sshHostField.stringValue = ""
        sshUserField.stringValue = ""
        sshMongoHostField.stringValue = ""
        sshPortField.stringValue = "27017"
        connectTimeoutField.stringValue = ""
        serverSelectionTimeoutField.stringValue = ""
        socketTimeoutField.stringValue = ""
        showIdentity(file: nil, bookmark: nil)
        showCA(file: nil, bookmark: nil)
        fillPopups(folderId: parent, color: nil)
        showConnectionRows(true)
        setDetailsEnabled(true)
        markClean()
        window?.makeFirstResponder(nameField)
    }

    /// Asks first; Return keeps it (Cancel is the default button).
    @objc private func deleteSelection(_ sender: Any?) {
        guard let id = editingId, let window else { return NSSound.beep() }
        let alert = NSAlert()
        alert.alertStyle = .warning
        if folderMode {
            let name = store.folders.first { $0.id == id }?.name ?? ""
            alert.messageText = String(localized: "Supprimer le dossier « \(name) » ?")
            alert.informativeText = String(localized: "Les connexions et dossiers qu’il contient remontent d’un niveau.")
        } else {
            let favorite = store.favorites.first { $0.id == id }
            let name = favorite?.name ?? trimmed(nameField)
            alert.messageText = String(localized: "Supprimer « \(name) » ?")
            alert.informativeText = favorite?.hasPassword == true
                ? String(localized: "Le mot de passe enregistré sera aussi supprimé.")
                : String(localized: "Cette suppression est définitive.")
        }
        let delete = alert.addButton(withTitle: String(localized: "Supprimer"))
        delete.hasDestructiveAction = true
        delete.keyEquivalent = ""
        let cancel = alert.addButton(withTitle: String(localized: "Annuler"))
        cancel.keyEquivalent = "\r"
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn, let self else { return }
            self.delete(id)
        }
    }

    private func delete(_ id: String) {
        do {
            if folderMode {
                try store.deleteFolder(id)
            } else {
                try store.delete(id)
            }
        } catch {
            alert(error)
            return
        }
        reloadTree(select: store.lastFavorite()?.id, folder: false)
    }

    @objc private func saveFavorite(_ sender: Any?) {
        save()
    }

    /// Saves the shown folder or connection; false when it could not (the reason is shown).
    @discardableResult
    private func save() -> Bool {
        if folderMode {
            guard let id = editingId else { return false }
            let name = trimmed(nameField)
            if name.isEmpty {
                alert(message: String(localized: "Le nom du dossier est requis."))
                return false
            }
            do {
                try store.renameFolder(id, name: name)
            } catch {
                alert(error)
                return false
            }
            reloadTree(select: id, folder: true)
            markClean()
            return true
        }
        do {
            let favorite = try editedFavorite()
            try store.upsert(favorite)
            try writeSecrets(favorite.id)
            editingId = favorite.id
            reloadTree(select: favorite.id, folder: false)
            markClean()
            return true
        } catch {
            alert(error)
            return false
        }
    }

    // MARK: - Unsaved changes

    /// Every value the form shows, as text: equal to `baseline` while nothing changed.
    private func formSnapshot() -> [String] {
        let fields = [nameField, uriField, userField, passwordField, sshHostField, sshUserField, sshMongoHostField, sshPortField,
                      connectTimeoutField, serverSelectionTimeoutField, socketTimeoutField].map(\.stringValue)
        let flags = [readOnlyBox, productionBox, sshBox].map { $0.state == .on ? "1" : "0" }
        let popups = [folderPopup, colorPopup].map { ($0.selectedItem?.representedObject as? String) ?? "" }
        return fields + flags + popups + [identityFile ?? "", caFile ?? "", folderMode ? "folder" : "favorite", editingId ?? ""]
    }

    /// Where the SSH key sits in a snapshot (fourth from the end).
    private static func identitySlot(in snapshot: [String]) -> Int? {
        snapshot.count >= 4 ? snapshot.count - 4 : nil
    }

    private var isDirty: Bool { !baseline.isEmpty && formSnapshot() != baseline }

    private func markClean() {
        baseline = formSnapshot()
        refreshDirty()
    }

    /// Unsaved changes make Save the blue button (Return saves) and show a note beside it.
    private func refreshDirty() {
        let dirty = isDirty
        guard dirty == unsavedLabel.isHidden else { return }
        unsavedLabel.isHidden = !dirty
        saveButton?.keyEquivalent = dirty ? "\r" : ""
        saveButton?.font = .systemFont(ofSize: dirty ? 13 : 12, weight: dirty ? .semibold : .regular)
        connectButton?.keyEquivalent = dirty ? "" : "\r"
        connectButton?.font = .systemFont(ofSize: 13, weight: dirty ? .regular : .semibold)
        (window as? ReturnSheetWindow)?.returnButton = dirty ? saveButton : connectButton
        window?.isDocumentEdited = dirty
    }

    /// Before leaving the shown connection with unsaved changes: save, discard, or stay.
    private func confirmLeaving(then proceed: @escaping () -> Void, cancelled: @escaping () -> Void = {}) {
        guard isDirty, let window else { return proceed() }
        let alert = NSAlert()
        let name = trimmed(nameField)
        alert.messageText = name.isEmpty
            ? String(localized: "Enregistrer les modifications ?")
            : String(localized: "Enregistrer les modifications de « \(name) » ?")
        alert.informativeText = String(localized: "Sinon, elles seront perdues.")
        alert.addButton(withTitle: String(localized: "Enregistrer"))
        alert.addButton(withTitle: String(localized: "Ne pas enregistrer"))
        alert.addButton(withTitle: String(localized: "Annuler"))
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self else { return }
            switch response {
            case .alertFirstButtonReturn:
                if self.save() { proceed() } else { cancelled() }
            case .alertSecondButtonReturn:
                self.baseline = []
                self.refreshDirty()
                proceed()
            default:
                cancelled()
            }
        }
    }

    /// Return or double-click on a connection in the list connects it; on a folder it opens or closes it.
    @objc private func connectFromList(_ sender: Any?) {
        let row = sender == nil ? outline.selectedRow : outline.clickedRow
        guard row >= 0, let item = outline.item(atRow: row) else { return }
        if outline.isExpandable(item) {
            if outline.isItemExpanded(item) { outline.collapseItem(item) } else { outline.expandItem(item) }
            return
        }
        guard !folderMode else { return }
        connectFavorite(sender)
    }

    @objc private func connectFavorite(_ sender: Any?) {
        guard !folderMode else { return }
        // Unsaved changes go with the connection: once it succeeds, the window saves them (MainWindow.openConnection).
        do {
            let favorite = try editedFavorite()
            if store.contains(favorite.id) {
                try writeSecrets(favorite.id)
            }
            let secrets = resolvedSecrets(for: favorite.id)
            // Nothing of the form is reset: a failed connection shows it again as it was (presentAgain).
            if let window, let parent = window.sheetParent {
                parent.endSheet(window)
            }
            lastConnectingId = favorite.id
            onConnect?(favorite, secrets)
        } catch {
            alert(error)
        }
    }

    /// Runs the steps with the form's values, saved or not; nothing is written, not even the password.
    /// Without SSH the steps open as a sheet at once. With SSH, the prompts (folder, key, passphrase) come first on
    /// this window, so the sheet opens with the first step; meanwhile « Test en cours… » shows beside the buttons.
    @objc private func testConnection(_ sender: Any?) {
        guard !folderMode, let window else { return }
        do {
            let favorite = try editedFavorite()
            let secrets = resolvedSecrets(for: favorite.id)
            let panel = ConnectionTestPanel()
            var shown = false
            let showPanel = { [weak self] in
                guard !shown, let self else { return }
                shown = true
                self.testPanel = panel
                window.beginSheet(panel.window) { [weak self] _ in
                    if self?.testPanel === panel { self?.testPanel = nil }
                }
            }
            testButton?.isEnabled = false
            showTesting(true)
            if favorite.ssh == nil { showPanel() }
            onTest?(favorite, secrets, { step in
                showPanel()
                var step = step
                // A changed host key is shown in full, like when connecting: the row only names it.
                if let message = step["message"] as? String, message.hasPrefix(SSHHostKeyVerifier.changedTitle) {
                    step["message"] = SSHHostKeyVerifier.changedTitle
                    KnownHosts.showRefusal(message, on: panel.window)
                }
                panel.update(step)
            }, { [weak self] error in
                guard let self else { return }
                self.testButton?.isEnabled = !self.folderMode
                self.showTesting(false)
                if shown {
                    panel.finish(error: error)
                } else if let error {
                    self.alert(error)
                }
            })
        } catch {
            alert(error)
        }
    }

    private func showTesting(_ running: Bool) {
        testingLabel.isHidden = !running
        if running { testingSpinner.startAnimation(nil) } else { testingSpinner.stopAnimation(nil) }
    }

    @objc private func importConnections(_ sender: Any?) {
        guard !isDirty else { return confirmLeaving { [weak self] in self?.importConnections(sender) } }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.message = String(localized: "Choisir un fichier de connexions à importer")
        panel.prompt = String(localized: "Importer")
        guard let window else { return }
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let self, let url = panel.url else { return }
            do {
                let text = try String(contentsOf: url, encoding: .utf8)
                let result = try ConnectionImport.parse(text)
                let items = result.connections
                let before = Dictionary(self.store.favorites.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                _ = try self.store.importConnections(items)
                // The import rewrites what it finds: a connection kept read-only or colored by hand stays so.
                for favorite in self.store.favorites {
                    guard let previous = before[favorite.id] else { continue }
                    var kept = favorite
                    kept.readOnly = previous.readOnly || favorite.readOnly
                    if let color = previous.color, !color.isEmpty { kept.color = color }
                    if kept.readOnly != favorite.readOnly || kept.color != favorite.color {
                        try self.store.upsert(kept, makeLast: false)
                    }
                }
                let added = self.store.favorites.filter { before[$0.id] == nil }
                let updated = max(0, items.count - added.count)
                // On the first connection brought in: a new one, else the first one of the file.
                let first = added.first ?? items.first.flatMap { item in self.store.favorites.first { $0.name == item.name } }
                self.reloadTree(select: first?.id, folder: false)
                var parts: [String] = []
                if added.count == 1 {
                    parts.append(String(localized: "1 connexion ajoutée"))
                } else if added.count > 1 {
                    let count = added.count
                    parts.append(String(localized: "\(count) connexions ajoutées"))
                }
                if updated == 1 {
                    parts.append(String(localized: "1 connexion mise à jour"))
                } else if updated > 1 {
                    parts.append(String(localized: "\(updated) connexions mises à jour"))
                }
                let format = result.format.label
                var message = parts.isEmpty
                    ? String(localized: "Aucune connexion trouvée dans le fichier (\(format)).")
                    : parts.joined(separator: ", ") + " (\(format))."
                let needKey = items.filter(\.sshPasswordOnly).map(\.name)
                if !needKey.isEmpty {
                    let shown = needKey.prefix(10).joined(separator: ", ") + (needKey.count > 10 ? "…" : "")
                    let needKeyCount = needKey.count
                    message += "\n\n" + String(localized: "\(needKeyCount) utilisaient un mot de passe SSH, qui n’est plus pris en charge : choisissez une clé SSH pour chacune (\(shown)).")
                }
                if result.encryptedSecrets > 0 {
                    let encrypted = result.encryptedSecrets
                    message += "\n\n" + String(localized: "\(encrypted) mots de passe étaient chiffrés dans l’export et n’ont pas été importés : saisissez-les dans chaque connexion.")
                }
                if !result.sshPorts.isEmpty {
                    let ports = result.sshPorts.joined(separator: ", ")
                    message += "\n\n" + String(localized: "Port SSH différent de 22 (\(ports)) : déclarez-le avec Port dans ~/.ssh/config.")
                }
                self.alert(title: String(localized: "Import terminé"), message: message)
            } catch {
                self.alert(error)
            }
        }
    }

    @objc private func closeSheet(_ sender: Any?) {
        guard let window, let parent = window.sheetParent else { return }
        confirmLeaving { parent.endSheet(window) }
    }

    /// Shows the error; a field at fault gets the focus once the alert is closed.
    private func alert(_ error: Error) {
        let field = (error as? SheetError)?.field
        alert(message: error.localizedDescription) { [weak self] in
            guard let field, !field.isHiddenOrHasHiddenAncestor else { return }
            self?.window?.makeFirstResponder(field)
        }
    }

    private func alert(message: String, then done: (() -> Void)? = nil) {
        guard let window else { return }
        let alert = NSAlert()
        alert.messageText = message
        alert.beginSheetModal(for: window) { _ in done?() }
    }

    /// A short title, and the details below it.
    private func alert(title: String, message: String) {
        guard let window else { return }
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.beginSheetModal(for: window)
    }

    private func label(_ title: String) -> NSTextField {
        let field = NSTextField(labelWithString: title)
        field.alignment = .right
        field.font = .systemFont(ofSize: 13, weight: .medium)
        field.textColor = .secondaryLabelColor
        field.setContentHuggingPriority(.required, for: .horizontal)
        return field
    }

    /// A section of the form: a symbol, a title, and a rule running to the right edge.
    private func sectionTitle(_ title: String, symbol: String) -> NSView {
        let image = NSImageView(image: NSImage(systemSymbolName: symbol, accessibilityDescription: nil) ?? NSImage())
        image.symbolConfiguration = .init(pointSize: 12, weight: .semibold)
        image.contentTintColor = .secondaryLabelColor
        let text = NSTextField(labelWithString: title.uppercased())
        text.font = .systemFont(ofSize: 11, weight: .bold)
        text.textColor = .secondaryLabelColor
        let rule = NSBox()
        rule.boxType = .separator
        let row = NSStackView(views: [image, text, rule])
        row.spacing = 6
        row.alignment = .centerY
        return row
    }

    private func smallButton(_ symbol: String, _ tip: String, _ action: Selector) -> NSButton {
        let button = NSButton(image: NSImage(systemSymbolName: symbol, accessibilityDescription: tip) ?? NSImage(), target: self, action: action)
        button.bezelStyle = .accessoryBarAction
        button.toolTip = tip
        button.setAccessibilityLabel(tip)
        return button
    }

    /// The header shows the name, where it points, and the production mark, as typed.
    private func updateHeader() {
        if folderMode {
            headerIcon.image = NSImage(systemSymbolName: "folder.fill", accessibilityDescription: nil)
            headerIcon.contentTintColor = .secondaryLabelColor
            headerTitle.stringValue = nameField.stringValue.isEmpty ? String(localized: "Dossier") : nameField.stringValue
            headerDetail.stringValue = String(localized: "Dossier de connexions")
            headerBadge.isHidden = true
            return
        }
        let color = favoriteColor(colorPopup.selectedItem?.representedObject as? String)
        headerIcon.image = NSImage(systemSymbolName: "server.rack", accessibilityDescription: nil)
        headerIcon.contentTintColor = color ?? .controlAccentColor
        headerTitle.stringValue = nameField.stringValue.isEmpty
            ? (editingId == nil ? String(localized: "Nouvelle connexion") : String(localized: "Sans nom")) : nameField.stringValue
        var draft = Favorite(id: "", name: "", uri: uriField.stringValue, user: "", readOnly: false)
        if sshBox.state == .on { draft.ssh = SSHTunnel(host: sshHostField.stringValue, user: "", mongoHost: "", mongoPort: 27017) }
        headerDetail.stringValue = favoriteSummary(draft)
        headerBadge.isHidden = productionBox.state != .on
    }

    private func button(_ title: String, _ action: Selector) -> NSButton {
        let button = NSButton(title: title, target: self, action: action)
        button.bezelStyle = .rounded
        button.font = .systemFont(ofSize: 12, weight: .regular)
        return button
    }
}

/// A row of the connections list: a folder, or a connection with its color and production mark.
final class FavoriteRowView: NSTableCellView {
    private let icon = NSImageView()
    private let name = NSTextField(labelWithString: "")
    private let badge = NSTextField(labelWithString: String(localized: "PROD"))

    init() {
        super.init(frame: .zero)
        icon.symbolConfiguration = .init(pointSize: 12, weight: .medium)
        icon.setContentHuggingPriority(.required, for: .horizontal)
        name.lineBreakMode = .byTruncatingTail
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        badge.font = .systemFont(ofSize: 8.5, weight: .heavy)
        badge.textColor = .white
        badge.drawsBackground = true
        badge.backgroundColor = .systemRed
        badge.wantsLayer = true
        badge.layer?.cornerRadius = 2.5
        badge.layer?.masksToBounds = true
        badge.setContentHuggingPriority(.required, for: .horizontal)
        let row = NSStackView(views: [icon, name, badge])
        row.spacing = 6
        row.alignment = .centerY
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        textField = name
        imageView = icon
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            row.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -6),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 18),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func show(folder title: String) {
        icon.image = NSImage(systemSymbolName: "folder.fill", accessibilityDescription: nil)
        icon.contentTintColor = NSColor(srgbRed: 0.36, green: 0.62, blue: 0.95, alpha: 1)
        name.stringValue = title
        name.font = .systemFont(ofSize: 12.5, weight: .semibold)
        badge.isHidden = true
    }

    func show(favorite: Favorite) {
        icon.image = NSImage(systemSymbolName: favorite.ssh == nil ? "server.rack" : "lock.shield.fill", accessibilityDescription: nil)
        icon.contentTintColor = favoriteColor(favorite.color) ?? .secondaryLabelColor
        name.stringValue = favorite.name
        name.font = .systemFont(ofSize: 13, weight: .regular)
        badge.isHidden = !favorite.production
        toolTip = favoriteSummary(favorite)
    }
}

let favoriteColorPresets: [(title: String, hex: String?)] = [
    (String(localized: "Aucune"), nil),
    (String(localized: "Rouge"), "D64545"),
    (String(localized: "Orange"), "E08A1E"),
    (String(localized: "Vert"), "2E8B57"),
    (String(localized: "Bleu"), "3A7BD5"),
    (String(localized: "Violet"), "7A5AF5"),
]

func favoriteColor(_ hex: String?) -> NSColor? {
    guard let hex, hex.count == 6, let value = UInt32(hex, radix: 16) else { return nil }
    return NSColor(
        srgbRed: CGFloat((value >> 16) & 0xFF) / 255,
        green: CGFloat((value >> 8) & 0xFF) / 255,
        blue: CGFloat(value & 0xFF) / 255,
        alpha: 1
    )
}
