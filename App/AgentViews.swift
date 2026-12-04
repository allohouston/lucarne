import AppKit
import Engine

// MARK: - Toolbar button

/// « ● MCP » in the toolbar: a click on the label turns the server on or off, the arrow opens its menu. The dot is
/// grey when off, green when on, orange while the user is asked, red on an error; it pulses while an agent reads.
final class MCPToolbarControl: NSSegmentedControl {
    private var pulse: Timer?
    private var dim = false

    convenience init() {
        self.init(frame: .zero)
        segmentCount = 2
        trackingMode = .momentary
        segmentStyle = .texturedRounded
        setWidth(16, forSegment: 1)
        setShowsMenuIndicator(true, forSegment: 1)
        target = self
        action = #selector(clicked(_:))
        update()
    }

    /// Segment 1 only opens its menu; a click anywhere else is the switch (a momentary control may report no segment).
    @objc private func clicked(_ sender: NSSegmentedControl) {
        if sender.selectedSegment != 1 { MCPController.shared.toggle() }
    }

    func update() {
        let controller = MCPController.shared
        let sessions = controller.sessions.count
        setLabel(controller.isOn && sessions > 0 ? "MCP · \(sessions)" : "MCP", forSegment: 0)
        setImage(Self.dot(color(), filled: controller.state != .off, dimmed: dim && controller.isReading), forSegment: 0)
        setImageScaling(.scaleNone, forSegment: 0)
        setMenu(controller.makeMenu(includeSettings: true), forSegment: 1)
        toolTip = controller.summary
        setAccessibilityLabel(controller.summary)
        setToolTip(controller.isOn ? String(localized: "Éteindre le serveur MCP (⌥⌘M)") : String(localized: "Allumer le serveur MCP (⌥⌘M)"), forSegment: 0)
        if controller.isReading, pulse == nil {
            pulse = Timer.scheduledTimer(withTimeInterval: 0.6, repeats: true) { [weak self] _ in
                guard let self else { return }
                self.dim.toggle()
                self.setImage(Self.dot(self.color(), filled: true, dimmed: self.dim), forSegment: 0)
            }
        } else if !controller.isReading, let pulse {
            pulse.invalidate()
            self.pulse = nil
            dim = false
        }
    }

    private func color() -> NSColor {
        let controller = MCPController.shared
        switch controller.state {
        case .off: return .secondaryLabelColor
        case .failed: return .systemRed
        case .on: return controller.pending > 0 ? .systemOrange : .systemGreen
        }
    }

    static func dot(_ color: NSColor, filled: Bool, dimmed: Bool = false) -> NSImage {
        NSImage(size: NSSize(width: 10, height: 10), flipped: false) { rect in
            let path = NSBezierPath(ovalIn: rect.insetBy(dx: 1, dy: 1))
            let shown = dimmed ? color.withAlphaComponent(0.35) : color
            if filled {
                shown.setFill()
                path.fill()
            } else {
                shown.setStroke()
                path.lineWidth = 1.2
                path.stroke()
            }
            return true
        }
    }
}

// MARK: - Settings › Agents (MCP)

final class AgentSettingsView: NSView, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate {
    /// Asks the main window to choose the collections of a connection.
    var onEditExposure: (String) -> Void = { _ in }

    private let toggle = NSSwitch()
    private let state = NSTextField(labelWithString: "")
    private let portField = NSTextField()
    private let launchBox = NSButton(checkboxWithTitle: String(localized: "Allumer au lancement de Lucarne"), target: nil, action: nil)
    private let menuBarBox = NSButton(checkboxWithTitle: String(localized: "Afficher dans la barre des menus"), target: nil, action: nil)
    private let defaultLimitField = NSTextField()
    private let maxLimitField = NSTextField()
    private let timeoutField = NSTextField()
    private let message = NSTextField(labelWithString: "")
    private let clientsTable = NSTableView()
    private let connectionsTable = NSTableView()
    private let revokeButton = NSButton(title: String(localized: "Révoquer"), target: nil, action: nil)
    private let chooseButton = NSButton(title: String(localized: "Choisir les collections…"), target: nil, action: nil)
    private var clients: [AgentClient] = []
    private var favorites: [Favorite] = []

