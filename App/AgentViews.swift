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

    /// A momentary segmented control in a toolbar neither reports which segment was clicked nor opens a segment's
    /// menu on a plain click, so the arrow is found by position and its menu popped up here.
    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard point.x >= bounds.maxX - width(forSegment: 1) - 6 else { return super.mouseDown(with: event) }
        let menu = MCPController.shared.makeMenu(includeSettings: true)
        menu.popUp(positioning: nil, at: NSPoint(x: bounds.minX, y: isFlipped ? bounds.maxY + 4 : bounds.minY - 4), in: self)
    }

    @objc private func clicked(_ sender: NSSegmentedControl) {
        MCPController.shared.toggle()
    }

    func update() {
        let controller = MCPController.shared
        let sessions = controller.sessions.count
        setLabel(controller.isOn && sessions > 0 ? "MCP · \(sessions)" : "MCP", forSegment: 0)
        setImage(Self.dot(color(), filled: controller.state != .off, dimmed: dim && controller.isReading), forSegment: 0)
        setImageScaling(.scaleNone, forSegment: 0)
        // Only draws the arrow: mouseDown opens a fresh menu.
        setMenu(NSMenu(), forSegment: 1)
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
        case .on: return controller.pending > 0 ? .systemOrange : controller.anyWriting ? .systemPurple : .systemGreen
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

/// Laid out in the order of the setup: turn the server on, give a client its token, choose what it may read. The
/// limits and the port, rarely changed, come last.
final class AgentSettingsView: NSView, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate {
    /// Asks the main window to choose the collections of a connection.
    var onEditExposure: (String) -> Void = { _ in }

    private static let width: CGFloat = 560

    private let toggle = NSSwitch()
    private let state = NSTextField(labelWithString: "")
    private let portField = NSTextField()
    private let launchSwitch = NSSwitch()
    private let menuBarSwitch = NSSwitch()
    private let defaultLimitField = NSTextField()
    private let maxLimitField = NSTextField()
    private let timeoutField = NSTextField()
    private let writeConfirmField = NSTextField()
    private let message = NSTextField(labelWithString: "")
    private let clientsTable = NSTableView()
    private let connectionsTable = NSTableView()
    private let noClients = AgentSettingsView.help(String(localized: "Aucun client. « Nouveau client… » crée un jeton et donne la configuration à coller dans Claude Code, Cursor ou Claude Desktop."))
    private var clients: [AgentClient] = []
    private var favorites: [Favorite] = []

    init() {
        super.init(frame: .zero)

        // 1. Server
        toggle.target = self
        toggle.action = #selector(toggled(_:))
        toggle.setAccessibilityLabel(String(localized: "Serveur MCP activé"))
        state.font = .systemFont(ofSize: 11)
        state.lineBreakMode = .byTruncatingMiddle
        state.isSelectable = true
        for (control, on, action, label) in [
            (launchSwitch, AgentSettings.startAtLaunch, #selector(launchChanged(_:)), String(localized: "Allumer au lancement de Lucarne")),
            (menuBarSwitch, AgentSettings.showsInMenuBar, #selector(menuBarChanged(_:)), String(localized: "Icône dans la barre des menus")),
        ] {
            control.controlSize = .small
            control.state = on ? .on : .off
            control.target = self
            control.action = action
            control.setAccessibilityLabel(label)
        }
        let server = Self.group([
            Self.row(String(localized: "Serveur MCP"), detail: state, control: toggle),
            Self.row(String(localized: "Allumer au lancement de Lucarne"), control: launchSwitch),
            Self.row(String(localized: "Icône dans la barre des menus"), control: menuBarSwitch),
        ])

        // 2. Clients
        Self.setUp(clientsTable, columns: [
            ("name", String(localized: "Client"), 210), ("created", String(localized: "Créé le"), 110),
            ("used", String(localized: "Dernier accès"), 130), ("action", "", 80),
        ])
        clientsTable.dataSource = self
        clientsTable.delegate = self
        clientsTable.setAccessibilityLabel(String(localized: "Clients autorisés"))
        let newClient = NSButton(title: String(localized: "Nouveau client…"), target: self, action: #selector(newClient(_:)))
        newClient.controlSize = .small
        let clientsList = Self.scroll(clientsTable, height: 84)
        noClients.alignment = .center
        noClients.preferredMaxLayoutWidth = Self.width - 80
        noClients.translatesAutoresizingMaskIntoConstraints = false
        clientsList.addSubview(noClients)
        NSLayoutConstraint.activate([
            noClients.centerXAnchor.constraint(equalTo: clientsList.centerXAnchor),
            noClients.centerYAnchor.constraint(equalTo: clientsList.centerYAnchor, constant: 8),
            noClients.widthAnchor.constraint(equalToConstant: Self.width - 80),
        ])

        // 3. Collections
        Self.setUp(connectionsTable, columns: [
            ("name", String(localized: "Connexion"), 260), ("exposed", String(localized: "Exposé aux agents"), 180), ("action", "", 90),
        ])
        connectionsTable.dataSource = self
        connectionsTable.delegate = self
        connectionsTable.doubleAction = #selector(chooseRow(_:))
        connectionsTable.target = self
        connectionsTable.setAccessibilityLabel(String(localized: "Connexions exposées aux agents"))

        // Advanced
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
        writeConfirmField.placeholderString = String(AgentLimits().writeConfirmAbove)
        if UserDefaults.standard.object(forKey: AgentSettings.writeConfirmKey) != nil { writeConfirmField.stringValue = String(limits.writeConfirmAbove) }
        writeConfirmField.setAccessibilityLabel(String(localized: "Confirmer une écriture d’agent au-delà de ce nombre de documents"))
        defaultLimitField.setAccessibilityLabel(String(localized: "Documents par défaut"))
        maxLimitField.setAccessibilityLabel(String(localized: "Documents au maximum"))
        timeoutField.setAccessibilityLabel(String(localized: "Durée maximale d’une requête, en secondes"))
        for field in [portField, defaultLimitField, maxLimitField, timeoutField, writeConfirmField] {
            field.delegate = self
            field.alignment = .right
            field.controlSize = .small
            field.font = .systemFont(ofSize: 11)
            field.widthAnchor.constraint(equalToConstant: 70).isActive = true
        }
        let advanced = Self.group([
            Self.row(String(localized: "Port sur 127.0.0.1"), control: portField),
            Self.row(String(localized: "Documents renvoyés par défaut"), control: defaultLimitField),
            Self.row(String(localized: "Documents renvoyés au maximum"), control: maxLimitField),
            Self.row(String(localized: "Durée maximale d’une requête (s)"), control: timeoutField),
            Self.row(String(localized: "Confirmer une écriture au-delà de (documents)"), control: writeConfirmField),
        ])
        message.textColor = .systemRed
        message.font = .systemFont(ofSize: 11)

        let stack = NSStackView(views: [
            Self.help(String(localized: "Les agents (Claude Code, Cursor, Claude Desktop…) lisent les collections que vous cochez, à travers les connexions et tunnels ouverts dans Lucarne. Ils ne peuvent rien écrire, et les URI et mots de passe ne sortent pas de Lucarne.")),
            Self.header(String(localized: "1. Serveur")), server,
            Self.header(String(localized: "2. Clients autorisés"), button: newClient),
            Self.group([clientsList]),
            Self.help(String(localized: "Chaque client a son propre jeton, montré une seule fois. Révoquer un client coupe ses sessions.")),
            Self.header(String(localized: "3. Collections exposées")),
            Self.group([Self.scroll(connectionsTable, height: 130)]),
            Self.help(String(localized: "Rien n’est visible par défaut, et une collection créée plus tard reste cachée tant que vous ne l’avez pas cochée. Ce que vous exposez, et à quel modèle, relève de votre responsabilité.")),
            Self.header(String(localized: "Avancé")), advanced, message,
        ])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        for index in [1, 3, 6, 9] { stack.setCustomSpacing(4, after: stack.arrangedSubviews[index]) }
        for index in [0, 2, 5, 8] { stack.setCustomSpacing(16, after: stack.arrangedSubviews[index]) }
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 16),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -16),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -20),
        ])
        for view in stack.arrangedSubviews {
            view.widthAnchor.constraint(equalToConstant: Self.width).isActive = true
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
        case .off:
            state.stringValue = String(localized: "Éteint : aucun agent ne peut se connecter.")
            state.textColor = .secondaryLabelColor
        case .on:
            state.stringValue = String(localized: "Allumé sur http://127.0.0.1:\(String(controller.port))/mcp")
            state.textColor = .systemGreen
        case .failed(let text):
            state.stringValue = String(localized: "Erreur : \(text)")
            state.textColor = .systemRed
        }
        clients = AgentClients.shared.all
        favorites = MCPController.shared.window?.agentFavorites ?? []
        noClients.isHidden = !clients.isEmpty
        clientsTable.reloadData()
        connectionsTable.reloadData()
    }

    @objc private func toggled(_ sender: NSSwitch) {
        MCPController.shared.setEnabled(sender.state == .on)
    }

    @objc private func launchChanged(_ sender: NSSwitch) {
        AgentSettings.startAtLaunch = sender.state == .on
    }

    @objc private func menuBarChanged(_ sender: NSSwitch) {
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
        case writeConfirmField: (key, range) = (AgentSettings.writeConfirmKey, 0 ... 100_000)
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
        alert.informativeText = String(localized: "Un nom pour le reconnaître dans le journal et les demandes d’accès, par exemple « Claude Code d’Alice ».")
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

    @objc private func revoke(_ sender: NSButton) {
        guard clients.indices.contains(sender.tag), let window else { return }
        let client = clients[sender.tag]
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

    @objc private func choose(_ sender: NSButton) {
        guard favorites.indices.contains(sender.tag) else { return }
        onEditExposure(favorites[sender.tag].id)
    }

    @objc private func chooseRow(_ sender: Any?) {
        guard favorites.indices.contains(connectionsTable.clickedRow) else { return }
        onEditExposure(favorites[connectionsTable.clickedRow].id)
    }

    // MARK: Tables

    func numberOfRows(in tableView: NSTableView) -> Int {
        tableView === clientsTable ? clients.count : favorites.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let column = tableColumn?.identifier.rawValue ?? ""
        if column == "action" {
            let isClients = tableView === clientsTable
            let button = NSButton(
                title: isClients ? String(localized: "Révoquer") : String(localized: "Choisir…"),
                target: self, action: isClients ? #selector(revoke(_:)) : #selector(choose(_:))
            )
            button.controlSize = .small
            button.font = .systemFont(ofSize: 11)
            button.tag = row
            let name = isClients ? clients[row].name : favorites[row].name
            button.setAccessibilityLabel(isClients ? String(localized: "Révoquer \(name)") : String(localized: "Choisir les collections de \(name)"))
            return button
        }
        let cell = reusedCell(in: tableView, identifier: "agents." + column)
        var text: String
        var color = NSColor.labelColor
        if tableView === clientsTable {
            let client = clients[row]
            switch column {
            case "name": text = client.name
            case "created": text = client.created.formatted(date: .abbreviated, time: .omitted)
            default:
                text = client.lastUsed?.formatted(date: .abbreviated, time: .shortened) ?? String(localized: "jamais")
                if client.lastUsed == nil { color = .secondaryLabelColor }
            }
        } else {
            let favorite = favorites[row]
            if column == "name" {
                text = favorite.name
            } else {
                let count = AgentExposureStore.shared.exposure(favorite.id)?.count ?? 0
                text = count == 0 ? String(localized: "rien") : countText(count, one: String(localized: "collection"), many: String(localized: "collections"))
                if count == 0 {
                    color = .secondaryLabelColor
                } else if MCPController.shared.writeAccess(favorite.id) == .allowed {
                    text += " · " + String(localized: "lecture et écriture")
                    color = .systemPurple
                }
            }
        }
        cell.textField?.stringValue = text
        cell.textField?.textColor = color
        return cell
    }

    // MARK: Helpers

    /// A rounded box of rows separated by hairlines, as in System Settings.
    private static func group(_ rows: [NSView]) -> NSView {
        let box = NSBox()
        box.boxType = .custom
        box.cornerRadius = 8
        box.borderColor = .separatorColor
        box.fillColor = .controlBackgroundColor
        box.contentViewMargins = .zero
        box.titlePosition = .noTitle
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.spacing = 0
        for (index, row) in rows.enumerated() {
            if index > 0 {
                let line = NSBox()
                line.boxType = .separator
                stack.addArrangedSubview(line)
                line.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -24).isActive = true
            }
            stack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        stack.translatesAutoresizingMaskIntoConstraints = false
        box.contentView?.addSubview(stack)
        if let content = box.contentView {
            NSLayoutConstraint.activate([
                stack.topAnchor.constraint(equalTo: content.topAnchor, constant: rows.first is NSScrollView ? 1 : 0),
                stack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: rows.first is NSScrollView ? -1 : 0),
                stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: rows.first is NSScrollView ? 1 : 0),
                stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: rows.first is NSScrollView ? -1 : 0),
            ])
        }
        return box
    }

    /// A title, an optional line under it, and a control on the right.
    private static func row(_ title: String, detail: NSTextField? = nil, control: NSView) -> NSView {
        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: 13)
        let texts = NSStackView(views: [label] + (detail.map { [$0] } ?? []))
        texts.orientation = .vertical
        texts.alignment = .leading
        texts.spacing = 2
        texts.setContentHuggingPriority(.defaultLow, for: .horizontal)
        texts.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        detail?.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let row = NSStackView(views: [texts, control])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.distribution = .fill
        row.edgeInsets = NSEdgeInsets(top: 8, left: 12, bottom: 8, right: 12)
        control.setContentHuggingPriority(.required, for: .horizontal)
        row.heightAnchor.constraint(greaterThanOrEqualToConstant: 36).isActive = true
        return row
    }

    private static func header(_ title: String, button: NSButton? = nil) -> NSView {
        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: 13, weight: .semibold)
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let row = NSStackView(views: [label, spacer] + (button.map { [$0] } ?? []))
        row.orientation = .horizontal
        row.alignment = .lastBaseline
        return row
    }

    private static func setUp(_ table: NSTableView, columns: [(String, String, CGFloat)]) {
        for (id, title, width) in columns {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            column.title = title
            column.width = width
            if id == "action" { column.resizingMask = [] }
            table.addTableColumn(column)
        }
        table.style = .inset
        table.usesAlternatingRowBackgroundColors = false
        table.backgroundColor = .clear
        table.rowHeight = 24
        table.intercellSpacing = NSSize(width: 8, height: 2)
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        table.selectionHighlightStyle = .none
    }

    private static func scroll(_ table: NSTableView, height: CGFloat) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = false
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
        label.preferredMaxLayoutWidth = width
        return label
    }
}

