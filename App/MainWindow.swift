import AppKit

final class MainWindowController: NSWindowController {
    private let colorBar = NSView()
    private let sessionPopup = NSPopUpButton()
    private let connectionLabel = NSTextField(labelWithString: "Aucune connexion")
    private let closeSessionButton = NSButton(title: "Déconnecter", target: nil, action: nil)
    private let connectionButton = NSButton(title: "Connexion…", target: nil, action: nil)
    private let reloadButton = NSButton(title: "Recharger", target: nil, action: nil)
    private let store = ConnectionStore()
    private var connectionSheet: ConnectionSheetController?
    private let sidebar = SidebarView()
    private let results = ResultsTable()
    private let status = NSTextField(labelWithString: "connexion au sidecar…")
    private var rpc: RpcClient?
    private var sessions: [Favorite] = []
    private var activeId: String?
    private var selection: (database: String, collection: String)?
    private var findToken = 0
    private var suppressPopup = false
    private var popupWidth: NSLayoutConstraint?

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

        colorBar.wantsLayer = true
        colorBar.translatesAutoresizingMaskIntoConstraints = false

        sessionPopup.target = self
        sessionPopup.action = #selector(sessionChanged(_:))
        sessionPopup.translatesAutoresizingMaskIntoConstraints = false
        sessionPopup.isHidden = true
        sessionPopup.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        connectionLabel.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        connectionLabel.lineBreakMode = .byTruncatingTail
        connectionLabel.translatesAutoresizingMaskIntoConstraints = false
        connectionLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        closeSessionButton.target = self
        closeSessionButton.action = #selector(closeSession(_:))
        closeSessionButton.bezelStyle = .rounded
        closeSessionButton.isEnabled = false
        closeSessionButton.translatesAutoresizingMaskIntoConstraints = false

        connectionButton.target = self
        connectionButton.action = #selector(showConnectionSheet(_:))
        connectionButton.bezelStyle = .rounded
        connectionButton.translatesAutoresizingMaskIntoConstraints = false

        let sheet = ConnectionSheetController(store: store)
        sheet.onConnect = { [weak self] favorite, secrets in
            self?.connect(favorite, secrets: secrets)
        }
        connectionSheet = sheet

        reloadButton.target = self
        reloadButton.action = #selector(reloadPage(_:))
        reloadButton.bezelStyle = .rounded
        reloadButton.isEnabled = false
        reloadButton.translatesAutoresizingMaskIntoConstraints = false

        status.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        status.textColor = .secondaryLabelColor
        status.translatesAutoresizingMaskIntoConstraints = false

        let split = NSSplitView()
        split.isVertical = true
        split.dividerStyle = .thin
        split.translatesAutoresizingMaskIntoConstraints = false
        sidebar.frame = NSRect(x: 0, y: 0, width: 240, height: 560)
        results.frame = NSRect(x: 0, y: 0, width: 720, height: 560)
        split.addSubview(sidebar)
        split.addSubview(results)

        let content = NSView()
        content.addSubview(colorBar)
        content.addSubview(sessionPopup)
        content.addSubview(connectionLabel)
        content.addSubview(closeSessionButton)
        content.addSubview(connectionButton)
        content.addSubview(split)
        content.addSubview(status)
        content.addSubview(reloadButton)
        window.contentView = content

