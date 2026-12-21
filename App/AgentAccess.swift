import AppKit
import UserNotifications
import CryptoKit
import Engine

// The MCP server of Lucarne, app side: what is exposed, who may connect, what agents did, and the switch.
// The engine (`MCPServerCore`, `AgentGate`) guarantees the reads are reads; this file decides what they may reach.

extension Notification.Name {
    /// The MCP server started, stopped, failed, got a session, a read, or a pending request.
    static let agentsChanged = Notification.Name("lucarne.agents.changed")
    /// The collections exposed to agents changed.
    static let agentExposureChanged = Notification.Name("lucarne.agents.exposure")
    /// A call of an agent was logged.
    static let agentActivityLogged = Notification.Name("lucarne.agents.activity")
}

enum AgentSettings {
    static let startAtLaunchKey = "agents.startAtLaunch"
    /// A Debug build shares its preferences with the installed app (same bundle id) but listens on its own port,
    /// so that both can run side by side.
    #if DEBUG
    static let portKey = "agents.port.debug"
    #else
    static let portKey = "agents.port"
    #endif
    static let menuBarKey = "agents.menuBar"
    static let defaultLimitKey = "agents.defaultLimit"
    static let maxLimitKey = "agents.maxLimit"
    static let timeoutKey = "agents.timeout"
    #if DEBUG
    static let defaultPort = 47018
    #else
    static let defaultPort = 47017
    #endif
    static let ports = 1024 ... 65535

    static var port: Int {
        get {
            guard let value = UserDefaults.standard.object(forKey: portKey) as? Int, ports.contains(value) else { return defaultPort }
            return value
        }
        set { UserDefaults.standard.set(newValue, forKey: portKey) }
    }

    static var startAtLaunch: Bool {
        get { UserDefaults.standard.bool(forKey: startAtLaunchKey) }
        set { UserDefaults.standard.set(newValue, forKey: startAtLaunchKey) }
    }

    static var showsInMenuBar: Bool {
        get { UserDefaults.standard.bool(forKey: menuBarKey) }
        set { UserDefaults.standard.set(newValue, forKey: menuBarKey) }
    }

    static let writeConfirmKey = "agents.writeConfirmAbove"

    static var limits: AgentLimits {
        let defaults = UserDefaults.standard
        let base = AgentLimits()
        return AgentLimits(
            defaultLimit: defaults.object(forKey: defaultLimitKey) as? Int ?? base.defaultLimit,
            maxLimit: defaults.object(forKey: maxLimitKey) as? Int ?? base.maxLimit,
            maxTimeMS: (defaults.object(forKey: timeoutKey) as? Int).map { $0 * 1000 } ?? base.maxTimeMS,
            writeConfirmAbove: defaults.object(forKey: writeConfirmKey) as? Int ?? base.writeConfirmAbove
        )
    }
}

// MARK: - Exposed collections

/// The collections of each connection that agents may read, kept apart from the favorites: database → collections,
/// and the collections seen when the list was last edited, to point out the new ones.
struct AgentExposure: Codable, Equatable {
    var collections: [String: [String]] = [:]
    var known: [String: [String]] = [:]
    /// Set to read and write by the user. Ignored on a PRODUCTION or read-only connection.
    var write: Bool?

    var count: Int { collections.values.reduce(0) { $0 + $1.count } }
}

final class AgentExposureStore {
    static let shared = AgentExposureStore()

    private let url = ConnectionStore.defaultDirectory().appendingPathComponent("agents.json")
    private(set) var entries: [String: AgentExposure] = [:]

    private init() {
        if let data = try? Data(contentsOf: url), let decoded = try? JSONDecoder().decode([String: AgentExposure].self, from: data) {
            entries = decoded
        }
    }

    func exposure(_ id: String) -> AgentExposure? {
        entries[id]
    }

    func isExposed(_ id: String) -> Bool {
        (entries[id]?.count ?? 0) > 0
    }

    func scope(_ id: String) -> AgentScope? {
        guard let entry = entries[id], entry.count > 0 else { return nil }
        return AgentScope(collections: entry.collections.mapValues(Set.init))
    }