// MARK: - The token, once, with the configurations to copy

enum AgentTokenSheet {
    static func snippets(token: String, port: Int) -> [(String, String)] {
        let url = "http://127.0.0.1:\(port)/mcp"
        let relay = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/lucarne-mcp").path
        return [
            (String(localized: "Claude Code (dans un terminal)"), "claude mcp add --scope user --transport http lucarne \(url) --header \"Authorization: Bearer \(token)\""),
            (String(localized: "Cursor (~/.cursor/mcp.json)"),
             "{\n  \"mcpServers\": {\n    \"lucarne\": {\n      \"url\": \"\(url)\",\n      \"headers\": { \"Authorization\": \"Bearer \(token)\" }\n    }\n  }\n}"),
            (String(localized: "Claude Desktop et clients stdio (claude_desktop_config.json)"),
             "{\n  \"mcpServers\": {\n    \"lucarne\": {\n      \"command\": \"\(relay)\",\n      \"env\": { \"LUCARNE_MCP_TOKEN\": \"\(token)\", \"LUCARNE_MCP_PORT\": \"\(port)\" }\n    }\n  }\n}"),
        ]
    }

    static func show(token: String, on window: NSWindow) {
        let width: CGFloat = 520
        let alert = NSAlert()
        alert.messageText = String(localized: "Jeton créé")
        alert.informativeText = String(localized: "Copiez la configuration de votre client maintenant : le jeton ne sera plus affiché. Le serveur MCP doit être allumé pour que le client se connecte.")
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        for (index, (title, text)) in snippets(token: token, port: AgentSettings.port).enumerated() {
            let label = NSTextField(labelWithString: title)
            label.font = .systemFont(ofSize: 12, weight: .semibold)
            let field = NSTextView(frame: NSRect(x: 0, y: 0, width: width, height: 20))
            field.string = text
            field.isEditable = false
            field.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
            field.backgroundColor = .textBackgroundColor
            field.textContainerInset = NSSize(width: 4, height: 6)
            field.textContainer?.widthTracksTextView = true
            // The height of the wrapped text, so that a long command line is not cut.
            var height: CGFloat = 60
            if let layout = field.layoutManager, let container = field.textContainer {
                layout.ensureLayout(for: container)
                height = ceil(layout.usedRect(for: container).height) + 2 * field.textContainerInset.height + 2
            }
            field.frame.size.height = height
            let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: width, height: height))
            scroll.documentView = field
            scroll.borderType = .bezelBorder
            scroll.translatesAutoresizingMaskIntoConstraints = false
            scroll.widthAnchor.constraint(equalToConstant: width).isActive = true
            scroll.heightAnchor.constraint(equalToConstant: height + 2).isActive = true
            let copy = CopyButton(text: text)
            let spacer = NSView()
            spacer.setContentHuggingPriority(.init(1), for: .horizontal)
            let header = NSStackView(views: [label, spacer, copy])
            header.widthAnchor.constraint(equalToConstant: width).isActive = true
            if index > 0 { stack.setCustomSpacing(14, after: stack.arrangedSubviews.last!) }
            stack.addArrangedSubview(header)
            stack.addArrangedSubview(scroll)
        }
        stack.frame = NSRect(x: 0, y: 0, width: width, height: stack.fittingSize.height)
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
            title = String(localized: "Copié ✓")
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
        var isRequested = false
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
    private var panel: NSPanel?
    private var write = false
    private let access = NSSegmentedControl(
        labels: [String(localized: "Lecture seule"), String(localized: "Lecture et écriture")], trackingMode: .selectOne, target: nil, action: nil
    )
    private static var current: AgentExposureSheet?

    /// Collections an agent asked for: checked when the window opens, and marked.
    struct Request {
        let client: String
        let database: String
        let collections: Set<String>
        let reason: String?
    }

    private let request: Request?
    private var done: ((Bool) -> Void)?

    /// `listing`: every database with its collections, as the server lists them now. `done` tells whether the user
    /// saved.
    static func present(
        favorite: Favorite, listing: [String: [String]], on window: NSWindow, request: Request? = nil, done: ((Bool) -> Void)? = nil
    ) {
        let sheet = AgentExposureSheet(favorite: favorite, listing: listing, request: request)
        sheet.done = done
        current = sheet
        sheet.run(on: window)
    }

    private init(favorite: Favorite, listing: [String: [String]], request: Request?) {
        self.favorite = favorite
        self.request = request
        super.init()
        let exposure = AgentExposureStore.shared.exposure(favorite.id) ?? AgentExposure()
        write = exposure.write == true && !favorite.production && !favorite.readOnly
        let firstTime = exposure.known.isEmpty
        for database in listing.keys.sorted() {
            let root = Item(database: database, collection: nil)
            let known = Set(exposure.known[database] ?? [])
            let checked = Set(exposure.collections[database] ?? [])
            root.children = (listing[database] ?? []).sorted().map { name in
                let item = Item(database: database, collection: name)
                item.isRequested = request?.database == database && request?.collections.contains(name) == true
                item.checked = checked.contains(name) || item.isRequested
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
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 480, height: 320))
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
        let cancel = NSButton(
            title: request == nil ? String(localized: "Annuler") : String(localized: "Refuser"), target: self, action: #selector(cancel(_:))
        )
        cancel.keyEquivalent = "\u{1b}"
        let save = NSButton(
            title: request == nil ? String(localized: "Enregistrer") : String(localized: "Valider"), target: self, action: #selector(save(_:))
        )
        save.keyEquivalent = "\r"
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let buttons = NSStackView(views: [all, none, summary, spacer, cancel, save])

        let title = NSTextField(wrappingLabelWithString: request.map {
            String(localized: "« \($0.client) » demande l’accès à \($0.collections.count) collection(s) de « \(favorite.name) »")
        } ?? String(localized: "Collections de « \(favorite.name) » exposées aux agents"))
        title.font = .systemFont(ofSize: 13, weight: .semibold)
        let info = NSTextField(wrappingLabelWithString: favorite.production
            ? String(localized: "Connexion de PRODUCTION. Les agents ne liront que les collections cochées, en lecture seule. Évitez les collections qui contiennent des données personnelles si votre modèle n’est pas couvert pour ces données.")
            : String(localized: "Les agents ne liront que les collections cochées, en lecture seule."))
        info.font = .systemFont(ofSize: 11)
        info.textColor = favorite.production ? .systemRed : .secondaryLabelColor
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 200).isActive = true

        // Reading only, or reading and writing: never on a PRODUCTION or read-only connection.
        access.selectedSegment = write ? 1 : 0
        access.target = self
        access.action = #selector(accessChanged(_:))
        access.setAccessibilityLabel(String(localized: "Accès des agents"))
        let blocked: String? = favorite.production
            ? String(localized: "Écriture impossible : connexion marquée PRODUCTION.")
            : favorite.readOnly ? String(localized: "Écriture impossible : connexion en lecture seule.") : nil
        access.setEnabled(blocked == nil, forSegment: 1)
        let accessHelp = NSTextField(wrappingLabelWithString: blocked
            ?? String(localized: "En écriture, l’agent demande votre accord une fois par session ; ses écritures sont journalisées et annulables, et chaque suppression vous est demandée."))
        accessHelp.font = .systemFont(ofSize: 11)
        accessHelp.textColor = .secondaryLabelColor
        let accessRow = NSStackView(views: [access, accessHelp])
        accessRow.alignment = .centerY
        accessRow.spacing = 10
        // The agent's own words, quoted as such.
        var asked: [NSView] = []
        if let request {
            var text = String(localized: "Les collections demandées sont cochées et marquées. Décochez celles que vous ne voulez pas exposer, puis validez.")
            if let reason = request.reason {
                text = String(localized: "Motif donné par l’agent : « \(reason) »") + "\n" + text
            }
            let label = NSTextField(wrappingLabelWithString: text)
            label.font = .systemFont(ofSize: 11)
            asked = [label]
        }
        let views = [title] + asked + [info, accessRow, filter, scroll, buttons]
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
        stack.translatesAutoresizingMaskIntoConstraints = false
        for view in views {
            view.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -40).isActive = true
        }
        scroll.setContentHuggingPriority(.init(1), for: .vertical)

        // A plain sheet rather than an NSAlert: an alert recomputes its key view loop around its accessory view,
        // which does not suit a list whose rows change.
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 520, height: 560), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        panel.minSize = NSSize(width: 460, height: 400)
        let content = NSView()
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
        ])
        panel.contentView = content
        panel.initialFirstResponder = filter
        self.panel = panel
        outline.reloadData()
        outline.expandItem(nil, expandChildren: true)
        if let first = (0 ..< outline.numberOfRows).first(where: { (outline.item(atRow: $0) as? Item)?.isRequested == true }) {
            outline.scrollRowToVisible(min(first + 3, outline.numberOfRows - 1))
            outline.scrollRowToVisible(max(first - 1, 0))
        }
        updateSummary()
        window.beginSheet(panel) { [weak self] response in
            defer { Self.current = nil }
            guard let self else { return }
            guard response == .OK else {
                self.done?(false)
                return
            }
            var exposure = AgentExposure()
            exposure.write = self.write ? true : nil
            for root in self.roots {
                exposure.known[root.database] = root.children.compactMap(\.collection)
                let checked = root.children.filter(\.checked).compactMap(\.collection)
                if !checked.isEmpty { exposure.collections[root.database] = checked }
            }
            AgentExposureStore.shared.set(self.favorite.id, exposure)
            self.done?(true)
        }
    }

    @objc private func accessChanged(_ sender: NSSegmentedControl) {
        write = sender.selectedSegment == 1
    }

    @objc private func save(_ sender: Any?) {
        guard let panel else { return }
        panel.sheetParent?.endSheet(panel, returnCode: .OK)
    }

    @objc private func cancel(_ sender: Any?) {
        guard let panel else { return }
        panel.sheetParent?.endSheet(panel, returnCode: .cancel)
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
        DispatchQueue.main.async { [self] in
            outline.reloadData()
            outline.expandItem(nil, expandChildren: true)
        }
    }

    /// « Tout cocher » checks what the filter shows.
    @objc private func checkAll(_ sender: Any?) { setAll(true) }
    @objc private func uncheckAll(_ sender: Any?) { setAll(false) }

    private func setAll(_ checked: Bool) {
        for root in shown { for child in root.children { child.checked = checked } }
        refreshBoxes()
    }

    /// Updates the boxes in place. Reloading the outline from a box's action frees the rows under the click, and
    /// the alert's key view loop still points at them: the app crashed in -[NSView setNextKeyView:].
    private func refreshBoxes() {
        for row in 0 ..< outline.numberOfRows {
            guard let item = outline.item(atRow: row) as? Item,
                  let cell = outline.view(atColumn: 0, row: row, makeIfNecessary: false) as? BoxCell else { continue }
            cell.show(item, owner: self)
        }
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
        let cell = outlineView.makeView(withIdentifier: BoxCell.identifier, owner: self) as? BoxCell ?? BoxCell()
        cell.show(item, owner: self)
        return cell
    }

    /// A reused cell holding one box, so that a reload recycles the boxes instead of freeing them.
    private final class BoxCell: NSTableCellView {
        static let identifier = NSUserInterfaceItemIdentifier("agents.exposure.box")
        let box = NSButton(checkboxWithTitle: "", target: nil, action: nil)

        init() {
            super.init(frame: .zero)
            identifier = Self.identifier
            box.translatesAutoresizingMaskIntoConstraints = false
            addSubview(box)
            NSLayoutConstraint.activate([
                box.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
                box.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),
                box.centerYAnchor.constraint(equalTo: centerYAnchor),
            ])
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        func show(_ item: Item, owner: AgentExposureSheet) {
            box.target = owner
            box.action = #selector(AgentExposureSheet.toggled(_:))
            if let collection = item.collection {
                box.title = item.isRequested ? String(localized: "\(collection) — demandée")
                    : item.isNew ? String(localized: "\(collection) — nouvelle") : collection
                box.allowsMixedState = false
                box.state = item.checked ? .on : .off
                box.font = .systemFont(ofSize: 13)
            } else {
                let checked = item.children.filter(\.checked).count
                box.title = item.database
                box.allowsMixedState = true
                box.state = checked == 0 ? .off : checked == item.children.count ? .on : .mixed
                box.font = .systemFont(ofSize: 13, weight: .semibold)
            }
            box.identifier = NSUserInterfaceItemIdentifier(item.database + "\u{1e}" + (item.collection ?? ""))
        }
    }

    @objc fileprivate func toggled(_ sender: NSButton) {
        let parts = (sender.identifier?.rawValue ?? "").components(separatedBy: "\u{1e}")
        guard parts.count == 2, let root = roots.first(where: { $0.database == parts[0] }) else { return }
        if parts[1].isEmpty {
            let checkAll = root.children.contains { !$0.checked }
            let visible = Set(shown.first { $0.database == root.database }?.children.compactMap(\.collection) ?? [])
            for child in root.children where visible.contains(child.collection ?? "") { child.checked = checkAll }
        } else if let child = root.children.first(where: { $0.collection == parts[1] }) {
            child.checked = sender.state == .on
        }
        refreshBoxes()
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