    init() {
        super.init(frame: .zero)
        toggle.target = self
        toggle.action = #selector(toggled(_:))
        toggle.setAccessibilityLabel(String(localized: "Serveur MCP activé"))
        state.font = .systemFont(ofSize: 12)
        state.textColor = .secondaryLabelColor
        let switchRow = NSStackView(views: [Self.bold(String(localized: "Serveur MCP")), toggle, state])
        switchRow.spacing = 10

        let intro = Self.help(String(localized: "Donne aux agents (Claude Code, Cursor, Claude Desktop…) un accès en lecture seule aux collections que vous cochez, à travers les connexions et tunnels SSH ouverts dans Lucarne. Aucune écriture n’est possible ; les URI et mots de passe ne sortent jamais de Lucarne. Ce que vous exposez, et à quel modèle, relève de votre responsabilité."))

        portField.placeholderString = String(AgentSettings.defaultPort)
        portField.stringValue = UserDefaults.standard.object(forKey: AgentSettings.portKey) != nil ? String(AgentSettings.port) : ""
        portField.setAccessibilityLabel(String(localized: "Port"))
        let limits = AgentSettings.limits
        defaultLimitField.placeholderString = String(AgentLimits().defaultLimit)
        maxLimitField.placeholderString = String(AgentLimits().maxLimit)
        timeoutField.placeholderString = String(AgentLimits().maxTimeMS / 1000)
        if UserDefaults.standard.object(forKey: AgentSettings.defaultLimitKey) != nil { defaultLimitField.stringValue = String(limits.defaultLimit) }
        if UserDefaults.standard.object(forKey: AgentSettings.maxLimitKey) != nil { maxLimitField.stringValue = String(limits.maxLimit) }
        if UserDefaults.standard.object(forKey: AgentSettings.timeoutKey) != nil { timeoutField.stringValue = String(limits.maxTimeMS / 1000) }
        defaultLimitField.setAccessibilityLabel(String(localized: "Documents par défaut"))
        maxLimitField.setAccessibilityLabel(String(localized: "Documents au maximum"))
        timeoutField.setAccessibilityLabel(String(localized: "Durée maximale d’une requête, en secondes"))
        for field in [portField, defaultLimitField, maxLimitField, timeoutField] {
            field.delegate = self
            field.widthAnchor.constraint(equalToConstant: 80).isActive = true
        }
        launchBox.state = AgentSettings.startAtLaunch ? .on : .off
        launchBox.target = self
        launchBox.action = #selector(launchChanged(_:))
        menuBarBox.state = AgentSettings.showsInMenuBar ? .on : .off
        menuBarBox.target = self
        menuBarBox.action = #selector(menuBarChanged(_:))

        let grid = NSGridView(views: [
            [Self.label(String(localized: "Port (127.0.0.1)")), portField],
            [NSGridCell.emptyContentView, launchBox],
            [NSGridCell.emptyContentView, menuBarBox],
            [Self.label(String(localized: "Documents par défaut")), defaultLimitField],
            [Self.label(String(localized: "Documents au maximum")), maxLimitField],
            [Self.label(String(localized: "Durée maximale (s)")), timeoutField],
        ])
        grid.column(at: 0).xPlacement = .trailing
        grid.rowSpacing = 6
        grid.columnSpacing = 10
        message.textColor = .systemRed
        message.font = .systemFont(ofSize: 11)

        // Clients
        Self.setUp(clientsTable, columns: [
            ("name", String(localized: "Client"), 200), ("created", String(localized: "Créé le"), 120), ("used", String(localized: "Dernier accès"), 120),
        ])
        clientsTable.dataSource = self
        clientsTable.delegate = self
        clientsTable.setAccessibilityLabel(String(localized: "Clients autorisés"))
        let newClient = NSButton(title: String(localized: "Nouveau client…"), target: self, action: #selector(newClient(_:)))
        revokeButton.target = self
        revokeButton.action = #selector(revoke(_:))
        let clientButtons = NSStackView(views: [newClient, revokeButton])

        // Connections
        Self.setUp(connectionsTable, columns: [
            ("name", String(localized: "Connexion"), 240), ("exposed", String(localized: "Exposé aux agents"), 200),
        ])
        connectionsTable.dataSource = self
        connectionsTable.delegate = self
        connectionsTable.doubleAction = #selector(choose(_:))
        connectionsTable.target = self
        connectionsTable.setAccessibilityLabel(String(localized: "Connexions exposées aux agents"))
        chooseButton.target = self
        chooseButton.action = #selector(choose(_:))

        let stack = NSStackView(views: [
            switchRow, intro, grid, message,
            Self.bold(String(localized: "Clients autorisés")),
            Self.help(String(localized: "Chaque client reçoit son propre jeton, montré une seule fois. Révoquer un client coupe ses sessions.")),
            Self.scroll(clientsTable, height: 90), clientButtons,
            Self.bold(String(localized: "Collections exposées")),
            Self.help(String(localized: "Rien n’est visible par défaut. Une collection créée plus tard reste cachée tant que vous ne l’avez pas cochée.")),
            Self.scroll(connectionsTable, height: 120), chooseButton,
        ])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 16),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -16),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -20),
            intro.widthAnchor.constraint(equalToConstant: 520),
        ])
        for view in stack.arrangedSubviews where view is NSScrollView {
            view.widthAnchor.constraint(equalToConstant: 520).isActive = true
        }
        NotificationCenter.default.addObserver(self, selector: #selector(reload), name: .agentsChanged, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(reload), name: .agentExposureChanged, object: nil)
        reload()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    @objc func reload() {
        let controller = MCPController.shared
        toggle.state = controller.isOn ? .on : .off
        switch controller.state {
        case .off: state.stringValue = String(localized: "Éteint")
        case .on: state.stringValue = String(localized: "Activé sur http://127.0.0.1:\(String(controller.port))/mcp")
        case .failed(let text): state.stringValue = String(localized: "Erreur : \(text)")
        }
        state.textColor = { if case .failed = controller.state { return .systemRed } else { return .secondaryLabelColor } }()
        clients = AgentClients.shared.all
        favorites = MCPController.shared.window?.agentFavorites ?? []
        clientsTable.reloadData()
        connectionsTable.reloadData()
        revokeButton.isEnabled = clientsTable.selectedRow >= 0
        chooseButton.isEnabled = connectionsTable.selectedRow >= 0
    }

    @objc private func toggled(_ sender: NSSwitch) {
        MCPController.shared.setEnabled(sender.state == .on)
    }

    @objc private func launchChanged(_ sender: NSButton) {
        AgentSettings.startAtLaunch = sender.state == .on
    }

    @objc private func menuBarChanged(_ sender: NSButton) {
        AgentSettings.showsInMenuBar = sender.state == .on
        MCPController.shared.updateStatusItem()
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        guard let field = obj.object as? NSTextField else { return }
        let text = field.stringValue.trimmingCharacters(in: .whitespaces)
        let key: String
        let range: ClosedRange<Int>
        switch field {
        case portField: (key, range) = (AgentSettings.portKey, AgentSettings.ports)
        case defaultLimitField: (key, range) = (AgentSettings.defaultLimitKey, 1 ... 1_000)
        case maxLimitField: (key, range) = (AgentSettings.maxLimitKey, 1 ... 1_000)
        default: (key, range) = (AgentSettings.timeoutKey, 1 ... 120)
        }
        if text.isEmpty {
            UserDefaults.standard.removeObject(forKey: key)
        } else if let value = Int(text), range.contains(value) {
            UserDefaults.standard.set(value, forKey: key)
        } else {
            message.stringValue = String(localized: "Valeur hors limites : entre \(range.lowerBound) et \(range.upperBound).")
            field.stringValue = UserDefaults.standard.object(forKey: key).map { "\($0)" } ?? ""
            return
        }
        message.stringValue = ""
        if field === portField, MCPController.shared.state != .off, MCPController.shared.port != AgentSettings.port {
            MCPController.shared.restart()
        }
    }

    @objc private func newClient(_ sender: Any?) {
        guard let window else { return }
        let alert = NSAlert()
        alert.messageText = String(localized: "Nouveau client MCP")
        alert.informativeText = String(localized: "Un nom pour le reconnaître dans le journal et les demandes d’accès, par exemple « Claude Code de Victor ».")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        field.placeholderString = "Claude Code"
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        alert.addButton(withTitle: String(localized: "Créer"))
        alert.addButton(withTitle: String(localized: "Annuler"))
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            let name = field.stringValue.trimmingCharacters(in: .whitespaces)
            let (_, token) = AgentClients.shared.create(name: name.isEmpty ? "Claude Code" : name)
            self?.reload()
            DispatchQueue.main.async { AgentTokenSheet.show(token: token, on: window) }
        }
    }

    @objc private func revoke(_ sender: Any?) {
        guard clients.indices.contains(clientsTable.selectedRow), let window else { return }
        let client = clients[clientsTable.selectedRow]
        let alert = NSAlert()
        alert.messageText = String(localized: "Révoquer « \(client.name) » ?")
        alert.informativeText = String(localized: "Ses sessions sont coupées et son jeton ne marche plus. Il faudra en créer un nouveau.")
        alert.addButton(withTitle: String(localized: "Révoquer"))
        alert.addButton(withTitle: String(localized: "Annuler"))
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            AgentClients.shared.revoke(client.id)
            for session in MCPController.shared.sessions where session.client == client.name {
                MCPController.shared.endSession(session.id)
            }
            self?.reload()
        }
    }

    @objc private func choose(_ sender: Any?) {
        guard favorites.indices.contains(connectionsTable.selectedRow) else { return }
        onEditExposure(favorites[connectionsTable.selectedRow].id)
    }

    // MARK: Tables

    func numberOfRows(in tableView: NSTableView) -> Int {
        tableView === clientsTable ? clients.count : favorites.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let column = tableColumn?.identifier.rawValue ?? ""
        let cell = reusedCell(in: tableView, identifier: "agents." + column)
        let text: String
        if tableView === clientsTable {
            let client = clients[row]
            switch column {
            case "name": text = client.name
            case "created": text = client.created.formatted(date: .abbreviated, time: .omitted)
            default: text = client.lastUsed?.formatted(date: .abbreviated, time: .shortened) ?? String(localized: "jamais")
            }
        } else {
            let favorite = favorites[row]
            if column == "name" {
                text = favorite.name
            } else {
                let count = AgentExposureStore.shared.exposure(favorite.id)?.count ?? 0
                text = count == 0 ? String(localized: "rien") : countText(count, one: String(localized: "collection"), many: String(localized: "collections"))
            }
        }
        cell.textField?.stringValue = text
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        revokeButton.isEnabled = clientsTable.selectedRow >= 0
        chooseButton.isEnabled = connectionsTable.selectedRow >= 0
    }

    // MARK: Helpers

    private static func setUp(_ table: NSTableView, columns: [(String, String, CGFloat)]) {
        for (id, title, width) in columns {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            column.title = title
            column.width = width
            table.addTableColumn(column)
        }
        table.usesAlternatingRowBackgroundColors = true
        table.rowHeight = 20
    }

    private static func scroll(_ table: NSTableView, height: CGFloat) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.heightAnchor.constraint(equalToConstant: height).isActive = true
        return scroll
    }

    static func label(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 13)
        return label
    }

    static func bold(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 13, weight: .semibold)
        return label
    }

    static func help(_ text: String) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = .systemFont(ofSize: 11)
        label.textColor = .secondaryLabelColor
        label.preferredMaxLayoutWidth = 520
        return label
    }
}

