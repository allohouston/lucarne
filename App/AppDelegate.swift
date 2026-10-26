import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var window: MainWindowController!
    private var node: NodeProcess?

    func applicationDidFinishLaunching(_ notification: Notification) {
        installMenus()
        window = MainWindowController()
        window.showWindow(nil)
        NSApp.activate()

        let node = NodeProcess()
        self.node = node
        do {
            try node.start()
        } catch {
            window.showStatus(error.localizedDescription, ok: false)
            return
        }

        node.rpc.ping { [weak self] result in
            DispatchQueue.main.async {
                switch result {
                case .success(let text) where text == "pong":
                    self?.window.ready(rpc: EngineRouter.make(sidecar: node.rpc))
                case .success(let text):
                    self?.window.showStatus(text, ok: false)
                case .failure(let error):
                    self?.window.showStatus(error.localizedDescription, ok: false)
                }
            }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func applicationWillTerminate(_ notification: Notification) {
        window.persistWorkbenchState()
        node?.stop()
    }

    private func installMenus() {
        let main = NSMenu()

        let appItem = NSMenuItem()
        main.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Quitter MongoExplorer", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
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
        queryMenu.addItem(withTitle: "Compter", action: #selector(MainWindowController.countCollection(_:)), keyEquivalent: "")
        let saveAs = queryMenu.addItem(withTitle: "Enregistrer sous…", action: #selector(MainWindowController.saveQueryAs(_:)), keyEquivalent: "s")
        saveAs.keyEquivalentModifierMask = [.command, .shift]
        queryItem.submenu = queryMenu

        let documentItem = NSMenuItem(title: "Document", action: nil, keyEquivalent: "")
        main.addItem(documentItem)
        let documentMenu = NSMenu(title: "Document")
        documentMenu.addItem(withTitle: "Insérer", action: #selector(MainWindowController.insertDocument(_:)), keyEquivalent: "")
        documentMenu.addItem(withTitle: "Document JSON", action: #selector(MainWindowController.editDocument(_:)), keyEquivalent: "j")
        documentMenu.addItem(withTitle: "Enregistrer la ligne", action: #selector(MainWindowController.saveRow(_:)), keyEquivalent: "s")
        documentMenu.addItem(withTitle: "Supprimer", action: #selector(MainWindowController.deleteRow(_:)), keyEquivalent: "")
        let copy = documentMenu.addItem(withTitle: "Copier la ligne", action: #selector(MainWindowController.copyRow(_:)), keyEquivalent: "c")
        copy.keyEquivalentModifierMask = [.command, .shift]
        documentMenu.addItem(.separator())
        documentMenu.addItem(withTitle: "Vue table", action: #selector(MainWindowController.showTableView(_:)), keyEquivalent: "1")
        documentMenu.addItem(withTitle: "Vue arbre", action: #selector(MainWindowController.showTreeView(_:)), keyEquivalent: "2")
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