        let width = sessionPopup.widthAnchor.constraint(equalToConstant: 0)
        popupWidth = width
        NSLayoutConstraint.activate([
            colorBar.topAnchor.constraint(equalTo: content.topAnchor),
            colorBar.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            colorBar.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            colorBar.heightAnchor.constraint(equalToConstant: 5),
            sessionPopup.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            sessionPopup.topAnchor.constraint(equalTo: colorBar.bottomAnchor, constant: 8),
            width,
            connectionLabel.leadingAnchor.constraint(equalTo: sessionPopup.trailingAnchor, constant: 8),
            connectionLabel.centerYAnchor.constraint(equalTo: sessionPopup.centerYAnchor),
            connectionLabel.trailingAnchor.constraint(lessThanOrEqualTo: closeSessionButton.leadingAnchor, constant: -8),
            closeSessionButton.centerYAnchor.constraint(equalTo: sessionPopup.centerYAnchor),
            closeSessionButton.trailingAnchor.constraint(equalTo: connectionButton.leadingAnchor, constant: -8),
            connectionButton.topAnchor.constraint(equalTo: colorBar.bottomAnchor, constant: 8),
            connectionButton.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
            connectionButton.centerYAnchor.constraint(equalTo: sessionPopup.centerYAnchor),
            split.topAnchor.constraint(equalTo: connectionButton.bottomAnchor, constant: 8),
            split.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            split.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            status.topAnchor.constraint(equalTo: split.bottomAnchor, constant: 6),
            status.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            reloadButton.leadingAnchor.constraint(equalTo: status.trailingAnchor, constant: 8),
            reloadButton.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
            reloadButton.centerYAnchor.constraint(equalTo: status.centerYAnchor),
            status.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -8),
        ])

        sidebar.onOpenDatabase = { [weak self] name, done in
            self?.loadCollections(database: name, done: done)
        }
        sidebar.onSelectCollection = { [weak self] database, collection in
            self?.loadDocuments(database: database, collection: collection)
        }

        content.layoutSubtreeIfNeeded()
        split.setPosition(240, ofDividerAt: 0)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func ready(rpc: RpcClient) {
        self.rpc = rpc
        if let favorite = store.lastFavorite() {
            connect(favorite, secrets: ConnectSecrets(
                password: store.secret(favorite.id, kind: .password) ?? "",
                passphrase: store.secret(favorite.id, kind: .passphrase) ?? "",
                sshPassword: store.secret(favorite.id, kind: .sshPassword) ?? ""
            ))
        } else {
            showStatus("sidecar prêt", ok: true)
        }
    }

    func showStatus(_ text: String, ok: Bool) {
        status.stringValue = text
        status.textColor = ok ? .labelColor : .systemRed
    }

    @objc private func showConnectionSheet(_ sender: Any?) {
        guard let window else { return }
        connectionSheet?.present(on: window)
    }

    @objc private func sessionChanged(_ sender: Any?) {
        guard !suppressPopup else { return }
        guard let id = sessionPopup.selectedItem?.representedObject as? String, id != activeId else { return }
        activeId = id
        findToken += 1
        selection = nil
        reloadButton.isEnabled = false
        results.show(documents: [])
        applyChrome()
        listDatabases()
    }

    @objc private func closeSession(_ sender: Any?) {
        guard let rpc, let id = activeId else { return }
        rpc.request(method: "connections.disconnect", params: ["connection": id]) { [weak self] result in
            DispatchQueue.main.async {
                guard let self else { return }
                self.sessions.removeAll { $0.id == id }
                if self.activeId == id {
                    self.activeId = self.sessions.last?.id
                    self.findToken += 1
                    self.selection = nil
                    self.results.show(documents: [])
                    self.reloadButton.isEnabled = false
                    self.sidebar.setDatabases([])
                }
                self.refreshSessions()
                if case .failure(let error) = result {
                    self.showStatus(error.localizedDescription, ok: false)
                    return
                }
                if self.activeId != nil {
                    self.listDatabases()
                }
            }
        }
    }

    private func connect(_ favorite: Favorite, secrets: ConnectSecrets) {
        guard let rpc else { return }
        if let index = sessions.firstIndex(where: { $0.id == favorite.id }) {
            sessions[index] = favorite
        } else {
            sessions.append(favorite)
        }
        activeId = favorite.id
        findToken += 1
        selection = nil
        reloadButton.isEnabled = false
        results.show(documents: [])
        sidebar.setDatabases([])
        refreshSessions()
        showStatus("connexion…", ok: true)
        var params: [String: Any] = [
            "connection": favorite.id,
            "uri": favorite.uri,
            "readOnly": favorite.readOnly,
        ]
        if !favorite.user.isEmpty {
            params["user"] = favorite.user
            params["password"] = secrets.password
        }
        if let ssh = favorite.ssh {
            var tunnel: [String: Any] = [
                "host": ssh.host,
                "mongoHost": ssh.mongoHost,
                "mongoPort": ssh.mongoPort,
            ]
            if !ssh.user.isEmpty { tunnel["user"] = ssh.user }
            if !secrets.passphrase.isEmpty { tunnel["passphrase"] = secrets.passphrase }
            if !secrets.sshPassword.isEmpty { tunnel["password"] = secrets.sshPassword }
            params["ssh"] = tunnel
        }
        let requested = favorite.id
        rpc.request(method: "connections.connect", params: params) { [weak self] result in
            DispatchQueue.main.async {
                guard let self else { return }
                switch result {
                case .success:
                    if self.store.contains(favorite.id) {
                        try? self.store.markLast(favorite.id)
                    }
                    guard self.activeId == requested else { return }
                    self.findToken += 1
                    self.listDatabases()
                case .failure(let error):
                    self.sessions.removeAll { $0.id == requested }
                    if self.activeId == requested {
                        self.activeId = self.sessions.last?.id
                        self.sidebar.setDatabases([])
                    }
                    self.refreshSessions()
                    self.showStatus(error.localizedDescription, ok: false)
                    if self.activeId != nil {
                        self.listDatabases()
                    }
                }
            }
        }
    }

    private func refreshSessions() {
        suppressPopup = true
        sessionPopup.removeAllItems()
        if sessions.count > 1 {
            for favorite in sessions {
                let title = favorite.readOnly ? "\(favorite.name) · lecture seule" : favorite.name
                let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                if let color = favoriteColor(favorite.color) {
                    item.attributedTitle = NSAttributedString(
                        string: title,
                        attributes: [.foregroundColor: color]
                    )
                }
                item.representedObject = favorite.id
                sessionPopup.menu?.addItem(item)
            }
            if let activeId, let item = sessionPopup.itemArray.first(where: { $0.representedObject as? String == activeId }) {
                sessionPopup.select(item)
            }
            sessionPopup.isHidden = false
            popupWidth?.constant = 220
        } else {
            sessionPopup.isHidden = true
            popupWidth?.constant = 0
        }
        suppressPopup = false
        closeSessionButton.isEnabled = activeId != nil
        applyChrome()
    }

    private func applyChrome() {
        guard let favorite = sessions.first(where: { $0.id == activeId }) else {
            connectionLabel.stringValue = "Aucune connexion"
            connectionLabel.textColor = .labelColor
            colorBar.layer?.backgroundColor = NSColor.clear.cgColor
            window?.title = "MongoExplorer"
            return
        }
        connectionLabel.stringValue = favorite.readOnly ? "\(favorite.name) · lecture seule" : favorite.name
        let color = favoriteColor(favorite.color)
        connectionLabel.textColor = color ?? .labelColor
        colorBar.layer?.backgroundColor = (color ?? NSColor.clear).cgColor
        window?.title = favorite.name
    }

    @objc private func reloadPage(_ sender: Any?) {
        guard let selection else { return }
        loadDocuments(database: selection.database, collection: selection.collection)
    }

    private func listDatabases() {
        guard let rpc, let id = activeId else { return }
        rpc.request(method: "databases.list", params: ["connection": id]) { [weak self] result in
            DispatchQueue.main.async {
                guard let self, self.activeId == id else { return }
                switch result {
                case .success(let value):
                    let names = stringList(value)
                    self.selection = nil
                    self.reloadButton.isEnabled = false
                    self.results.show(documents: [])
                    self.sidebar.setDatabases(names)
                    self.showStatus(countText(names.count, one: "base", many: "bases"), ok: true)
                case .failure(let error):
                    self.showStatus(error.localizedDescription, ok: false)
                }
            }
        }
    }

    private func loadCollections(database: String, done: @escaping ([String]?) -> Void) {
        guard let rpc, let id = activeId else {
            done(nil)
            return
        }
        rpc.request(method: "collections.list", params: ["connection": id, "database": database]) { [weak self] result in
            DispatchQueue.main.async {
                guard let self, self.activeId == id else {
                    done(nil)
                    return
                }
                switch result {
                case .success(let value):
                    done(stringList(value))
                case .failure(let error):
                    self.showStatus(error.localizedDescription, ok: false)
                    done(nil)
                }
            }
        }
    }

    private func loadDocuments(database: String, collection: String) {
        guard let rpc, let id = activeId else { return }
        findToken += 1
        let token = findToken
        selection = (database, collection)
        reloadButton.isEnabled = true
        showStatus("lecture…", ok: true)
        rpc.request(
            method: "documents.find",
            params: ["connection": id, "database": database, "collection": collection, "limit": 50]
        ) { [weak self] result in
            DispatchQueue.main.async {
                guard let self, self.findToken == token, self.activeId == id else { return }
                switch result {
                case .success(let value):
                    let documents = documentList(value)
                    self.results.show(documents: documents)
                    self.showStatus(countText(documents.count, one: "document", many: "documents"), ok: true)
                case .failure(let error):
                    self.showStatus(error.localizedDescription, ok: false)
                }
            }
        }
    }
}

func stringList(_ value: Any) -> [String] {
    (value as? [Any])?.compactMap { $0 as? String } ?? []
}

func documentList(_ value: Any) -> [[String: Any]] {
    let object = value as? [String: Any]
    return (object?["documents"] as? [Any])?.compactMap { $0 as? [String: Any] } ?? []
}

func countText(_ count: Int, one: String, many: String) -> String {
    "\(count) \(count > 1 ? many : one)"
}