    func set(_ id: String, _ exposure: AgentExposure?) {
        entries[id] = exposure.flatMap { $0.count > 0 || !$0.known.isEmpty || $0.write == true ? $0 : nil }
        save()
        NotificationCenter.default.post(name: .agentExposureChanged, object: nil)
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(entries) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }
}

// MARK: - Connections a client used

/// The connections each client used, by client name: an agent still sees them once closed, and may ask to open them
/// again. Kept in the preferences.
final class AgentKnownConnections {
    static let shared = AgentKnownConnections()
    private static let key = "agents.knownConnections"

    private var stored: [String: [String]]

    private init() {
        stored = UserDefaults.standard.dictionary(forKey: Self.key) as? [String: [String]] ?? [:]
    }

    func ids(for client: String) -> Set<String> { Set(stored[client] ?? []) }

    func add(_ id: String, for client: String) {
        guard !(stored[client] ?? []).contains(id) else { return }
        stored[client, default: []].append(id)
        UserDefaults.standard.set(stored, forKey: Self.key)
    }
}

// MARK: - Clients and their tokens

/// A client allowed to connect (« Claude Code de Victor »). Only a hash of its token is kept: the token is shown
/// once, when it is created.
struct AgentClient: Codable, Equatable {
    var id: String
    var name: String
    var hash: String
    var created: Date
    var lastUsed: Date?
}

final class AgentClients {
    static let shared = AgentClients()
    private static let key = "agents.clients"

    private let lock = NSLock()
    private var stored: [AgentClient]

    private init() {
        let data = UserDefaults.standard.data(forKey: Self.key)
        stored = data.flatMap { try? JSONDecoder().decode([AgentClient].self, from: $0) } ?? []
    }

    var all: [AgentClient] { lock.withLock { stored } }

    /// A new client and its token, to show once.
    func create(name: String) -> (AgentClient, String) {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let token = "lucarne_" + Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        let client = AgentClient(id: UUID().uuidString, name: name, hash: Self.hash(token), created: Date(), lastUsed: nil)
        lock.withLock { stored.append(client) }
        save()
        return (client, token)
    }

    func revoke(_ id: String) {
        lock.withLock { stored.removeAll { $0.id == id } }
        save()
    }

    /// The client's name for a valid token; nil for an unknown or revoked one. Any thread.
    func client(forToken token: String) -> String? {
        let hash = Self.hash(token)
        let name: String? = lock.withLock {
            guard let index = stored.firstIndex(where: { $0.hash == hash }) else { return nil }
            if (stored[index].lastUsed.map { Date().timeIntervalSince($0) > 60 } ?? true) {
                stored[index].lastUsed = Date()
            }
            return stored[index].name
        }
        if name != nil { DispatchQueue.main.async { self.save() } }
        return name
    }

    private func save() {
        let data = lock.withLock { try? JSONEncoder().encode(stored) }
        UserDefaults.standard.set(data, forKey: Self.key)
    }

