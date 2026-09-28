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
                    self?.window.ready(rpc: node.rpc)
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
        node?.stop()
    }

    private func installMenus() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        main.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Quitter MongoExplorer", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu

        let resultItem = NSMenuItem()
        main.addItem(resultItem)
        let menu = NSMenu(title: "Résultat")
        menu.addItem(withTitle: "Recharger", action: #selector(MainWindowController.reloadPage(_:)), keyEquivalent: "r")
        let execute = menu.addItem(withTitle: "Exécuter", action: #selector(MainWindowController.executeQuery(_:)), keyEquivalent: "\r")
        execute.keyEquivalentModifierMask = .command
        let copy = menu.addItem(withTitle: "Copier la ligne", action: #selector(MainWindowController.copyRow(_:)), keyEquivalent: "c")
        copy.keyEquivalentModifierMask = [.command, .shift]
        menu.addItem(withTitle: "Enregistrer la ligne", action: #selector(MainWindowController.saveRow(_:)), keyEquivalent: "s")
        menu.addItem(withTitle: "Document JSON", action: #selector(MainWindowController.editDocument(_:)), keyEquivalent: "j")
        menu.addItem(withTitle: "Nouvel onglet", action: #selector(MainWindowController.newResultTab(_:)), keyEquivalent: "t")
        resultItem.submenu = menu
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
