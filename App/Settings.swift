import AppKit
import Engine

/// What the Settings window stores. A favorite's own timeouts win over these defaults.
enum AppSettings {
    static let connectTimeoutKey = "settings.connectTimeout"
    static let serverSelectionTimeoutKey = "settings.serverSelectionTimeout"
    static let socketTimeoutKey = "settings.socketTimeout"
    static let journalLimitKey = "settings.journalLimit"
    static let defaultJournalLimit = 10_000
    static let allowDestructiveKey = "settings.allowDestructive"

    /// Dropping a database, a collection or an index, and emptying a collection. Off by default: Lucarne is used on
    /// production data, and these cannot be undone from the journal.
    static var allowDestructive: Bool { UserDefaults.standard.bool(forKey: allowDestructiveKey) }

    static var connectTimeout: Double? { seconds(connectTimeoutKey) }
    static var serverSelectionTimeout: Double? { seconds(serverSelectionTimeoutKey) }
    static var socketTimeout: Double? { seconds(socketTimeoutKey) }

    static var journalLimit: Int {
        guard let value = UserDefaults.standard.object(forKey: journalLimitKey) as? Int,
              SwiftEngine.journalLimits.contains(value) else { return defaultJournalLimit }
        return value
    }

    private static func seconds(_ key: String) -> Double? {
        guard let value = UserDefaults.standard.object(forKey: key) as? Double, value.isFinite, value > 0 else { return nil }
        return value
    }

    /// The language the app runs in: nil follows the system, else a language code. Read at launch.
    static var language: String? {
        get {
            guard UserDefaults.standard.persistentDomain(forName: Bundle.main.bundleIdentifier ?? "")?["AppleLanguages"] != nil
            else { return nil }
            return (UserDefaults.standard.array(forKey: "AppleLanguages") as? [String])?.first
        }
        set {
            if let newValue {
                UserDefaults.standard.set([newValue], forKey: "AppleLanguages")
            } else {
                UserDefaults.standard.removeObject(forKey: "AppleLanguages")
            }
        }
    }
}

/// Settings: default timeouts, journal cap, language.
final class SettingsController: NSWindowController, NSTextFieldDelegate, NSWindowDelegate, NSTabViewDelegate {
    enum Tab: Int {
        case general, agents
    }

    /// Called when the journal cap changes, to apply it without relaunching.
    var onJournalLimit: ((Int) -> Void)?
    /// Asks the main window to choose the collections of a connection exposed to agents.
    var onEditExposure: ((String) -> Void)? {
        didSet { agentsView.onEditExposure = { [weak self] id in self?.onEditExposure?(id) } }
    }

    private let tabView = NSTabView()
    private let agentsView = AgentSettingsView()

    private let connectField = NSTextField()
    private let selectionField = NSTextField()
    private let socketField = NSTextField()
    private let journalField = NSTextField()
    private let languagePopup = NSPopUpButton()
    private let destructiveBox = NSButton(checkboxWithTitle: String(localized: "Autoriser les opérations destructives"), target: nil, action: nil)
    private let message = NSTextField(labelWithString: "")
    private static let languages: [(String?, String)] = [(nil, String(localized: "Langue du système")), ("fr", "Français"), ("en", "English")]

