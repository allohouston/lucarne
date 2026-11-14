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
        let controller = licenses ?? LicensesController()
        licenses = controller
        controller.window?.center()
        controller.showWindow(nil)
    }

    @objc func showSettings(_ sender: Any?) {
        let controller = settings ?? SettingsController()
        controller.onJournalLimit = { [weak self] limit in self?.engine.journalLimit = limit }
        settings = controller
        controller.window?.center()
        controller.showWindow(nil)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func applicationWillTerminate(_ notification: Notification) {
        window.persistWorkbenchState()
    }

    private func installMenus() {
        let main = NSMenu()

        let appItem = NSMenuItem()
        main.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "À propos de \(About.name)", action: #selector(showAbout(_:)), keyEquivalent: "")
        appMenu.addItem(withTitle: "Licences tierces…", action: #selector(showLicenses(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Réglages…", action: #selector(showSettings(_:)), keyEquivalent: ",")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Masquer \(About.name)", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let hideOthers = appMenu.addItem(
            withTitle: "Masquer les autres", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h"
        )
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(withTitle: "Tout afficher", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quitter \(About.name)", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu

        let connectionItem = NSMenuItem(title: "Connexion", action: nil, keyEquivalent: "")
        main.addItem(connectionItem)
        let connectionMenu = NSMenu(title: "Connexion")
        connectionMenu.addItem(withTitle: "Connexion…", action: #selector(MainWindowController.showConnectionSheet(_:)), keyEquivalent: "")
        connectionMenu.addItem(withTitle: "Déconnecter", action: #selector(MainWindowController.closeSession(_:)), keyEquivalent: "")
        connectionItem.submenu = connectionMenu

        let queryItem = NSMenuItem(title: "Requête", action: nil, keyEquivalent: "")
        main.addItem(queryItem)
        let queryMenu = NSMenu(title: "Requête")
        let execute = queryMenu.addItem(withTitle: "Exécuter", action: #selector(MainWindowController.executeQuery(_:)), keyEquivalent: "\r")
        execute.keyEquivalentModifierMask = .command
        queryMenu.addItem(withTitle: "Recharger", action: #selector(MainWindowController.reloadPage(_:)), keyEquivalent: "r")
        queryMenu.addItem(withTitle: "Agréger", action: #selector(MainWindowController.runAggregate(_:)), keyEquivalent: "")
        let pipelineEditor = queryMenu.addItem(
            withTitle: "Éditeur d’agrégation…", action: #selector(MainWindowController.showAggregationEditor(_:)), keyEquivalent: "a"
        )
        pipelineEditor.keyEquivalentModifierMask = [.command, .option]
        queryMenu.addItem(withTitle: "Compter", action: #selector(MainWindowController.countCollection(_:)), keyEquivalent: "")
        let export = queryMenu.addItem(withTitle: "Exporter…", action: #selector(MainWindowController.exportDocuments(_:)), keyEquivalent: "e")
        export.keyEquivalentModifierMask = [.command, .shift]
        let saveAs = queryMenu.addItem(withTitle: "Enregistrer sous…", action: #selector(MainWindowController.saveQueryAs(_:)), keyEquivalent: "s")
        saveAs.keyEquivalentModifierMask = [.command, .shift]
        queryItem.submenu = queryMenu

        let documentItem = NSMenuItem(title: "Document", action: nil, keyEquivalent: "")
        main.addItem(documentItem)
        let documentMenu = NSMenu(title: "Document")
        documentMenu.addItem(withTitle: "Insérer", action: #selector(MainWindowController.insertDocument(_:)), keyEquivalent: "d")
        documentMenu.addItem(withTitle: "Document JSON", action: #selector(MainWindowController.editDocument(_:)), keyEquivalent: "j")
        documentMenu.addItem(withTitle: "Enregistrer la ligne", action: #selector(MainWindowController.saveRow(_:)), keyEquivalent: "s")
        documentMenu.addItem(withTitle: "Supprimer", action: #selector(MainWindowController.deleteRow(_:)), keyEquivalent: "")
        documentMenu.addItem(withTitle: "Mettre à jour en masse…", action: #selector(MainWindowController.bulkUpdate(_:)), keyEquivalent: "")
        documentMenu.addItem(withTitle: "Supprimer en masse…", action: #selector(MainWindowController.bulkDelete(_:)), keyEquivalent: "")
        documentMenu.addItem(withTitle: "Copier la ligne", action: #selector(MainWindowController.copyRow(_:)), keyEquivalent: "")
        documentMenu.addItem(withTitle: "Copier", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        let copyValue = documentMenu.addItem(withTitle: "Copier la valeur", action: #selector(ResultsTable.copyValue(_:)), keyEquivalent: "c")
        copyValue.keyEquivalentModifierMask = [.command, .shift]
        let copyDocuments = documentMenu.addItem(
            withTitle: "Copier les documents (types conservés)", action: #selector(MainWindowController.copyDocuments(_:)), keyEquivalent: "c"
        )
        copyDocuments.keyEquivalentModifierMask = [.command, .option]
        let pasteDocuments = documentMenu.addItem(
            withTitle: "Coller des documents…", action: #selector(MainWindowController.pasteDocuments(_:)), keyEquivalent: "v"
        )
        pasteDocuments.keyEquivalentModifierMask = [.command, .option]
        documentMenu.addItem(.separator())
        documentMenu.addItem(withTitle: "Vue table", action: #selector(MainWindowController.showTableView(_:)), keyEquivalent: "1")
        documentMenu.addItem(withTitle: "Vue arbre", action: #selector(MainWindowController.showTreeView(_:)), keyEquivalent: "2")
        documentMenu.addItem(.separator())
        documentMenu.addItem(withTitle: "Historique des écritures…", action: #selector(MainWindowController.showWriteHistory(_:)), keyEquivalent: "")
        documentItem.submenu = documentMenu

        let analysisItem = NSMenuItem(title: "Analyse", action: nil, keyEquivalent: "")
        main.addItem(analysisItem)
        let analysisMenu = NSMenu(title: "Analyse")
        analysisMenu.addItem(withTitle: "Explain", action: #selector(MainWindowController.explainFind(_:)), keyEquivalent: "")
        analysisMenu.addItem(withTitle: "Index", action: #selector(MainWindowController.showIndexes(_:)), keyEquivalent: "")
        analysisItem.submenu = analysisMenu

        let tabItem = NSMenuItem(title: "Onglet", action: nil, keyEquivalent: "")
        main.addItem(tabItem)
        let tabMenu = NSMenu(title: "Onglet")
        tabMenu.addItem(withTitle: "Nouvel onglet", action: #selector(MainWindowController.newResultTab(_:)), keyEquivalent: "t")
        tabMenu.addItem(withTitle: "Fermer l'onglet", action: #selector(MainWindowController.closeCurrentTab(_:)), keyEquivalent: "w")
        tabItem.submenu = tabMenu

        let pageItem = NSMenuItem(title: "Pagination", action: nil, keyEquivalent: "")
        main.addItem(pageItem)
        let pageMenu = NSMenu(title: "Pagination")
        pageMenu.addItem(withTitle: "Première page", action: #selector(MainWindowController.showFirstPage(_:)), keyEquivalent: "")
        pageMenu.addItem(withTitle: "Page précédente", action: #selector(MainWindowController.showPreviousPage(_:)), keyEquivalent: "")
        pageMenu.addItem(withTitle: "Page suivante", action: #selector(MainWindowController.showNextPage(_:)), keyEquivalent: "")
        pageMenu.addItem(withTitle: "Dernière page", action: #selector(MainWindowController.showLastPage(_:)), keyEquivalent: "")
        pageMenu.addItem(withTitle: "Aller à la page…", action: #selector(MainWindowController.jumpToPage(_:)), keyEquivalent: "")
        pageItem.submenu = pageMenu

        NSApp.mainMenu = main
    }
}

@main
enum MongoExplorerMain {
    private static let delegate = AppDelegate()

    static func main() {
        let app = NSApplication.shared
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        app.run()
    }
}
