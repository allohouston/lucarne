import AppKit

final class MainWindowController: NSWindowController {
    private let uriField = NSTextField(string: "mongodb://127.0.0.1:27017")
    private let connectButton = NSButton(title: "Connecter", target: nil, action: nil)
    private let reloadButton = NSButton(title: "Recharger", target: nil, action: nil)
    private let sidebar = SidebarView()
    private let results = ResultsTable()
    private let status = NSTextField(labelWithString: "connexion au sidecar…")
    private var rpc: RpcClient?
    private var selection: (database: String, collection: String)?
    private var busy = false
    private var findToken = 0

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

        uriField.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        uriField.target = self
        uriField.action = #selector(connect(_:))
        uriField.translatesAutoresizingMaskIntoConstraints = false

        connectButton.target = self
        connectButton.action = #selector(connect(_:))
        connectButton.bezelStyle = .rounded
        connectButton.translatesAutoresizingMaskIntoConstraints = false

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
        content.addSubview(uriField)
        content.addSubview(connectButton)
        content.addSubview(split)
        content.addSubview(status)
        content.addSubview(reloadButton)
        window.contentView = content

        NSLayoutConstraint.activate([
            uriField.topAnchor.constraint(equalTo: content.topAnchor, constant: 8),
            uriField.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            connectButton.leadingAnchor.constraint(equalTo: uriField.trailingAnchor, constant: 8),
            connectButton.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
            connectButton.centerYAnchor.constraint(equalTo: uriField.centerYAnchor),
            split.topAnchor.constraint(equalTo: uriField.bottomAnchor, constant: 8),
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
        showStatus("sidecar prêt", ok: true)
    }

    func showStatus(_ text: String, ok: Bool) {
        status.stringValue = text
        status.textColor = ok ? .labelColor : .systemRed
    }

    @objc private func connect(_ sender: Any?) {
        let uri = uriField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !uri.isEmpty, let rpc, !busy else { return }
        busy = true
        findToken += 1
        showStatus("connexion…", ok: true)
        rpc.request(method: "connections.connect", params: ["uri": uri]) { [weak self] result in
            DispatchQueue.main.async {
                guard let self else { return }
                switch result {
                case .success:
                    self.findToken += 1
                    self.listDatabases()
                case .failure(let error):
                    self.busy = false
                    self.showStatus(error.localizedDescription, ok: false)
                }
            }
        }
    }

    @objc private func reloadPage(_ sender: Any?) {
        guard let selection else { return }
        loadDocuments(database: selection.database, collection: selection.collection)
    }

    private func listDatabases() {
        guard let rpc else { return }
        rpc.request(method: "databases.list") { [weak self] result in
            DispatchQueue.main.async {
                guard let self else { return }
                self.busy = false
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
        guard let rpc else {
            done(nil)
            return
        }
        rpc.request(method: "collections.list", params: ["database": database]) { [weak self] result in
            DispatchQueue.main.async {
                switch result {
                case .success(let value):
                    done(stringList(value))
                case .failure(let error):
                    self?.showStatus(error.localizedDescription, ok: false)
                    done(nil)
                }
            }
        }
    }

    private func loadDocuments(database: String, collection: String) {
        guard let rpc else { return }
        findToken += 1
        let token = findToken
        selection = (database, collection)
        reloadButton.isEnabled = true
        showStatus("lecture…", ok: true)
        rpc.request(
            method: "documents.find",
            params: ["database": database, "collection": collection, "limit": 50]
        ) { [weak self] result in
            DispatchQueue.main.async {
                guard let self, self.findToken == token else { return }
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