    init() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 300),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = String(localized: "Réglages")
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self

        let fields: [(NSTextField, String, String, String)] = [
            (connectField, AppSettings.connectTimeoutKey, "4", String(localized: "Délai de connexion (s)")),
            (selectionField, AppSettings.serverSelectionTimeoutKey, String(localized: "20 par tunnel SSH"), String(localized: "Sélection du serveur (s)")),
            (socketField, AppSettings.socketTimeoutKey, String(localized: "aucun"), String(localized: "Délai socket (s)")),
        ]
        var rows: [[NSView]] = []
        for (field, key, placeholder, title) in fields {
            field.placeholderString = placeholder
            field.stringValue = (UserDefaults.standard.object(forKey: key) as? Double).map(Self.secondsText) ?? ""
            field.setAccessibilityLabel(title)
            rows.append([Self.label(title), field])
        }
        journalField.placeholderString = grouped(AppSettings.defaultJournalLimit)
        journalField.stringValue = UserDefaults.standard.object(forKey: AppSettings.journalLimitKey) != nil
            ? String(AppSettings.journalLimit) : ""
        journalField.setAccessibilityLabel(String(localized: "Plafond du journal, en documents"))
        rows.append([Self.label(String(localized: "Plafond du journal (documents)")), journalField])
        let journalHelp = Self.help(
            String(localized: "Au-delà, une écriture en masse demande confirmation avant de journaliser tous les documents ; une écriture d’un document est refusée.")
        )
        rows.append([NSGridCell.emptyContentView, journalHelp])

        for (code, title) in Self.languages {
            languagePopup.addItem(withTitle: title)
            languagePopup.lastItem?.representedObject = code
        }
        languagePopup.selectItem(at: Self.languages.firstIndex { $0.0 == AppSettings.language } ?? 0)
        destructiveBox.state = AppSettings.allowDestructive ? .on : .off
        destructiveBox.target = self
        destructiveBox.action = #selector(destructiveChanged(_:))
        rows.append([Self.label(String(localized: "Sécurité")), destructiveBox])
        let destructiveHelp = Self.help(String(localized: "Montre « Supprimer la base », « Supprimer la collection », « Vider la collection » et « Supprimer l’index ». Désactivé par défaut : ces opérations ne s’annulent pas."))
        rows.append([NSGridCell.emptyContentView, destructiveHelp])
        languagePopup.target = self
        languagePopup.action = #selector(languageChanged(_:))
        languagePopup.setAccessibilityLabel(String(localized: "Langue de l’app"))
        rows.append([Self.label(String(localized: "Langue")), languagePopup])
        rows.append([NSGridCell.emptyContentView, Self.help(String(localized: "Prend effet au prochain lancement."))])

        for field in [connectField, selectionField, socketField, journalField] {
            field.delegate = self
            field.widthAnchor.constraint(equalToConstant: 180).isActive = true
        }
        let grid = NSGridView(views: rows)
        grid.column(at: 0).xPlacement = .trailing
        grid.rowSpacing = 8
        grid.columnSpacing = 10
        message.textColor = .systemRed
        message.font = .systemFont(ofSize: 12)
        let defaults = Self.help(String(localized: "Les délais d’une connexion, dans sa section Avancé, priment sur ceux-ci. Vide : valeur par défaut."))

        let stack = NSStackView(views: [defaults, grid, message])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
        stack.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView()
        content.addSubview(stack)
        let general = NSTabViewItem(identifier: Tab.general.rawValue)
        general.label = String(localized: "Général")
        general.view = content
        let agents = NSTabViewItem(identifier: Tab.agents.rawValue)
        agents.label = String(localized: "Agents (MCP)")
        agents.view = agentsView
        tabView.addTabViewItem(general)
        tabView.addTabViewItem(agents)
        tabView.delegate = self
        window.contentView = tabView
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            defaults.widthAnchor.constraint(equalToConstant: 480),
            journalHelp.widthAnchor.constraint(equalToConstant: 300),
            destructiveHelp.widthAnchor.constraint(equalToConstant: 300),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func select(_ tab: Tab) {
        tabView.selectTabViewItem(at: tab.rawValue)
        fit()
    }

    func tabView(_ tabView: NSTabView, didSelect tabViewItem: NSTabViewItem?) {
        if tabViewItem?.view === agentsView { agentsView.reload() }
        fit()
    }

    /// The window takes the size of the tab shown, its top left corner staying in place.
    private func fit() {
        guard let window, let view = tabView.selectedTabViewItem?.view else { return }
        view.layoutSubtreeIfNeeded()
        let size = view.fittingSize
        let chrome = NSSize(width: 24, height: 60)
        let content = NSSize(width: max(size.width + chrome.width, 520), height: size.height + chrome.height)
        var frame = window.frameRect(forContentRect: NSRect(origin: .zero, size: content))
        frame.origin = NSPoint(x: window.frame.minX, y: window.frame.maxY - frame.height)
        window.setFrame(frame, display: true, animate: window.isVisible)
    }

    override func showWindow(_ sender: Any?) {
        super.showWindow(sender)
        fit()
    }

    /// Turning it on asks first (Return keeps it off); turning it off does not.
    @objc private func destructiveChanged(_ sender: NSButton) {
        guard sender.state == .on, let window else {
            UserDefaults.standard.set(sender.state == .on, forKey: AppSettings.allowDestructiveKey)
            return
        }
        sender.state = .off
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "Autoriser les opérations destructives ?")
        alert.informativeText = String(
            localized: "Les menus permettront de supprimer des bases, des collections et des index, et de vider des collections, sur toutes les connexions qui ne sont pas en lecture seule. Ces opérations ne s’annulent pas depuis le journal."
        )
        let allow = alert.addButton(withTitle: String(localized: "Autoriser"))
        allow.hasDestructiveAction = true
        allow.keyEquivalent = ""
        let cancel = alert.addButton(withTitle: String(localized: "Annuler"))
        cancel.keyEquivalent = "\r"
        alert.beginSheetModal(for: window) { response in
            guard response == .alertFirstButtonReturn else { return }
            sender.state = .on
            UserDefaults.standard.set(true, forKey: AppSettings.allowDestructiveKey)
        }
    }

    private static func label(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 13)
        return label
    }

    private static func help(_ text: String) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = .systemFont(ofSize: 11)
        label.textColor = .secondaryLabelColor
        return label
    }

    private static func secondsText(_ value: Double) -> String {
        value == value.rounded() ? String(Int(value)) : String(value)
    }

    /// What a field holds once checked: nil to restore the default, or the value to store.
    private enum Entry {
        case empty
        case valid(Any)
        case invalid(String)
    }

    private func key(for field: NSTextField) -> String {
        field === journalField ? AppSettings.journalLimitKey
            : field === connectField ? AppSettings.connectTimeoutKey
            : field === selectionField ? AppSettings.serverSelectionTimeoutKey : AppSettings.socketTimeoutKey
    }

    private func check(_ field: NSTextField) -> Entry {
        let text = field.stringValue.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
        if text.isEmpty { return .empty }
        if field === journalField {
            let digits = text.replacingOccurrences(of: " ", with: "").replacingOccurrences(of: "\u{00A0}", with: "")
                .replacingOccurrences(of: "\u{202F}", with: "")
            guard let value = Int(digits), SwiftEngine.journalLimits.contains(value) else {
                return .invalid(String(localized: "Plafond du journal : un nombre entre 0 et 1 000 000."))
            }
            return .valid(value)
        }
        guard let value = Double(text), value.isFinite, value > 0, value <= 3600 else {
            return .invalid(String(localized: "Délai : un nombre de secondes supérieur à 0, au plus 3 600."))
        }
        return .valid(value)
    }

    /// Stores a valid value as soon as it is typed; an invalid one is only pointed out.
    private func apply(_ field: NSTextField) -> Bool {
        let key = key(for: field)
        switch check(field) {
        case .empty:
            UserDefaults.standard.removeObject(forKey: key)
        case .valid(let value):
            UserDefaults.standard.set(value, forKey: key)
        case .invalid(let text):
            message.stringValue = text
            return false
        }
        message.stringValue = ""
        if field === journalField { onJournalLimit?(AppSettings.journalLimit) }
        return true
    }

    /// The value stored for `field`, as the field shows it.
    private func storedText(_ field: NSTextField) -> String {
        if field === journalField {
            return UserDefaults.standard.object(forKey: AppSettings.journalLimitKey) != nil ? String(AppSettings.journalLimit) : ""
        }
        return (UserDefaults.standard.object(forKey: key(for: field)) as? Double).map(Self.secondsText) ?? ""
    }

    func controlTextDidChange(_ obj: Notification) {
        guard let field = obj.object as? NSTextField else { return }
        _ = apply(field)
    }

    /// Leaving a field with an invalid value puts back what is stored, and says so.
    func controlTextDidEndEditing(_ obj: Notification) {
        guard let field = obj.object as? NSTextField else { return }
        if !apply(field) {
            field.stringValue = storedText(field)
            message.stringValue += " " + String(localized: "Valeur précédente rétablie.")
        }
    }

    /// Closing with a field still being edited commits it like leaving the field.
    func windowWillClose(_ notification: Notification) {
        window?.makeFirstResponder(nil)
        message.stringValue = ""
    }

    /// The language is read at launch: offers to relaunch now, or to keep it for the next launch.
    @objc private func languageChanged(_ sender: NSPopUpButton) {
        let previous = AppSettings.language
        AppSettings.language = sender.selectedItem?.representedObject as? String
        guard AppSettings.language != previous, let window else { return }
        let alert = NSAlert()
        alert.messageText = String(localized: "Relancer Lucarne pour changer de langue ?")
        alert.informativeText = String(localized: "La nouvelle langue s’applique au prochain lancement de l’app.")
        alert.addButton(withTitle: String(localized: "Relancer maintenant"))
        alert.addButton(withTitle: String(localized: "Plus tard"))
        alert.beginSheetModal(for: window) { response in
            guard response == .alertFirstButtonReturn else { return }
            Self.relaunch()
        }
    }

    /// Opens a new instance of the app, then quits this one (which still asks about unsaved changes).
    private static func relaunch() {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration) { _, error in
            DispatchQueue.main.async {
                if let error {
                    NSAlert(error: error).runModal()
                    return
                }
                NSApp.terminate(nil)
            }
        }
    }
}