// MARK: - The token, once, with the configurations to copy

enum AgentTokenSheet {
    static func snippets(token: String, port: Int) -> [(String, String)] {
        let url = "http://127.0.0.1:\(port)/mcp"
        let relay = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/lucarne-mcp").path
        return [
            ("Claude Code", "claude mcp add --transport http lucarne \(url) --header \"Authorization: Bearer \(token)\""),
            (String(localized: "Cursor (~/.cursor/mcp.json)"),
             "{\n  \"mcpServers\": {\n    \"lucarne\": {\n      \"url\": \"\(url)\",\n      \"headers\": { \"Authorization\": \"Bearer \(token)\" }\n    }\n  }\n}"),
            (String(localized: "Claude Desktop et clients stdio (claude_desktop_config.json)"),
             "{\n  \"mcpServers\": {\n    \"lucarne\": {\n      \"command\": \"\(relay)\",\n      \"env\": { \"LUCARNE_MCP_TOKEN\": \"\(token)\", \"LUCARNE_MCP_PORT\": \"\(port)\" }\n    }\n  }\n}"),
        ]
    }

    static func show(token: String, on window: NSWindow) {
        let alert = NSAlert()
        alert.messageText = String(localized: "Jeton créé")
        alert.informativeText = String(localized: "Copiez la configuration de votre client maintenant : le jeton ne sera plus affiché. Le serveur MCP doit être allumé pour que le client se connecte.")
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        for (title, text) in snippets(token: token, port: AgentSettings.port) {
            let label = NSTextField(labelWithString: title)
            label.font = .systemFont(ofSize: 12, weight: .semibold)
            let field = NSTextView(frame: NSRect(x: 0, y: 0, width: 520, height: 20))
            field.string = text
            field.isEditable = false
            field.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
            field.backgroundColor = .textBackgroundColor
            field.textContainerInset = NSSize(width: 4, height: 4)
            let lines = CGFloat(text.split(separator: "\n").count)
            let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 520, height: min(140, 16 * lines + 12)))
            scroll.documentView = field
            scroll.hasVerticalScroller = lines > 8
            scroll.borderType = .bezelBorder
            scroll.translatesAutoresizingMaskIntoConstraints = false
            scroll.widthAnchor.constraint(equalToConstant: 520).isActive = true
            scroll.heightAnchor.constraint(equalToConstant: min(140, 16 * lines + 12)).isActive = true
            let copy = CopyButton(text: text)
            let header = NSStackView(views: [label, copy])
            stack.addArrangedSubview(header)
            stack.addArrangedSubview(scroll)
        }
        stack.frame = NSRect(x: 0, y: 0, width: 520, height: stack.fittingSize.height)
        alert.accessoryView = stack
        alert.addButton(withTitle: String(localized: "Terminé"))
        alert.beginSheetModal(for: window)
    }

    private final class CopyButton: NSButton {
        private var text = ""

        convenience init(text: String) {
            self.init(title: String(localized: "Copier"), target: nil, action: nil)
            self.text = text
            bezelStyle = .rounded
            controlSize = .small
            target = self
            action = #selector(copyText(_:))
        }

        @objc private func copyText(_ sender: Any?) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            title = String(localized: "Copié")
        }
    }
}

