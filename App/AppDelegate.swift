import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var window: MainWindowController!
    private var node: NodeProcess?

    func applicationDidFinishLaunching(_ notification: Notification) {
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