    private static func hash(_ token: String) -> String {
        SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - Activity log

struct AgentLogEntry: Codable, Equatable {
    var date: Date
    var client: String
    var tool: String
    var connection: String?
    var namespace: String?
    var detail: String?
    var returned: Int?
    var milliseconds: Int
    var outcome: String
    var message: String?
}

/// Every call of an agent, kept 30 days in a local file, the latest in memory for the Activity window.
final class AgentActivityLog {
    static let shared = AgentActivityLog()
    static let keptDays = 30
    private static let inMemory = 2_000

    private let url = ConnectionStore.defaultDirectory().appendingPathComponent("agents-activity.jsonl")
    private(set) var entries: [AgentLogEntry] = []
    private let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()

    private init() {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let limit = Date().addingTimeInterval(-Double(Self.keptDays) * 86_400)
        let lines = (try? String(contentsOf: url, encoding: .utf8))?.split(separator: "\n") ?? []
        let kept = lines.compactMap { try? decoder.decode(AgentLogEntry.self, from: Data($0.utf8)) }.filter { $0.date >= limit }
        entries = Array(kept.suffix(Self.inMemory))
        if kept.count < lines.count { rewrite(kept) }
    }

    /// Main thread.
    func append(_ entry: AgentLogEntry) {
        entries.append(entry)
        if entries.count > Self.inMemory { entries.removeFirst(entries.count - Self.inMemory) }
        if let data = try? encoder.encode(entry) {
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let handle = try? FileHandle(forWritingTo: url) {
                handle.seekToEndOfFile()
                handle.write(data + Data("\n".utf8))
                try? handle.close()
            } else {
                try? (data + Data("\n".utf8)).write(to: url)
            }
        }
        NotificationCenter.default.post(name: .agentActivityLogged, object: nil)
    }

    func clear() {
        entries = []
        try? FileManager.default.removeItem(at: url)
        NotificationCenter.default.post(name: .agentActivityLogged, object: nil)
    }

    private func rewrite(_ kept: [AgentLogEntry]) {
        let text = kept.compactMap { try? encoder.encode($0) }.compactMap { String(data: $0, encoding: .utf8) }.joined(separator: "\n")
        try? (text.isEmpty ? Data() : Data((text + "\n").utf8)).write(to: url, options: .atomic)
    }
}

// MARK: - The window that answers for the app

/// What the MCP server needs from the main window: the connections, and the user's answers. Main thread.
protocol AgentWindowHost: AnyObject {
    var agentFavorites: [Favorite] { get }
    func agentFolderName(_ favorite: Favorite) -> String?
    func agentIsOpen(_ id: String) -> Bool
    /// A session that reads asks to write from now on. `enable`: the connection is not set to read and write for
    /// agents yet; the user may set it for good. `reason`: the agent's words.
    func agentAskWrite(client: String, favorite: Favorite, reason: String?, enable: Bool, done: @escaping (Bool) -> Void)
    /// A delete, or a write above the limit.
    func agentConfirmWrite(client: String, favorite: Favorite, request: AgentWriteRequest, done: @escaping (Bool) -> Void)
    /// May `client` read these collections of `favorite`, for the session or always?
    func agentAskAccess(client: String, favorite: Favorite, request: AgentAccessRequest, done: @escaping (AgentAccessAnswer) -> Void)
    /// Asks to open `favorite` for `client`, then opens it (passphrase included) and reports the outcome.
    func agentAskOpen(client: String, favorite: Favorite, done: @escaping (AgentOpenResult) -> Void)
    func agentStateChanged()
    /// The connection and database of the open tab, if any.
    var agentCurrentDatabase: (id: String, database: String)? { get }
    /// Exposes every collection the database has now, or none of them.
    func agentExposeDatabase(id: String, database: String, expose: Bool)
    func editAgentExposure(_ id: String)
    /// Puts the main window in front, with the question sheet.
    func agentBringForward()
}

// MARK: - The switch

final class MCPController: NSObject, AgentHost {
    static let shared = MCPController()

    enum State: Equatable {
        case off
        case on
        case failed(String)
    }

    private(set) var state: State = .off
    weak var window: AgentWindowHost?
    private var engine: AppEngine?
    private var core: MCPServerCore?
    private var server: MCPHTTPServer?
    /// Reads running, by connection id (main thread).
    private(set) var reading: [String: Int] = [:]
    private(set) var readingLabel: String?
    /// Questions waiting for the user (main thread).
    private(set) var pending = 0
    private var statusItem: NSStatusItem?

    var isOn: Bool { state == .on }
    var sessions: [MCPServerCore.SessionInfo] { core?.openSessions ?? [] }
    var isReading: Bool { reading.values.contains { $0 > 0 } }
    var port: Int { server?.port ?? AgentSettings.port }

    func configure(engine: AppEngine) {
        self.engine = engine
        updateStatusItem()
        if AgentSettings.startAtLaunch { setEnabled(true) }
    }

    func toggle() {
        setEnabled(!isOn)
    }

    func setEnabled(_ enabled: Bool) {
        if enabled {
            guard !isOn, let engine else { return }
            let core = MCPServerCore(engine: engine.swiftEngine, host: self, version: About.version)
            core.onSessionsChanged = { [weak self] in DispatchQueue.main.async { self?.changed() } }
            let server = MCPHTTPServer(core: core) { AgentClients.shared.client(forToken: $0) }
            do {
                try server.start(port: AgentSettings.port)
                self.core = core
                self.server = server
                state = .on
                AgentNotifier.shared.requestPermission()
            } catch {
                state = .failed(error.localizedDescription)
            }
        } else {
            guard state != .off else { return }
            stopServer()
            state = .off
        }
        changed()
    }

    /// Turning off: the sessions end, the reads stop on the server, then the port is freed.
    private func stopServer() {
        core?.endAll()
        server?.stop()
        server = nil
        core = nil
        reading = [:]
        readingLabel = nil
        if let engine { Task { await engine.swiftEngine.cancelAgentQueries() } }
    }

    /// Off then on again, on the port now set; no session survives.
    func restart() {
        guard isOn || state != .off else { return }
        stopServer()
        state = .off
        setEnabled(true)
    }

    func endSession(_ id: String) {
        core?.endSession(id)
    }

    /// A connection closed: its approvals are withdrawn.
    func connectionClosed(_ id: String) {
        core?.forget(connection: id)
    }

    // MARK: Indicators

    func changed() {
        NSApp.dockTile.badgeLabel = isOn ? "MCP" : nil
        updateStatusItem()
        window?.agentStateChanged()
        NotificationCenter.default.post(name: .agentsChanged, object: nil)
    }

    /// One sentence for VoiceOver and the tooltips.
    var summary: String {
        switch state {
        case .off:
            return String(localized: "Serveur MCP éteint")
        case .failed(let message):
            return String(localized: "Serveur MCP en erreur : \(message)")
        case .on:
            var text = String(localized: "Serveur MCP activé")
            let count = sessions.count
            if count > 0 { text += ", " + countText(count, one: String(localized: "session"), many: String(localized: "sessions")) }
            if pending > 0 { text += ", " + String(localized: "demande en attente") }
            if let readingLabel, isReading { text += ". " + readingLabel }
            return text
        }
    }

    func updateStatusItem() {
        guard AgentSettings.showsInMenuBar else {
            if let statusItem { NSStatusBar.system.removeStatusItem(statusItem) }
            statusItem = nil
            return
        }
        let item = statusItem ?? NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem = item
        let image = NSImage(systemSymbolName: isOn ? "antenna.radiowaves.left.and.right" : "antenna.radiowaves.left.and.right.slash",
                            accessibilityDescription: summary)
        image?.isTemplate = true
        item.button?.image = image
        item.button?.toolTip = summary
        item.menu = makeMenu(includeSettings: true)
    }

    /// The menu of the toolbar button and of the menu bar icon.
    func makeMenu(includeSettings: Bool) -> NSMenu {
        let menu = NSMenu()
        let toggle = NSMenuItem(title: String(localized: "Serveur MCP activé"), action: #selector(toggleFromMenu(_:)), keyEquivalent: "")
        toggle.target = self
        toggle.state = isOn ? .on : .off
        menu.addItem(toggle)
        let status = NSMenuItem(title: summary, action: nil, keyEquivalent: "")
        status.isEnabled = false
        menu.addItem(status)
        if case .failed = state {
            let port = NSMenuItem(title: String(localized: "Changer de port…"), action: #selector(openSettings(_:)), keyEquivalent: "")
            port.target = self
            menu.addItem(port)
        }
        let sessions = self.sessions
        if !sessions.isEmpty {
            menu.addItem(.separator())
            let header = NSMenuItem(title: String(localized: "Sessions ouvertes"), action: nil, keyEquivalent: "")
            header.isEnabled = false
            menu.addItem(header)
            let names = Dictionary(uniqueKeysWithValues: (window?.agentFavorites ?? []).map { ($0.id, $0.name) })
            for session in sessions {
                let reads = session.connections.compactMap { id in names[id].map { session.writable.contains(id) ? "\($0) ✎" : $0 } }.sorted()
                let title = reads.isEmpty
                    ? session.client
                    : String(localized: "\(session.client) — \(reads.joined(separator: ", "))")
                let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                let submenu = NSMenu()
                for connection in session.connections.sorted(by: { (names[$0] ?? "") < (names[$1] ?? "") }) {
                    guard let name = names[connection] else { continue }
                    let writing = session.writable.contains(connection)
                    guard writing || writeAccess(connection).possible else { continue }
                    let item = NSMenuItem(
                        title: writing ? String(localized: "Repasser « \(name) » en lecture seule") : String(localized: "Autoriser l’écriture sur « \(name) »"),
                        action: #selector(toggleWriteFromMenu(_:)), keyEquivalent: ""
                    )
                    item.target = self
                    item.representedObject = [session.id, connection, writing ? "0" : "1"]
                    item.image = NSImage(systemSymbolName: writing ? "pencil.slash" : "pencil", accessibilityDescription: nil)
                    submenu.addItem(item)
                }
                if !submenu.items.isEmpty { submenu.addItem(.separator()) }
                let end = NSMenuItem(title: String(localized: "Couper cette session"), action: #selector(endSessionFromMenu(_:)), keyEquivalent: "")
                end.target = self
                end.representedObject = session.id
                submenu.addItem(end)
                item.submenu = submenu
                menu.addItem(item)
            }
        }
        if let window, let (id, database) = window.agentCurrentDatabase,
           let favorite = window.agentFavorites.first(where: { $0.id == id }) {
            menu.addItem(.separator())
            let exposed = AgentExposureStore.shared.exposure(id)?.collections[database]?.count ?? 0
            let known = AgentExposureStore.shared.exposure(id)?.known[database]?.count ?? 0
            let whole = exposed > 0 && exposed >= known
            let title = whole
                ? String(localized: "Ne plus exposer la base « \(database) »")
                : String(localized: "Laisser les agents lire toute la base « \(database) »")
            let item = NSMenuItem(title: title, action: #selector(exposeDatabaseFromMenu(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = [id, database, whole ? "0" : "1"]
            item.toolTip = String(localized: "Toutes les collections que la base a aujourd’hui, en lecture seule. Une collection créée plus tard restera cachée.")
            menu.addItem(item)
            let choose = NSMenuItem(title: String(localized: "Choisir les collections de « \(favorite.name) »…"), action: #selector(chooseFromMenu(_:)), keyEquivalent: "")
            choose.target = self
            choose.representedObject = id
            menu.addItem(choose)
        }
        menu.addItem(.separator())
        let activity = NSMenuItem(title: String(localized: "Activité MCP…"), action: #selector(AppDelegate.showAgentActivity(_:)), keyEquivalent: "")
        menu.addItem(activity)
        if includeSettings {
            let settings = NSMenuItem(title: String(localized: "Jetons et configuration…"), action: #selector(openSettings(_:)), keyEquivalent: "")
            settings.target = self
            menu.addItem(settings)
        }
        return menu
    }

    @objc private func exposeDatabaseFromMenu(_ sender: NSMenuItem) {
        guard let values = sender.representedObject as? [String], values.count == 3 else { return }
        window?.agentExposeDatabase(id: values[0], database: values[1], expose: values[2] == "1")
    }

    @objc private func chooseFromMenu(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        window?.editAgentExposure(id)
    }

    @objc private func toggleFromMenu(_ sender: Any?) {
        toggle()
    }

    @objc private func toggleWriteFromMenu(_ sender: NSMenuItem) {
        guard let values = sender.representedObject as? [String], values.count == 3 else { return }
        if values[2] == "1" { grantWrite(session: values[0], connection: values[1]) } else { revokeWrite(session: values[0], connection: values[1]) }
    }

    @objc private func endSessionFromMenu(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        endSession(id)
    }

    @objc func openSettings(_ sender: Any?) {
        (NSApp.delegate as? AppDelegate)?.showSettings(tab: .agents)
    }

    // MARK: AgentHost (called off the main thread)

    /// The open connections, and the closed ones this client used before.
    func agentConnections(client: String) async -> [AgentConnectionInfo] {
        await MainActor.run {
            guard let window else { return [] }
            let known = AgentKnownConnections.shared.ids(for: client)
            return window.agentFavorites.filter { window.agentIsOpen($0.id) || known.contains($0.id) }.map { favorite in
                AgentConnectionInfo(
                    id: favorite.id, name: favorite.name, folder: window.agentFolderName(favorite), production: favorite.production,
                    readOnly: favorite.readOnly,
                    open: window.agentIsOpen(favorite.id) && (engine?.swiftEngine.isConnected(favorite.id) ?? false)
                )
            }
        }
    }

    func agentScope(for connection: String) async -> AgentScope? {
        await MainActor.run { AgentExposureStore.shared.scope(connection) }
    }

    /// Asks the user through the window, counted as pending meanwhile; `fallback` when the connection is gone, and
    /// after `timeout` seconds without an answer.
    private func ask<Answer>(
        _ connection: AgentConnectionInfo, fallback: Answer, timeout: TimeInterval = 120,
        _ question: @escaping (AgentWindowHost, Favorite, @escaping (Answer) -> Void) -> Void
    ) async -> Answer {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async {
                guard let window = self.window, let favorite = window.agentFavorites.first(where: { $0.id == connection.id }) else {
                    continuation.resume(returning: fallback)
                    return
                }
                var answered = false
                let answer: (Answer) -> Void = { value in
                    guard !answered else { return }
                    answered = true
                    self.pending -= 1
                    self.changed()
                    continuation.resume(returning: self.isOn ? value : fallback)
                }
                self.pending += 1
                self.changed()
                question(window, favorite, answer)
                DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { answer(fallback) }
            }
        }
    }

    func agentRemember(client: String, connection: String) {
        DispatchQueue.main.async { AgentKnownConnections.shared.add(connection, for: client) }
    }

    /// Choosing in a list takes longer than a yes or no: five minutes.
    func agentRequestAccess(client: String, connection: AgentConnectionInfo, request: AgentAccessRequest) async -> AgentAccessAnswer {
        await ask(connection, fallback: .timeout, timeout: 300) { window, favorite, done in
            window.agentAskAccess(client: client, favorite: favorite, request: request, done: done)
        }
    }

    func agentWriteAccess(for connection: String) async -> AgentWriteAccess {
        await MainActor.run { writeAccess(connection) }
    }

    func agentOffersWrites() async -> Bool {
        await MainActor.run {
            (window?.agentFavorites ?? []).contains { writeAccess($0.id).possible }
        }
    }

    func agentApproveWrite(client: String, connection: AgentConnectionInfo, reason: String?) async -> Bool {
        await ask(connection, fallback: false) { window, favorite, done in
            let enable = self.writeAccess(favorite.id) == .onRequest
            window.agentAskWrite(client: client, favorite: favorite, reason: reason, enable: enable, done: done)
        }
    }

    func agentConfirmWrite(client: String, connection: AgentConnectionInfo, request: AgentWriteRequest) async -> Bool {
        await ask(connection, fallback: false) { window, favorite, done in
            window.agentConfirmWrite(client: client, favorite: favorite, request: request, done: done)
        }
    }

    /// Whether agents may write to a connection: neither PRODUCTION nor read-only; set to read and write, or else on
    /// the user's approval when an agent asks. The reason goes to the agent, in French like its other messages.
    func writeAccess(_ id: String) -> AgentWriteAccess {
        guard let favorite = window?.agentFavorites.first(where: { $0.id == id }) else { return .refused("connexion introuvable") }
        if favorite.production { return .refused("connexion marquée PRODUCTION dans Lucarne") }
        if favorite.readOnly { return .refused("connexion en lecture seule") }
        return AgentExposureStore.shared.exposure(id)?.write == true ? .allowed : .onRequest
    }

    /// A session may write to this connection.
    func isWriting(_ id: String) -> Bool { sessions.contains { $0.writable.contains(id) } }
    var anyWriting: Bool { sessions.contains { !$0.writable.isEmpty } }

    func grantWrite(session: String, connection: String) {
        guard writeAccess(connection).possible else { return }
        core?.grantWrite(session: session, connection: connection)
    }

    func revokeWrite(session: String, connection: String) {
        core?.revokeWrite(session: session, connection: connection)
    }

    func agentOpen(client: String, connection: AgentConnectionInfo) async -> AgentOpenResult {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async {
                guard let window = self.window, let favorite = window.agentFavorites.first(where: { $0.id == connection.id }) else {
                    continuation.resume(returning: .failed(String(localized: "connexion introuvable")))
                    return
                }
                var answered = false
                let answer: (AgentOpenResult) -> Void = { result in
                    guard !answered else { return }
                    answered = true
                    self.pending -= 1
                    self.changed()
                    continuation.resume(returning: result)
                }
                self.pending += 1
                self.changed()
                window.agentAskOpen(client: client, favorite: favorite, done: answer)
                DispatchQueue.main.asyncAfter(deadline: .now() + 120) { answer(.timeout) }
            }
        }
    }

    func agentDidStart(client: String, connection: String, namespace: String?) {
        DispatchQueue.main.async {
            self.reading[connection, default: 0] += 1
            self.readingLabel = String(localized: "\(client) lit \(namespace ?? "")")
            self.changed()
        }
    }

    func agentDidFinish(_ activity: AgentActivity) {
        DispatchQueue.main.async {
            if let id = activity.connectionId, activity.namespace != nil, let count = self.reading[id], count > 0,
               ["find", "count", "distinct", "aggregate", "schema", "list_indexes", "explain"].contains(activity.tool) {
                self.reading[id] = count - 1 == 0 ? nil : count - 1
            }
            AgentActivityLog.shared.append(AgentLogEntry(
                date: activity.date, client: activity.client, tool: activity.tool, connection: activity.connection,
                namespace: activity.namespace, detail: activity.detail, returned: activity.returned,
                milliseconds: activity.milliseconds, outcome: activity.outcome.rawValue, message: activity.message
            ))
            self.changed()
        }
    }

    func agentLimits() -> AgentLimits {
        AgentSettings.limits
    }

    /// The connections currently read by an agent, and the ones approved for a session (main thread).
    func isReading(_ id: String) -> Bool { (reading[id] ?? 0) > 0 }
    func isApproved(_ id: String) -> Bool { sessions.contains { $0.connections.contains(id) } }
}

// MARK: - Notifications

/// A question from an agent while Lucarne is in the background: a system notification with its sound, and the Dock
/// icon bouncing until the user answers. Never brings the window forward by itself: that would cut into what the
/// user is typing. Clicking the notification does.
final class AgentNotifier: NSObject, UNUserNotificationCenterDelegate {
    static let shared = AgentNotifier()

    private let identifier = "agent.question"
    private var attention: Int?
    private var center: UNUserNotificationCenter { .current() }

    /// Set at launch, so that a click on a notification is handled even when it relaunches the app.
    func install() {
        center.delegate = self
    }

    /// Asked when the server is turned on: the system shows its prompt once.
    func requestPermission() {
        center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    func questionShown(title: String, body: String) {
        guard !NSApp.isActive else { return }
        attention = NSApp.requestUserAttention(.criticalRequest)
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        center.add(UNNotificationRequest(identifier: identifier, content: content, trigger: nil))
    }

    func questionAnswered() {
        if let attention { NSApp.cancelUserAttentionRequest(attention) }
        attention = nil
        center.removeDeliveredNotifications(withIdentifiers: [identifier])
        center.removePendingNotificationRequests(withIdentifiers: [identifier])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        DispatchQueue.main.async {
            NSApp.activate()
            MCPController.shared.window?.agentBringForward()
            completionHandler()
        }
    }

    /// In the foreground the sheet is already in sight.
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([])
    }
}