// MARK: - Choosing the collections of a connection

/// Every database and collection of the connection, a box for each, « Tout cocher » then uncheck. A collection that
/// appeared since the last time is marked « nouvelle » and stays unchecked.
final class AgentExposureSheet: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate {
    private final class Item {
        let database: String
        let collection: String?
        var children: [Item] = []
        var checked = false
        var isNew = false
        init(database: String, collection: String?) {
            self.database = database
            self.collection = collection
        }
    }

    private let favorite: Favorite
    private var roots: [Item] = []
    private let outline = NSOutlineView()
    private let filter = NSSearchField()
    private var shown: [Item] = []
    private let summary = NSTextField(labelWithString: "")
    private static var current: AgentExposureSheet?

    /// `listing`: every database with its collections, as the server lists them now.
    static func present(favorite: Favorite, listing: [String: [String]], on window: NSWindow) {
        let sheet = AgentExposureSheet(favorite: favorite, listing: listing)
        current = sheet
        sheet.run(on: window)
    }

    private init(favorite: Favorite, listing: [String: [String]]) {
        self.favorite = favorite
        super.init()
        let exposure = AgentExposureStore.shared.exposure(favorite.id) ?? AgentExposure()
        let firstTime = exposure.known.isEmpty
        for database in listing.keys.sorted() {
            let root = Item(database: database, collection: nil)
            let known = Set(exposure.known[database] ?? [])
            let checked = Set(exposure.collections[database] ?? [])
            root.children = (listing[database] ?? []).sorted().map { name in
                let item = Item(database: database, collection: name)
                item.checked = checked.contains(name)
                item.isNew = !firstTime && !known.contains(name)
                return item
            }
            roots.append(root)
        }
        shown = roots
    }

