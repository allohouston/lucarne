import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation {
    /// The page « Aide de Lucarne » opens.
    static let supportURL = URL(string: "https://getlucarne.app/support/")!

    private var window: MainWindowController!
    private let engine = AppEngine()
    private var settings: SettingsController?
    private var licenses: LicensesController?
    private var agentActivity: AgentActivityController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        installMenus()
        AgentNotifier.shared.install()
        window = MainWindowController()
        window.showWindow(nil)
        NSApp.activate()

        window.ready(rpc: engine)
        MCPController.shared.window = window
        MCPController.shared.configure(engine: engine)
    }

    @objc func showAbout(_ sender: Any?) {
        About.show()
    }

    @objc func showLicenses(_ sender: Any?) {
        if licenses == nil {
            let controller = LicensesController()
            // Centered the first time only; afterwards it comes back where it was left, also after a relaunch.
            if controller.window?.setFrameUsingName("Lucarne.licenses") != true { controller.window?.center() }
            controller.window?.setFrameAutosaveName("Lucarne.licenses")
            licenses = controller
        }
        licenses?.showWindow(nil)
    }

    @objc func showSettings(_ sender: Any?) {
        showSettings(tab: nil)
    }

    func showSettings(tab: SettingsController.Tab?) {
        let created = settings == nil
        let controller = settings ?? SettingsController()
        controller.onJournalLimit = { [weak self] limit in self?.engine.journalLimit = limit }
        controller.onEditExposure = { [weak self] id in self?.window.editAgentExposure(id) }
        settings = controller
        if let tab { controller.select(tab) }
        // Centered once; afterwards the window comes back where it was left.
        if created { controller.window?.center() }
        controller.showWindow(nil)
    }

    @objc func showAgentActivity(_ sender: Any?) {
        if agentActivity == nil {
            let controller = AgentActivityController()
            if controller.window?.setFrameUsingName("Lucarne.agentActivity") != true { controller.window?.center() }
            controller.window?.setFrameAutosaveName("Lucarne.agentActivity")
            agentActivity = controller
        }
        agentActivity?.showWindow(nil)
    }

    @objc func toggleAgentServer(_ sender: Any?) {
        MCPController.shared.toggle()
    }

    /// ⌘W closes what is in front: the current tab in the main window, else the key window (Settings, Console…).
    @objc func closeFrontmost(_ sender: Any?) {
        guard let key = NSApp.keyWindow else { return }
        if let main = key.windowController as? MainWindowController {
            main.closeCurrentTab(sender)
        } else {
            key.performClose(sender)
        }
    }

    @objc func showHelp(_ sender: Any?) {
        NSWorkspace.shared.open(Self.supportURL)
    }

    // MARK: - Pagination from the keyboard

    /// ⌘← ⌘→ ⌥⌘← ⌥⌘→ turn the pages of the results; typed in a text (query field, JSON editor), ⌘← and ⌘→
    /// keep their meaning there: start and end of the line.
    @objc func pageFirst(_ sender: Any?) { page(#selector(MainWindowController.showFirstPage(_:)), text: nil) }
    @objc func pagePrevious(_ sender: Any?) {
        page(#selector(MainWindowController.showPreviousPage(_:)), text: #selector(NSResponder.moveToBeginningOfLine(_:)))
    }
    @objc func pageNext(_ sender: Any?) {
        page(#selector(MainWindowController.showNextPage(_:)), text: #selector(NSResponder.moveToEndOfLine(_:)))
    }
    @objc func pageLast(_ sender: Any?) { page(#selector(MainWindowController.showLastPage(_:)), text: nil) }

    private static let pageActions: [Selector: Selector] = [
        #selector(pageFirst(_:)): #selector(MainWindowController.showFirstPage(_:)),
        #selector(pagePrevious(_:)): #selector(MainWindowController.showPreviousPage(_:)),
        #selector(pageNext(_:)): #selector(MainWindowController.showNextPage(_:)),
        #selector(pageLast(_:)): #selector(MainWindowController.showLastPage(_:)),
    ]

    private var focusedText: NSTextView? {
        NSApp.keyWindow?.firstResponder as? NSTextView
    }

    private func page(_ action: Selector, text: Selector?) {
        if let text, let view = focusedText, NSApp.currentEvent?.type == .keyDown {
            view.doCommand(by: text)
            return
        }
        guard let main = NSApp.keyWindow?.windowController as? MainWindowController else { return }
        NSApp.sendAction(action, to: main, from: nil)
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.action == #selector(toggleAgentServer(_:)) {
            item.state = MCPController.shared.isOn ? .on : .off
            return true
        }
        guard let action = item.action, let pageAction = Self.pageActions[action] else { return true }
        // Off while a text has the keys: they then reach it untouched.
        guard let main = NSApp.keyWindow?.windowController as? MainWindowController else { return false }
        let probe = NSMenuItem(title: item.title, action: pageAction, keyEquivalent: "")
        return main.validateMenuItem(probe)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    /// Asks first when connections or tabs are open, then closes every connection before quitting.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let window else { return .terminateNow }
        window.confirmQuit { [weak self] confirmed in
            guard confirmed, let self else {
                NSApp.reply(toApplicationShouldTerminate: false)
                return
            }
            self.window.persistWorkbenchState()
            self.engine.closeAll(timeout: 3) {
                NSApp.reply(toApplicationShouldTerminate: true)
            }
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        window?.persistWorkbenchState()
    }

    private func installMenus() {
        let main = NSMenu()

        let appItem = NSMenuItem()
        main.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: String(localized: "À propos de \(About.name)"), action: #selector(showAbout(_:)), keyEquivalent: "")
        appMenu.addItem(withTitle: String(localized: "Licences tierces…"), action: #selector(showLicenses(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: String(localized: "Réglages…"), action: #selector(showSettings(_:)), keyEquivalent: ",")
        let agents = appMenu.addItem(
            withTitle: String(localized: "Serveur MCP activé"), action: #selector(toggleAgentServer(_:)), keyEquivalent: "m"
        )
        agents.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: String(localized: "Masquer \(About.name)"), action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let hideOthers = appMenu.addItem(
            withTitle: String(localized: "Masquer les autres"), action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h"
        )
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(withTitle: String(localized: "Tout afficher"), action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: String(localized: "Quitter \(About.name)"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu

        // MainWindowController implements « newConnection: » and « importIntoCurrent: », reached through the
        // responder chain: named by selector so that this menu does not depend on their declaration.
        let fileItem = NSMenuItem(title: String(localized: "Fichier"), action: nil, keyEquivalent: "")
        main.addItem(fileItem)
        let fileMenu = NSMenu(title: String(localized: "Fichier"))
        fileMenu.addItem(withTitle: String(localized: "Nouvelle connexion…"), action: Selector(("newConnection:")), keyEquivalent: "n")
        fileMenu.addItem(
            withTitle: String(localized: "Ouvrir une connexion…"), action: #selector(MainWindowController.showConnectionSheet(_:)), keyEquivalent: "o"
        )
        fileMenu.addItem(.separator())
        fileMenu.addItem(withTitle: String(localized: "Importer…"), action: Selector(("importIntoCurrent:")), keyEquivalent: "i")
        let export = fileMenu.addItem(withTitle: String(localized: "Exporter…"), action: #selector(MainWindowController.exportDocuments(_:)), keyEquivalent: "e")
        export.keyEquivalentModifierMask = [.command, .shift]
        fileMenu.addItem(.separator())
        fileMenu.addItem(withTitle: String(localized: "Fermer"), action: #selector(closeFrontmost(_:)), keyEquivalent: "w")
        fileItem.submenu = fileMenu

        // The standard Edit menu: without it, Cmd-V, Cmd-X, Cmd-A and Cmd-Z reach no text view.
        let editItem = NSMenuItem(title: String(localized: "Édition"), action: nil, keyEquivalent: "")
        main.addItem(editItem)
        let editMenu = NSMenu(title: String(localized: "Édition"))
        editMenu.addItem(withTitle: String(localized: "Annuler"), action: Selector(("undo:")), keyEquivalent: "z")
        let redo = editMenu.addItem(withTitle: String(localized: "Rétablir"), action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: String(localized: "Couper"), action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: String(localized: "Copier"), action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: String(localized: "Coller"), action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: String(localized: "Tout sélectionner"), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenu.addItem(.separator())
        // Reaches the text view that has the focus and a find bar: the JSON editor among others.
        let find = editMenu.addItem(
            withTitle: String(localized: "Rechercher…"), action: #selector(NSResponder.performTextFinderAction(_:)), keyEquivalent: "f"
        )
        find.tag = NSTextFinder.Action.showFindInterface.rawValue
        let findNext = editMenu.addItem(
            withTitle: String(localized: "Rechercher le suivant"), action: #selector(NSResponder.performTextFinderAction(_:)), keyEquivalent: "g"
        )
        findNext.tag = NSTextFinder.Action.nextMatch.rawValue
        let findPrevious = editMenu.addItem(
            withTitle: String(localized: "Rechercher le précédent"), action: #selector(NSResponder.performTextFinderAction(_:)), keyEquivalent: "g"
        )
        findPrevious.keyEquivalentModifierMask = [.command, .shift]
        findPrevious.tag = NSTextFinder.Action.previousMatch.rawValue
        let useSelection = editMenu.addItem(
            withTitle: String(localized: "Rechercher la sélection"), action: #selector(NSResponder.performTextFinderAction(_:)), keyEquivalent: "e"
        )
        useSelection.tag = NSTextFinder.Action.setSearchString.rawValue
        editMenu.addItem(.separator())
        let filter = editMenu.addItem(
            withTitle: String(localized: "Filtrer les collections"), action: #selector(MainWindowController.focusSidebarFilter(_:)), keyEquivalent: "f"
        )
        filter.keyEquivalentModifierMask = [.command, .option]
        editItem.submenu = editMenu

        let connectionItem = NSMenuItem(title: String(localized: "Connexion"), action: nil, keyEquivalent: "")
        main.addItem(connectionItem)
        let connectionMenu = NSMenu(title: String(localized: "Connexion"))
        let manage = connectionMenu.addItem(
            withTitle: String(localized: "Gérer les connexions…"), action: #selector(MainWindowController.showConnectionSheet(_:)), keyEquivalent: "k"
        )
        manage.keyEquivalentModifierMask = [.command, .shift]
        connectionMenu.addItem(withTitle: String(localized: "Déconnecter"), action: #selector(MainWindowController.closeSession(_:)), keyEquivalent: "")
        connectionItem.submenu = connectionMenu

        let queryItem = NSMenuItem(title: String(localized: "Requête"), action: nil, keyEquivalent: "")
        main.addItem(queryItem)
        let queryMenu = NSMenu(title: String(localized: "Requête"))
        let execute = queryMenu.addItem(withTitle: String(localized: "Exécuter"), action: #selector(MainWindowController.executeQuery(_:)), keyEquivalent: "\r")
        execute.keyEquivalentModifierMask = .command
        queryMenu.addItem(withTitle: String(localized: "Recharger"), action: #selector(MainWindowController.reloadPage(_:)), keyEquivalent: "r")
        queryMenu.addItem(withTitle: String(localized: "Constructeur de requête"), action: #selector(MainWindowController.toggleQueryBuilder(_:)), keyEquivalent: "b")
        let console = queryMenu.addItem(
            withTitle: String(localized: "Console…"), action: #selector(MainWindowController.openConsole(_:)), keyEquivalent: "k"
        )
        console.keyEquivalentModifierMask = [.command, .option]
        let editQuery = queryMenu.addItem(
            withTitle: String(localized: "Éditer la requête…"), action: #selector(MainWindowController.editQueryText(_:)), keyEquivalent: "e"
        )
        editQuery.keyEquivalentModifierMask = [.command, .option]
        queryMenu.addItem(withTitle: String(localized: "Agréger"), action: #selector(MainWindowController.runAggregate(_:)), keyEquivalent: "")
        let pipelineEditor = queryMenu.addItem(
            withTitle: String(localized: "Éditeur d’agrégation…"), action: #selector(MainWindowController.showAggregationEditor(_:)), keyEquivalent: "a"
        )
        pipelineEditor.keyEquivalentModifierMask = [.command, .option]
        queryMenu.addItem(withTitle: String(localized: "Compter"), action: #selector(MainWindowController.countCollection(_:)), keyEquivalent: "")
        let saveAs = queryMenu.addItem(withTitle: String(localized: "Enregistrer sous…"), action: #selector(MainWindowController.saveQueryAs(_:)), keyEquivalent: "s")
        saveAs.keyEquivalentModifierMask = [.command, .shift]
        queryMenu.addItem(
            withTitle: String(localized: "Définir comme requête par défaut"), action: #selector(MainWindowController.setDefaultQuery(_:)), keyEquivalent: ""
        )
        queryMenu.addItem(
            withTitle: String(localized: "Retirer la requête par défaut"), action: #selector(MainWindowController.clearDefaultQuery(_:)), keyEquivalent: ""
        )
        queryItem.submenu = queryMenu

        let documentItem = NSMenuItem(title: String(localized: "Document"), action: nil, keyEquivalent: "")
        main.addItem(documentItem)
        let documentMenu = NSMenu(title: String(localized: "Document"))
        documentMenu.addItem(withTitle: String(localized: "Insérer…"), action: #selector(MainWindowController.insertDocument(_:)), keyEquivalent: "d")
        documentMenu.addItem(withTitle: String(localized: "Document JSON…"), action: #selector(MainWindowController.editDocument(_:)), keyEquivalent: "j")
        documentMenu.addItem(withTitle: String(localized: "Dupliquer le document…"), action: #selector(MainWindowController.duplicateDocument(_:)), keyEquivalent: "")
        documentMenu.addItem(withTitle: String(localized: "Enregistrer la ligne"), action: #selector(MainWindowController.saveRow(_:)), keyEquivalent: "s")
        documentMenu.addItem(withTitle: String(localized: "Supprimer"), action: #selector(MainWindowController.deleteRow(_:)), keyEquivalent: "")
        documentMenu.addItem(withTitle: String(localized: "Mettre à jour en masse…"), action: #selector(MainWindowController.bulkUpdate(_:)), keyEquivalent: "")
        documentMenu.addItem(withTitle: String(localized: "Supprimer en masse…"), action: #selector(MainWindowController.bulkDelete(_:)), keyEquivalent: "")
        documentMenu.addItem(withTitle: String(localized: "Copier la ligne"), action: #selector(MainWindowController.copyRow(_:)), keyEquivalent: "")
        let copyValue = documentMenu.addItem(withTitle: String(localized: "Copier la valeur"), action: #selector(ResultsTable.copyValue(_:)), keyEquivalent: "c")
        copyValue.keyEquivalentModifierMask = [.command, .shift]
        let copyDocuments = documentMenu.addItem(
            withTitle: String(localized: "Copier les documents (types conservés)"), action: #selector(MainWindowController.copyDocuments(_:)), keyEquivalent: "c"
        )
        copyDocuments.keyEquivalentModifierMask = [.command, .option]
        let pasteDocuments = documentMenu.addItem(
            withTitle: String(localized: "Coller des documents…"), action: #selector(MainWindowController.pasteDocuments(_:)), keyEquivalent: "v"
        )
        pasteDocuments.keyEquivalentModifierMask = [.command, .option]
        documentMenu.addItem(.separator())
        documentMenu.addItem(withTitle: String(localized: "Vue table"), action: #selector(MainWindowController.showTableView(_:)), keyEquivalent: "1")
        documentMenu.addItem(withTitle: String(localized: "Vue arbre"), action: #selector(MainWindowController.showTreeView(_:)), keyEquivalent: "2")
        documentMenu.addItem(withTitle: String(localized: "Vue carte"), action: #selector(MainWindowController.showMapView(_:)), keyEquivalent: "3")
        documentMenu.addItem(.separator())
        documentMenu.addItem(withTitle: String(localized: "Historique des écritures…"), action: #selector(MainWindowController.showWriteHistory(_:)), keyEquivalent: "")
        documentItem.submenu = documentMenu

        let analysisItem = NSMenuItem(title: String(localized: "Analyse"), action: nil, keyEquivalent: "")
        main.addItem(analysisItem)
        let analysisMenu = NSMenu(title: String(localized: "Analyse"))
        // Each opens a window of its own: an ellipsis.
        analysisMenu.addItem(withTitle: String(localized: "Explain…"), action: #selector(MainWindowController.explainFind(_:)), keyEquivalent: "")
        analysisMenu.addItem(withTitle: String(localized: "Index…"), action: #selector(MainWindowController.showIndexes(_:)), keyEquivalent: "")
        analysisMenu.addItem(withTitle: String(localized: "Analyser le schéma…"), action: #selector(MainWindowController.analyzeSchema(_:)), keyEquivalent: "")
        analysisItem.submenu = analysisMenu

        let tabItem = NSMenuItem(title: String(localized: "Onglet"), action: nil, keyEquivalent: "")
        main.addItem(tabItem)
        let tabMenu = NSMenu(title: String(localized: "Onglet"))
        tabMenu.addItem(withTitle: String(localized: "Nouvel onglet"), action: #selector(MainWindowController.newResultTab(_:)), keyEquivalent: "t")
        tabMenu.addItem(withTitle: String(localized: "Fermer l’onglet"), action: #selector(MainWindowController.closeCurrentTab(_:)), keyEquivalent: "")
        tabMenu.addItem(.separator())
        // As in Safari: ⇧⌘] and ⇧⌘[ move between tabs.
        let nextTab = tabMenu.addItem(withTitle: String(localized: "Onglet suivant"), action: #selector(MainWindowController.selectNextTab(_:)), keyEquivalent: "]")
        nextTab.keyEquivalentModifierMask = [.command, .shift]
        let previousTab = tabMenu.addItem(withTitle: String(localized: "Onglet précédent"), action: #selector(MainWindowController.selectPreviousTab(_:)), keyEquivalent: "[")
        previousTab.keyEquivalentModifierMask = [.command, .shift]
        tabItem.submenu = tabMenu

        let pageItem = NSMenuItem(title: String(localized: "Pagination"), action: nil, keyEquivalent: "")
        main.addItem(pageItem)
        let pageMenu = NSMenu(title: String(localized: "Pagination"))
        // ⌘← ⌘→ page by page, ⌥⌘← ⌥⌘→ to the ends; sent through the app delegate, which leaves ⌘← and ⌘→ to a
        // text being typed.
        let left = String(UnicodeScalar(NSLeftArrowFunctionKey)!)
        let right = String(UnicodeScalar(NSRightArrowFunctionKey)!)
        for (title, action, key, option) in [
            (String(localized: "Première page"), #selector(pageFirst(_:)), left, true),
            (String(localized: "Page précédente"), #selector(pagePrevious(_:)), left, false),
            (String(localized: "Page suivante"), #selector(pageNext(_:)), right, false),
            (String(localized: "Dernière page"), #selector(pageLast(_:)), right, true),
        ] {
            let item = pageMenu.addItem(withTitle: title, action: action, keyEquivalent: key)
            item.target = self
            item.keyEquivalentModifierMask = option ? [.command, .option] : .command
        }
        pageMenu.addItem(withTitle: String(localized: "Aller à la page…"), action: #selector(MainWindowController.jumpToPage(_:)), keyEquivalent: "")
        pageItem.submenu = pageMenu

        let windowItem = NSMenuItem(title: String(localized: "Fenêtre"), action: nil, keyEquivalent: "")
        main.addItem(windowItem)
        let windowMenu = NSMenu(title: String(localized: "Fenêtre"))
        windowMenu.addItem(withTitle: String(localized: "Réduire"), action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: String(localized: "Zoom"), action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        let fullScreen = windowMenu.addItem(
            withTitle: String(localized: "Plein écran"), action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f"
        )
        fullScreen.keyEquivalentModifierMask = [.command, .control]
        windowMenu.addItem(.separator())
        // Implemented by the main window controller, reached through the responder chain.
        windowMenu.addItem(withTitle: String(localized: "Afficher les opérations"), action: Selector(("showOperations:")), keyEquivalent: "")
        windowMenu.addItem(withTitle: String(localized: "Activité MCP"), action: #selector(showAgentActivity(_:)), keyEquivalent: "")
        windowMenu.addItem(.separator())
        windowMenu.addItem(
            withTitle: String(localized: "Tout ramener au premier plan"), action: #selector(NSApplication.arrangeInFront(_:)), keyEquivalent: ""
        )
        windowItem.submenu = windowMenu
        NSApp.windowsMenu = windowMenu

        // The Help menu: macOS adds its search field to it.
        let helpItem = NSMenuItem(title: String(localized: "Aide"), action: nil, keyEquivalent: "")
        main.addItem(helpItem)
        let helpMenu = NSMenu(title: String(localized: "Aide"))
        helpMenu.addItem(withTitle: String(localized: "Aide de \(About.name)"), action: #selector(showHelp(_:)), keyEquivalent: "")
        helpItem.submenu = helpMenu
        NSApp.helpMenu = helpMenu

        NSApp.mainMenu = main
    }
}

@main
enum LucarneMain {
    private static let delegate = AppDelegate()

    static func main() {
        let app = NSApplication.shared
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        app.run()
    }
}
