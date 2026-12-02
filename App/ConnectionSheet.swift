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
private final class ConnectionTestPanel: NSObject {
    let window: NSWindow
    private let list = NSStackView()
    private let content = NSView()
    private var rows: [String: TestStepRow] = [:]

    override init() {
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 120),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        super.init()
        window.title = String(localized: "Test de connexion")
        list.orientation = .vertical
        list.alignment = .leading
        list.spacing = 8
        let close = NSButton(title: String(localized: "Fermer"), target: self, action: #selector(closePanel(_:)))
        close.bezelStyle = .rounded
        close.keyEquivalent = "\r"
        for view in [list, close] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }
        NSLayoutConstraint.activate([
            content.widthAnchor.constraint(equalToConstant: 480),
            list.topAnchor.constraint(equalTo: content.topAnchor, constant: 16),
            list.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            list.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor, constant: -16),
            close.topAnchor.constraint(equalTo: list.bottomAnchor, constant: 16),
            close.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            close.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -16),
        ])
        window.contentView = content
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
        parent.beginSheet(window!) { [weak self] _ in
            self?.onDismiss?()
        }
    }

    /// Opens on a new favorite. On first launch it is named, so a local MongoDB connects in one more click.
    func presentNew(on parent: NSWindow) {
        present(on: parent)
        newFavorite(nil)
        if store.favorites.isEmpty { nameField.stringValue = String(localized: "Local") }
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
        let caRow = NSStackView(views: [caLabel, caChooseButton, caClearButton])
        caRow.spacing = 8
        showCA(file: nil, bookmark: nil)

        nameField.delegate = self
        sshHostField.delegate = self
        nameField.font = .systemFont(ofSize: 14, weight: .medium)
        sshBox.title = String(localized: "Passer par un tunnel SSH")
        let grid = NSGridView(views: [
            [label(String(localized: "Nom")), nameField],
            [label(String(localized: "Dossier")), folderPopup],
            [label(String(localized: "Couleur")), colorPopup],
            [label(String(localized: "URI")), uriField],
            [label(String(localized: "Utilisateur")), userField],
            [label(String(localized: "Mot de passe")), passwordField],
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
        for row in [7, 15] {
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
        sshRows = (9...13).map { grid.row(at: $0) }
        sshFolderRow = grid.row(at: 14)
        for field in [connectTimeoutField, serverSelectionTimeoutField, socketTimeoutField] {
            field.placeholderString = String(localized: "défaut")
        }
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
        let deleteButton = smallButton("minus", String(localized: "Supprimer"), #selector(deleteSelection(_:)))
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
        let actions = NSStackView(views: [importButton, NSView(), unsavedLabel, testConnectionButton, saveButton, closeButton, connect])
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
        passwordField.stringValue = ""
        showIdentity(file: nil, bookmark: nil)
        showCA(file: nil, bookmark: nil)
        setDetailsEnabled(false)
        markClean()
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
        setDetailsEnabled(true)
        markClean()
    }

    private func editedFavorite() throws -> Favorite {
        let name = trimmed(nameField)
        if name.isEmpty || trimmed(uriField).isEmpty { throw SheetError(message: String(localized: "Le nom et l’URI sont requis.")) }
        // Typed, not pasted: the password still must not stay in the stored URI.
        try moveCredentialsOutOfURI()
        let uri = trimmed(uriField)
        var ssh: SSHTunnel?
        if sshBox.state == .on {
            let host = trimmed(sshHostField)
            let mongoHost = trimmed(sshMongoHostField)
            if host.isEmpty || mongoHost.isEmpty {
                throw SheetError(message: String(localized: "L’hôte SSH et l’hôte Mongo sont requis."))
            }
            guard let port = Int(trimmed(sshPortField)), (1...65535).contains(port) else {
                throw SheetError(message: String(localized: "Port Mongo invalide."))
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
        guard let node = outline.item(atRow: outline.selectedRow) as? FavoriteNode else { return nil }
        if node.isFolder { return node.id }
        return store.favorites.first { $0.id == node.id }?.folderId
    }

    private func setDetailsEnabled(_ enabled: Bool) {
        folderPopup.isEnabled = enabled
        colorPopup.isEnabled = enabled
        uriField.isEnabled = enabled
        userField.isEnabled = enabled
        passwordField.isEnabled = enabled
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
            throw SheetError(message: String(localized: "\(label) : nombre strictement positif requis."))
        }
        return value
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

    private func saveIdentity() {
        guard !folderMode, let id = editingId, store.contains(id), let favorite = try? editedFavorite() else { return }
        do {
            try store.upsert(favorite, makeLast: false)
        } catch {
            alert(error)
        }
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
        alert.addButton(withTitle: String(localized: "Créer"))
        alert.addButton(withTitle: String(localized: "Annuler"))
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        alert.accessoryView = field
        guard let window else { return }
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
        setDetailsEnabled(true)
        markClean()
    }

    @objc private func deleteSelection(_ sender: Any?) {
        guard let id = editingId else { return }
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
    private func confirmLeaving(then proceed: @escaping () -> Void) {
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
                if self.save() { proceed() }
            case .alertSecondButtonReturn:
                self.baseline = []
                self.refreshDirty()
                proceed()
            default:
                break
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
            if let window, let parent = window.sheetParent {
                parent.endSheet(window)
            }
            onConnect?(favorite, secrets)
        } catch {
            alert(error)
        }
    }

    /// Runs the steps with the form's values, saved or not; nothing is written, not even the password.
    /// The steps open as a sheet once the SSH prompts (key, passphrase) are over, so that those get the window first.
    @objc private func testConnection(_ sender: Any?) {
        guard !folderMode, let window else { return }
        do {
            let favorite = try editedFavorite()
            let secrets = resolvedSecrets(for: favorite.id)
            var panel: ConnectionTestPanel?
            testButton?.isEnabled = false
            onTest?(favorite, secrets, { step in
                let current = panel ?? ConnectionTestPanel()
                if panel == nil {
                    panel = current
                    window.beginSheet(current.window)
                }
                var step = step
                // A changed host key is shown in full, like when connecting: the row only names it.
                if let message = step["message"] as? String, message.hasPrefix(SSHHostKeyVerifier.changedTitle) {
                    step["message"] = SSHHostKeyVerifier.changedTitle
                    KnownHosts.showRefusal(message, on: current.window)
                }
                current.update(step)
            }, { [weak self] error in
                self?.testButton?.isEnabled = true
                if let error { self?.alert(error) }
            })
        } catch {
            alert(error)
        }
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
                let count = try self.store.importConnections(items)
                if let folder = self.store.folders.first {
                    self.reloadTree(select: folder.id, folder: true)
                } else {
                    self.reloadTree(select: nil, folder: false)
                }
                let format = result.format.label
                var message = count > 1
                    ? String(localized: "\(count) connexions importées (\(format)).")
                    : String(localized: "\(count) connexion importée (\(format)).")
                let needKey = items.filter(\.sshPasswordOnly).map(\.name)
                if !needKey.isEmpty {
                    let shown = needKey.prefix(10).joined(separator: ", ") + (needKey.count > 10 ? "…" : "")
                    let needKeyCount = needKey.count
                    message += "\n\n" + String(localized: "\(needKeyCount) utilisaient un mot de passe SSH, qui n’est plus pris en charge : choisis une clé SSH pour chacune (\(shown)).")
                }
                if result.encryptedSecrets > 0 {
                    let encrypted = result.encryptedSecrets
                    message += "\n\n" + String(localized: "\(encrypted) mots de passe étaient chiffrés dans l’export et n’ont pas été importés : saisis-les dans chaque connexion.")
                }
                if !result.sshPorts.isEmpty {
                    let ports = result.sshPorts.joined(separator: ", ")
                    message += "\n\n" + String(localized: "Port SSH différent de 22 (\(ports)) : déclare-le avec Port dans ~/.ssh/config.")
                }
                self.alert(message: message)
            } catch {
                self.alert(error)
            }
        }
    }

    @objc private func closeSheet(_ sender: Any?) {
        guard let window, let parent = window.sheetParent else { return }
        confirmLeaving { parent.endSheet(window) }
    }

    private func alert(_ error: Error) {
        alert(message: error.localizedDescription)
    }

    private func alert(message: String) {
        let alert = NSAlert()
        alert.messageText = message
        alert.beginSheetModal(for: window!)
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
