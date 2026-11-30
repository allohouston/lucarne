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
final class SettingsController: NSWindowController, NSTextFieldDelegate {
    /// Called when the journal cap changes, to apply it without relaunching.
    var onJournalLimit: ((Int) -> Void)?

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
        let defaults = Self.help(String(localized: "Les délais d’un favori, dans sa section avancée, priment sur ceux-ci. Vide : valeur par défaut."))

        let stack = NSStackView(views: [defaults, grid, message])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
        stack.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView()
        content.addSubview(stack)
        window.contentView = content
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

    @objc private func destructiveChanged(_ sender: NSButton) {
        UserDefaults.standard.set(sender.state == .on, forKey: AppSettings.allowDestructiveKey)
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

    func controlTextDidEndEditing(_ obj: Notification) {
        guard let field = obj.object as? NSTextField else { return }
        let text = field.stringValue.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
        message.stringValue = ""
        if field === journalField {
            if text.isEmpty {
                UserDefaults.standard.removeObject(forKey: AppSettings.journalLimitKey)
            } else if let value = Int(text.replacingOccurrences(of: " ", with: "")), SwiftEngine.journalLimits.contains(value) {
                UserDefaults.standard.set(value, forKey: AppSettings.journalLimitKey)
            } else {
                message.stringValue = String(localized: "Plafond du journal : un nombre entre 0 et 1 000 000.")
                return
            }
            onJournalLimit?(AppSettings.journalLimit)
            return
        }
        let key = field === connectField ? AppSettings.connectTimeoutKey
            : field === selectionField ? AppSettings.serverSelectionTimeoutKey : AppSettings.socketTimeoutKey
        if text.isEmpty {
            UserDefaults.standard.removeObject(forKey: key)
        } else if let value = Double(text), value.isFinite, value > 0, value <= 3600 {
            UserDefaults.standard.set(value, forKey: key)
        } else {
            message.stringValue = String(localized: "Délai : un nombre de secondes entre 0 et 3 600.")
        }
    }

    @objc private func languageChanged(_ sender: NSPopUpButton) {
        AppSettings.language = sender.selectedItem?.representedObject as? String
    }
}