    private func run(on window: NSWindow) {
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("name"))
        column.width = 440
        outline.addTableColumn(column)
        outline.outlineTableColumn = column
        outline.headerView = nil
        outline.dataSource = self
        outline.delegate = self
        outline.rowHeight = 20
        outline.setAccessibilityLabel(String(localized: "Bases et collections"))
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 460, height: 320))
        scroll.documentView = outline
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        filter.placeholderString = String(localized: "Filtrer les collections")
        filter.target = self
        filter.action = #selector(filtered(_:))
        let all = NSButton(title: String(localized: "Tout cocher"), target: self, action: #selector(checkAll(_:)))
        let none = NSButton(title: String(localized: "Tout décocher"), target: self, action: #selector(uncheckAll(_:)))
        summary.font = .systemFont(ofSize: 11)
        summary.textColor = .secondaryLabelColor
        let buttons = NSStackView(views: [all, none, summary])
        let stack = NSStackView(views: [filter, scroll, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        filter.widthAnchor.constraint(equalToConstant: 460).isActive = true
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.widthAnchor.constraint(equalToConstant: 460).isActive = true
        scroll.heightAnchor.constraint(equalToConstant: 320).isActive = true
        stack.frame = NSRect(x: 0, y: 0, width: 460, height: 380)

        let alert = NSAlert()
        alert.messageText = String(localized: "Collections de « \(favorite.name) » exposées aux agents")
        alert.informativeText = favorite.production
            ? String(localized: "Connexion de PRODUCTION. Les agents ne liront que les collections cochées, en lecture seule. Évitez les collections qui contiennent des données personnelles si votre modèle n’est pas couvert pour ces données.")
            : String(localized: "Les agents ne liront que les collections cochées, en lecture seule.")
        alert.accessoryView = stack
        alert.addButton(withTitle: String(localized: "Enregistrer"))
        alert.addButton(withTitle: String(localized: "Annuler"))
        outline.reloadData()
        outline.expandItem(nil, expandChildren: true)
        updateSummary()
        alert.beginSheetModal(for: window) { [weak self] response in
            defer { Self.current = nil }
            guard let self, response == .alertFirstButtonReturn else { return }
            var exposure = AgentExposure()
            for root in self.roots {
                exposure.known[root.database] = root.children.compactMap(\.collection)
                let checked = root.children.filter(\.checked).compactMap(\.collection)
                if !checked.isEmpty { exposure.collections[root.database] = checked }
            }
            AgentExposureStore.shared.set(self.favorite.id, exposure)
        }
    }

    @objc private func filtered(_ sender: NSSearchField) {
        let text = sender.stringValue.trimmingCharacters(in: .whitespaces).lowercased()
        if text.isEmpty {
            shown = roots
        } else {
            shown = roots.compactMap { root in
                let matching = root.children.filter { ($0.collection ?? "").lowercased().contains(text) || root.database.lowercased().contains(text) }
                guard !matching.isEmpty else { return nil }
                let copy = Item(database: root.database, collection: nil)
                copy.children = matching
                return copy
            }
        }
        outline.reloadData()
        outline.expandItem(nil, expandChildren: true)
    }

    /// « Tout cocher » checks what the filter shows.
    @objc private func checkAll(_ sender: Any?) { setAll(true) }
    @objc private func uncheckAll(_ sender: Any?) { setAll(false) }

    private func setAll(_ checked: Bool) {
        for root in shown { for child in root.children { child.checked = checked } }
        outline.reloadData()
        updateSummary()
    }

    private func updateSummary() {
        let count = roots.reduce(0) { $0 + $1.children.filter(\.checked).count }
        let total = roots.reduce(0) { $0 + $1.children.count }
        summary.stringValue = String(localized: "\(count) cochées sur \(total)")
    }

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        (item as? Item)?.children.count ?? shown.count
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        (item as? Item)?.children[index] ?? shown[index]
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        (item as? Item)?.collection == nil
    }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let item = item as? Item else { return nil }
        let box: NSButton
        if let collection = item.collection {
            box = NSButton(checkboxWithTitle: item.isNew ? String(localized: "\(collection) — nouvelle") : collection,
                           target: self, action: #selector(toggled(_:)))
            box.state = item.checked ? .on : .off
        } else {
            let checked = item.children.filter(\.checked).count
            box = NSButton(checkboxWithTitle: item.database, target: self, action: #selector(toggled(_:)))
            box.allowsMixedState = true
            box.state = checked == 0 ? .off : checked == item.children.count ? .on : .mixed
            box.font = .systemFont(ofSize: 13, weight: .semibold)
        }
        box.identifier = NSUserInterfaceItemIdentifier(item.database + "\u{1e}" + (item.collection ?? ""))
        return box
    }

    @objc private func toggled(_ sender: NSButton) {
        let parts = (sender.identifier?.rawValue ?? "").components(separatedBy: "\u{1e}")
        guard parts.count == 2, let root = roots.first(where: { $0.database == parts[0] }) else { return }
        if parts[1].isEmpty {
            let checkAll = root.children.contains { !$0.checked }
            let visible = Set(shown.first { $0.database == root.database }?.children.compactMap(\.collection) ?? [])
            for child in root.children where visible.contains(child.collection ?? "") { child.checked = checkAll }
        } else if let child = root.children.first(where: { $0.collection == parts[1] }) {
            child.checked = sender.state == .on
        }
        outline.reloadData()
        updateSummary()
    }
}

// MARK: - Activity window

final class AgentActivityController: NSWindowController, NSTableViewDataSource, NSTableViewDelegate {
    private let table = NSTableView()
    private var entries: [AgentLogEntry] = []
    private static let columns: [(String, String, CGFloat)] = [
        ("date", String(localized: "Heure"), 130), ("client", String(localized: "Client"), 120),
        ("connection", String(localized: "Connexion"), 120), ("namespace", String(localized: "Collection"), 150),
        ("tool", String(localized: "Outil"), 90), ("detail", String(localized: "Requête"), 260),
        ("returned", String(localized: "Docs"), 50), ("milliseconds", String(localized: "Durée"), 60),
        ("outcome", String(localized: "Résultat"), 200),
    ]

    init() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1100, height: 420),
            styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false
        )
        window.title = String(localized: "Activité MCP")
        window.isReleasedWhenClosed = false
        super.init(window: window)
        for (id, title, width) in Self.columns {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            column.title = title
            column.width = width
            table.addTableColumn(column)
        }
        table.usesAlternatingRowBackgroundColors = true
        table.dataSource = self
        table.delegate = self
        table.setAccessibilityLabel(String(localized: "Appels des agents"))
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        let clear = NSButton(title: String(localized: "Effacer le journal"), target: self, action: #selector(clear(_:)))
        let note = NSTextField(labelWithString: String(localized: "Gardé \(AgentActivityLog.keptDays) jours sur ce Mac."))
        note.font = .systemFont(ofSize: 11)
        note.textColor = .secondaryLabelColor
        let bar = NSStackView(views: [clear, note])
        let stack = NSStackView(views: [scroll, bar])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 0, bottom: 8, right: 0)
        bar.edgeInsets = NSEdgeInsets(top: 0, left: 8, bottom: 0, right: 8)
        window.contentView = stack
        scroll.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        NotificationCenter.default.addObserver(self, selector: #selector(reload), name: .agentActivityLogged, object: nil)
        reload()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func reload() {
        entries = AgentActivityLog.shared.entries.reversed()
        table.reloadData()
    }

    @objc private func clear(_ sender: Any?) {
        guard let window else { return }
        let alert = NSAlert()
        alert.messageText = String(localized: "Effacer le journal des agents ?")
        alert.addButton(withTitle: String(localized: "Effacer"))
        alert.addButton(withTitle: String(localized: "Annuler"))
        alert.beginSheetModal(for: window) { response in
            if response == .alertFirstButtonReturn { AgentActivityLog.shared.clear() }
        }
    }

    func numberOfRows(in tableView: NSTableView) -> Int {
        entries.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let entry = entries[row]
        let column = tableColumn?.identifier.rawValue ?? ""
        let cell = reusedCell(in: tableView, identifier: "activity." + column)
        let text: String
        switch column {
        case "date": text = entry.date.formatted(date: .numeric, time: .standard)
        case "client": text = entry.client
        case "connection": text = entry.connection ?? ""
        case "namespace": text = entry.namespace ?? ""
        case "tool": text = entry.tool
        case "detail": text = entry.detail ?? ""
        case "returned": text = entry.returned.map(String.init) ?? ""
        case "milliseconds": text = "\(entry.milliseconds) ms"
        default:
            switch entry.outcome {
            case "ok": text = String(localized: "OK")
            case "refused": text = String(localized: "Refusé : \(entry.message ?? "")")
            default: text = String(localized: "Erreur : \(entry.message ?? "")")
            }
        }
        cell.textField?.stringValue = text
        cell.textField?.lineBreakMode = .byTruncatingTail
        cell.textField?.textColor = column == "outcome" && entry.outcome != "ok" ? .systemRed : .labelColor
        cell.toolTip = column == "detail" || column == "outcome" ? text : nil
        return cell
    }
}
