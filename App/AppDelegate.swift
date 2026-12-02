import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var window: MainWindowController!
    private let engine = AppEngine()
    private var settings: SettingsController?
    private var licenses: LicensesController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        installMenus()
        window = MainWindowController()
        window.showWindow(nil)
        NSApp.activate()

        window.ready(rpc: engine)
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
        let created = settings == nil
        let controller = settings ?? SettingsController()
        controller.onJournalLimit = { [weak self] limit in self?.engine.journalLimit = limit }
        settings = controller
        // Centered once; afterwards the window comes back where it was left.
        if created { controller.window?.center() }
        controller.showWindow(nil)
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
        let export = queryMenu.addItem(withTitle: String(localized: "Exporter…"), action: #selector(MainWindowController.exportDocuments(_:)), keyEquivalent: "e")
        export.keyEquivalentModifierMask = [.command, .shift]
        let saveAs = queryMenu.addItem(withTitle: String(localized: "Enregistrer sous…"), action: #selector(MainWindowController.saveQueryAs(_:)), keyEquivalent: "s")
        saveAs.keyEquivalentModifierMask = [.command, .shift]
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
        analysisMenu.addItem(withTitle: String(localized: "Explain"), action: #selector(MainWindowController.explainFind(_:)), keyEquivalent: "")
        analysisMenu.addItem(withTitle: String(localized: "Index"), action: #selector(MainWindowController.showIndexes(_:)), keyEquivalent: "")
        analysisMenu.addItem(withTitle: String(localized: "Analyser le schéma…"), action: #selector(MainWindowController.analyzeSchema(_:)), keyEquivalent: "")
        analysisItem.submenu = analysisMenu

        let tabItem = NSMenuItem(title: String(localized: "Onglet"), action: nil, keyEquivalent: "")
        main.addItem(tabItem)
        let tabMenu = NSMenu(title: String(localized: "Onglet"))
        tabMenu.addItem(withTitle: String(localized: "Nouvel onglet"), action: #selector(MainWindowController.newResultTab(_:)), keyEquivalent: "t")
        tabMenu.addItem(withTitle: String(localized: "Fermer"), action: #selector(closeFrontmost(_:)), keyEquivalent: "w")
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
        pageMenu.addItem(withTitle: String(localized: "Première page"), action: #selector(MainWindowController.showFirstPage(_:)), keyEquivalent: "")
        pageMenu.addItem(withTitle: String(localized: "Page précédente"), action: #selector(MainWindowController.showPreviousPage(_:)), keyEquivalent: "")
        pageMenu.addItem(withTitle: String(localized: "Page suivante"), action: #selector(MainWindowController.showNextPage(_:)), keyEquivalent: "")
        pageMenu.addItem(withTitle: String(localized: "Dernière page"), action: #selector(MainWindowController.showLastPage(_:)), keyEquivalent: "")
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
        windowMenu.addItem(.separator())
        windowMenu.addItem(
            withTitle: String(localized: "Tout ramener au premier plan"), action: #selector(NSApplication.arrangeInFront(_:)), keyEquivalent: ""
        )
        windowItem.submenu = windowMenu
        NSApp.windowsMenu = windowMenu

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
