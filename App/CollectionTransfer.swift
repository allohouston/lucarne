import Engine
import AppKit

// MARK: - Clipboard

/// Collections copied in the sidebar: where they live and their names. The pasteboard also gets the names as text.
struct CollectionClipboard {
    static let type = NSPasteboard.PasteboardType("app.lucarne.collections")

    var connection: String
    var database: String
    var collections: [String]

    func write() {
        let board = NSPasteboard.general
        board.clearContents()
        let object: [String: Any] = ["connection": connection, "database": database, "collections": collections]
        if let data = try? JSONSerialization.data(withJSONObject: object) {
            board.setData(data, forType: Self.type)
        }
        board.setString(collections.joined(separator: "\n"), forType: .string)
    }

    static func read() -> CollectionClipboard? {
        guard let data = NSPasteboard.general.data(forType: type),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let connection = object["connection"] as? String, let database = object["database"] as? String,
              let collections = object["collections"] as? [String], !collections.isEmpty else { return nil }
        return CollectionClipboard(connection: connection, database: database, collections: collections)
    }

    static var available: Bool { NSPasteboard.general.availableType(from: [type]) != nil }
}

// MARK: - Plan

/// What to do with one copied collection.
struct TransferPlanItem {
    enum Mode: Equatable {
        /// Into a collection of that name, new or existing: the `_id` already there are kept or replaced (journaled).
        case append(replaceDocuments: Bool)
        /// The target collection is dropped first (not journaled), then copied again.
        case replaceCollection
        /// Under another name, which does not exist yet.
        case rename(String)
        case skip
    }

    var source: String
    var mode: Mode
    var indexes: Bool
    /// Whether a collection of that name already was in the target.
    var collided: Bool

    var target: String {
        if case .rename(let name) = mode { return name }
        return source
    }

    var modeText: String {
        switch mode {
        case .append(let replace) where collided:
            return replace
                ? String(localized: "ajout, documents au même _id remplacés")
                : String(localized: "ajout, documents au même _id gardés")
        case .append: return String(localized: "nouvelle collection")
        case .replaceCollection: return String(localized: "collection cible supprimée puis recopiée")
        case .rename: return String(localized: "copie sous un autre nom")
        case .skip: return String(localized: "non copiée")
        }
    }
}

// MARK: - Collision sheet

/// Asks what to do when a pasted collection has the name of one already in the target, as Studio 3T does.
final class CollisionSheet: NSObject {
    struct Answer {
        var mode: TransferPlanItem.Mode
        var indexes: Bool
        var applyToAll: Bool
    }

    private enum Choice: Int { case append, replace, rename, skip }

    private let window: NSWindow
    private let modePopup = NSPopUpButton()
    private let documentsPopup = NSPopUpButton()
    private let nameField = NSTextField()
    private let indexesBox = NSButton(checkboxWithTitle: String(localized: "Copier les index de la source"), target: nil, action: nil)
    private let allBox = NSButton(checkboxWithTitle: String(localized: "Appliquer aux collisions suivantes"), target: nil, action: nil)
    private let warning = NSTextField(wrappingLabelWithString: "")
    private let copyButton = NSButton()
    private let taken: Set<String>
    private var targetProduction = false
    private var presented: CollisionSheet?
    private var done: ((Answer?) -> Void)?

    /// `sameCollection`: the source is the target itself (same connection and database): only another name or skip.
    init(
        source: String, from sourceFavorite: Favorite, sourceDatabase: String, to targetFavorite: Favorite, targetDatabase: String,
        sameCollection: Bool, remaining: Int, suggestedName: String, taken: Set<String>
    ) {
        let targetProduction = targetFavorite.production
        self.taken = taken
        window = ReturnSheetWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 300), styleMask: [.titled], backing: .buffered, defer: true)
        let grid = NSGridView()
        super.init()

        let title = NSTextField(labelWithString: String(localized: "« \(source) » existe déjà dans la cible"))
        title.font = .systemFont(ofSize: 14, weight: .semibold)

        func label(_ text: String) -> NSTextField {
            let field = NSTextField(labelWithString: text)
            field.alignment = .right
            field.textColor = .secondaryLabelColor
            return field
        }

        modePopup.addItems(withTitles: [
            String(localized: "Ajouter à la collection existante"),
            String(localized: "Remplacer la collection existante"),
            String(localized: "Copier sous un autre nom"),
            String(localized: "Ne pas copier cette collection"),
        ])
        modePopup.autoenablesItems = false
        modePopup.item(at: Choice.replace.rawValue)?.isEnabled = !sameCollection
        modePopup.item(at: Choice.append.rawValue)?.isEnabled = !sameCollection
        modePopup.selectItem(at: sameCollection ? Choice.rename.rawValue : Choice.append.rawValue)
        modePopup.target = self
        modePopup.action = #selector(changed(_:))

        documentsPopup.target = self
        documentsPopup.action = #selector(changed(_:))
        documentsPopup.addItems(withTitles: [
            String(localized: "Garder ceux de la cible"),
            targetProduction
                ? String(localized: "Remplacer par ceux de la source (journalisé)")
                : String(localized: "Remplacer par ceux de la source (non journalisé)"),
        ])
        nameField.stringValue = suggestedName
        nameField.delegate = self
        indexesBox.state = .on
        allBox.isHidden = remaining == 0
        allBox.title = remaining == 1
            ? String(localized: "Appliquer à la collision suivante")
            : String(localized: "Appliquer aux \(remaining) collisions suivantes")

        let gridRows: [[NSView]] = [
            [label(String(localized: "Source :")), connectionPathView(sourceFavorite, database: sourceDatabase, collection: source, title: String(localized: "Source"))],
            [label(String(localized: "Cible :")), connectionPathView(targetFavorite, database: targetDatabase, collection: source, title: String(localized: "Cible"))],
            [label(String(localized: "Collection existante :")), modePopup],
            [label(String(localized: "Documents au même _id :")), documentsPopup],
            [label(String(localized: "Nouveau nom :")), nameField],
            [NSGridCell.emptyContentView, indexesBox],
        ]
        gridRows.forEach { grid.addRow(with: $0) }
        grid.column(at: 0).xPlacement = .trailing
        grid.rowSpacing = 10
        grid.columnSpacing = 10
        grid.row(at: 2).topPadding = 8
        let documents = grid.row(at: 3)
        let name = grid.row(at: 4)
        nameField.widthAnchor.constraint(equalToConstant: 300).isActive = true

        warning.textColor = .systemRed
        warning.font = .systemFont(ofSize: 12, weight: .medium)

        // Into production: a red band across the sheet, a red banner and a red button, before the typed confirmation.
        let bannerText = NSTextField(wrappingLabelWithString: String(localized: "Vous écrivez dans une base de PRODUCTION. Le nom de la base vous sera demandé avant la copie."))
        bannerText.font = .systemFont(ofSize: 12, weight: .semibold)
        bannerText.textColor = .white
        let bannerIcon = NSImageView(image: NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: nil) ?? NSImage())
        bannerIcon.symbolConfiguration = .init(pointSize: 14, weight: .bold)
        bannerIcon.contentTintColor = .white
        let banner = NSStackView(views: [bannerIcon, bannerText])
        banner.alignment = .centerY
        banner.spacing = 8
        banner.edgeInsets = NSEdgeInsets(top: 8, left: 10, bottom: 8, right: 10)
        banner.wantsLayer = true
        banner.layer?.backgroundColor = NSColor.systemRed.cgColor
        banner.layer?.cornerRadius = 6
        banner.isHidden = !targetProduction
        self.targetProduction = targetProduction

        let cancel = NSButton(title: String(localized: "Tout annuler"), target: self, action: #selector(cancelClicked(_:)))
        cancel.keyEquivalent = "\u{1b}"
        copyButton.title = String(localized: "Continuer")
        copyButton.bezelStyle = .rounded
        if targetProduction { copyButton.bezelColor = .systemRed }
        copyButton.keyEquivalent = "\r"
        copyButton.target = self
        copyButton.action = #selector(okClicked(_:))
        let buttons = NSStackView(views: [allBox, NSView(), cancel, copyButton])
        buttons.distribution = .fill
        buttons.spacing = 10

        let stack = NSStackView(views: [banner, title, grid, warning, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 14
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 22, bottom: 18, right: 22)
        stack.setCustomSpacing(18, after: warning)
        buttons.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -44).isActive = true
        banner.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -44).isActive = true
        stack.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView()
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            content.widthAnchor.constraint(equalToConstant: 660),
        ])
        window.contentView = content
        if targetProduction {
            let band = NSBox()
            band.boxType = .custom
            band.fillColor = .systemRed
            band.borderWidth = 0
            band.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(band)
            NSLayoutConstraint.activate([
                band.topAnchor.constraint(equalTo: content.topAnchor),
                band.leadingAnchor.constraint(equalTo: content.leadingAnchor),
                band.trailingAnchor.constraint(equalTo: content.trailingAnchor),
                band.heightAnchor.constraint(equalToConstant: 5),
            ])
        }
        (window as? ReturnSheetWindow)?.returnButton = copyButton
        (window as? ReturnSheetWindow)?.cancelButton = cancel
        // The rows are kept to show or hide them with the mode.
        documentsRowStorage = documents
        nameRowStorage = name
        update()
    }

    private var documentsRowStorage: NSGridRow?
    private var nameRowStorage: NSGridRow?

    func begin(on parent: NSWindow, done: @escaping (Answer?) -> Void) {
        self.done = done
        // The buttons and popups only point weakly at this object: it keeps itself alive while shown.
        presented = self
        window.initialFirstResponder = modePopup
        parent.beginSheet(window)
    }

    @objc private func changed(_ sender: Any?) {
        update()
    }

    private var choice: Choice { Choice(rawValue: modePopup.indexOfSelectedItem) ?? .append }

    private var newName: String { nameField.stringValue.trimmingCharacters(in: .whitespaces) }

    private func update() {
        documentsRowStorage?.isHidden = choice != .append
        nameRowStorage?.isHidden = choice != .rename
        indexesBox.isEnabled = choice != .skip
        var problem: String?
        switch choice {
        case .replace:
            warning.stringValue = targetProduction
                ? String(localized: "La collection de PRODUCTION est supprimée avant la copie, avec ses index. Cette suppression n’est pas journalisée et ne peut pas être annulée.")
                : String(localized: "La collection cible est supprimée avant la copie. Cette suppression n’est pas journalisée.")
        case .append where targetProduction:
            warning.stringValue = documentsPopup.indexOfSelectedItem == 1
                ? String(localized: "Les documents de PRODUCTION au même _id seront remplacés (journalisés).")
                : ""
        case .append:
            // Outside production a copy does not journal what it replaces: those versions are lost.
            warning.stringValue = documentsPopup.indexOfSelectedItem == 1
                ? String(localized: "Les documents de la cible au même _id seront remplacés sans être journalisés : leur version actuelle sera perdue.")
                : ""
        case .rename:
            if newName.isEmpty {
                problem = String(localized: "Indiquez un nom.")
            } else if taken.contains(newName) {
                problem = String(localized: "« \(newName) » existe aussi dans la cible.")
            }
            warning.stringValue = problem ?? ""
        default:
            warning.stringValue = ""
        }
        warning.textColor = targetProduction || problem != nil ? .systemRed : .systemOrange
        warning.isHidden = warning.stringValue.isEmpty
        copyButton.isEnabled = problem == nil
        window.layoutIfNeeded()
        if let content = window.contentView {
            window.setContentSize(content.fittingSize)
        }
    }

    @objc private func okClicked(_ sender: Any?) {
        let mode: TransferPlanItem.Mode = switch choice {
        case .append: .append(replaceDocuments: documentsPopup.indexOfSelectedItem == 1)
        case .replace: .replaceCollection
        case .rename: .rename(newName)
        case .skip: .skip
        }
        finish(Answer(mode: mode, indexes: indexesBox.state == .on, applyToAll: !allBox.isHidden && allBox.state == .on))
    }

    @objc private func cancelClicked(_ sender: Any?) {
        finish(nil)
    }

    private func finish(_ answer: Answer?) {
        window.sheetParent?.endSheet(window)
        let callback = done
        done = nil
        callback?(answer)
        presented = nil
    }
}

extension CollisionSheet: NSTextFieldDelegate {
    func controlTextDidChange(_ obj: Notification) {
        update()
    }
}

/// A sheet whose Return (and Enter) always presses its default button, whatever control has the focus: AppKit
/// stops honouring the button's key equivalent once the window is shown as a sheet.
/// `returnNeedsCommand`: only ⌘↩ presses it, a plain Return reaches the text view (an editor of several lines).
/// `cancelButton`: pressed by Escape.
final class ReturnSheetWindow: NSWindow {
    weak var returnButton: NSButton?
    weak var cancelButton: NSButton?
    var returnNeedsCommand = false

    override func sendEvent(_ event: NSEvent) {
        if routeSheetKey(event, in: self, returnButton: returnButton, returnNeedsCommand: returnNeedsCommand, cancelButton: cancelButton) {
            return
        }
        super.sendEvent(event)
    }
}

/// The same as `ReturnSheetWindow`, for a panel (a sheet or a floating editor).
final class ReturnSheetPanel: NSPanel {
    weak var returnButton: NSButton?
    weak var cancelButton: NSButton?
    var returnNeedsCommand = false

    override func sendEvent(_ event: NSEvent) {
        if routeSheetKey(event, in: self, returnButton: returnButton, returnNeedsCommand: returnNeedsCommand, cancelButton: cancelButton) {
            return
        }
        super.sendEvent(event)
    }
}

/// Return (or ⌘↩) presses `returnButton`, Escape presses `cancelButton`, when they are enabled and shown.
/// A plain Return in an editable text view of several lines stays a new line.
private func routeSheetKey(
    _ event: NSEvent, in window: NSWindow, returnButton: NSButton?, returnNeedsCommand: Bool, cancelButton: NSButton?
) -> Bool {
    guard event.type == .keyDown else { return false }
    let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
    func press(_ button: NSButton?) -> Bool {
        guard let button, button.window === window, button.isEnabled, !button.isHiddenOrHasHiddenAncestor else { return false }
        button.performClick(nil)
        return true
    }
    switch event.keyCode {
    case 36, 76:
        if returnNeedsCommand { return modifiers == .command && press(returnButton) }
        guard modifiers.isEmpty else { return false }
        if let text = window.firstResponder as? NSTextView, !text.isFieldEditor, text.isEditable { return false }
        return press(returnButton)
    case 53:
        return modifiers.isEmpty && press(cancelButton)
    default:
        return false
    }
}

// MARK: - Operations model

final class TransferItem {
    enum State { case waiting, running, done, failed, skipped, cancelled }

    let plan: TransferPlanItem
    var state: State
    var read = 0
    var expected: Int?
    var message = ""
    var started: Date?
    var finished: Date?
    /// « Remplacer la collection » : the target was dropped, the copy has to finish or the data is gone.
    var targetDropped = false

    /// Cancelling now would leave a dropped target half copied: Cancel waits for the copy to end.
    var holdsCancel: Bool { state == .running && targetDropped }

    init(plan: TransferPlanItem) {
        self.plan = plan
        state = plan.mode == .skip ? .skipped : .waiting
        if state == .skipped { message = String(localized: "non copiée") }
    }
}

final class TransferOperation {
    let id = UUID().uuidString
    let created = Date()
    let sourceConnection: String
    let sourceDatabase: String
    let sourceName: String
    let targetConnection: String
    let targetDatabase: String
    let targetName: String
    /// The documents a copy replaces go to the journal only in production: a copy of millions of documents
    /// would otherwise fill the disk with their former versions.
    let targetProduction: Bool
    let items: [TransferItem]
    var started: Date?
    var finished: Date?
    var cancelled = false
    var requestId: String?

    init(
        sourceConnection: String, sourceDatabase: String, sourceName: String,
        targetConnection: String, targetDatabase: String, targetName: String, targetProduction: Bool, plan: [TransferPlanItem]
    ) {
        self.targetProduction = targetProduction
        self.sourceConnection = sourceConnection
        self.sourceDatabase = sourceDatabase
        self.sourceName = sourceName
        self.targetConnection = targetConnection
        self.targetDatabase = targetDatabase
        self.targetName = targetName
        items = plan.map(TransferItem.init)
    }

    var isRunning: Bool { finished == nil }

    var failed: Int { items.filter { $0.state == .failed }.count }
    var succeeded: Int { items.filter { $0.state == .done }.count }
    private var toCopy: Int { items.filter { $0.plan.mode != .skip }.count }
    private var settled: Int { items.filter { $0.plan.mode != .skip && [.done, .failed, .cancelled].contains($0.state) }.count }

    var summary: String {
        if finished == nil {
            guard started != nil else { return String(localized: "en attente") }
            let percent = toCopy == 0 ? 100 : settled * 100 / toCopy
            return String(localized: "\(percent) % (\(settled) / \(toCopy))")
        }
        if cancelled { return String(localized: "annulée : \(succeeded) copiées, \(failed) en échec") }
        return String(localized: "terminée : \(succeeded) copiées, \(failed) en échec")
    }
}

/// `00:01:05`, as Studio 3T shows durations.
func durationText(_ seconds: TimeInterval) -> String {
    let total = Int(seconds.rounded(.down))
    return String(format: "%02d:%02d:%02d", total / 3600, total / 60 % 60, total % 60)
}

// MARK: - Runner

/// Runs the pasted collections one after the other, one operation at a time, and reports to the panel.
final class CollectionTransferRunner {
    private let rpc: AppEngine
    private let view: OperationsView
    private var queue: [TransferOperation] = []
    private var current: TransferOperation?
    /// A target database got new collections or documents: to list it again in the sidebar.
    var onTargetChanged: (String, String) -> Void = { _, _ in }
    var onFinished: (TransferOperation) -> Void = { _ in }
    /// The engine refused a journaled copy past the journal's cap: asks the user (count, cap), true to go on.
    var confirmOverJournalLimit: (Int, Int, @escaping (Bool) -> Void) -> Void = { _, _, answer in answer(false) }

    init(rpc: AppEngine, view: OperationsView) {
        self.rpc = rpc
        self.view = view
        view.onCancel = { [weak self] operation in self?.cancel(operation) }
    }

    var isBusy: Bool { current != nil || !queue.isEmpty }

    func enqueue(_ operation: TransferOperation) {
        view.add(operation)
        queue.append(operation)
        startNext()
    }

    func cancelAll() {
        (queue + [current].compactMap { $0 }).forEach(cancel)
    }

    private func cancel(_ operation: TransferOperation) {
        guard operation.isRunning, !operation.cancelled else { return }
        operation.cancelled = true
        if let requestId = operation.requestId {
            rpc.request(method: "queries.cancel", params: ["requestId": requestId]) { _ in }
        }
        if let index = queue.firstIndex(where: { $0 === operation }) {
            queue.remove(at: index)
            close(operation)
        }
        view.refresh(operation)
    }

    private func startNext() {
        guard current == nil, !queue.isEmpty else { return }
        let operation = queue.removeFirst()
        current = operation
        operation.started = Date()
        view.refresh(operation)
        run(operation, 0)
    }

    private func close(_ operation: TransferOperation) {
        for item in operation.items where item.state == .waiting || item.state == .running {
            item.state = .cancelled
            item.message = String(localized: "annulée")
            item.finished = Date()
        }
        operation.finished = Date()
        view.refresh(operation)
        onFinished(operation)
    }

    private func run(_ operation: TransferOperation, _ position: Int) {
        guard !operation.cancelled else { return end(operation) }
        guard position < operation.items.count else { return end(operation) }
        let item = operation.items[position]
        guard item.plan.mode != .skip else { return run(operation, position + 1) }
        item.state = .running
        item.started = Date()
        view.refresh(operation)

        let next = { [weak self] in
            self?.onTargetChanged(operation.targetConnection, operation.targetDatabase)
            self?.run(operation, position + 1)
        }
        let fail = { [weak self] (message: String) in
            item.state = operation.cancelled ? .cancelled : .failed
            let reason = operation.cancelled ? String(localized: "annulée") : message
            item.message = item.targetDropped
                ? String(localized: "collection cible supprimée, copie interrompue : \(reason)")
                : reason
            item.finished = Date()
            self?.view.refresh(operation)
            next()
        }
        let copy = { [weak self] in
            guard let self else { return }
            self.count(operation, item) { expected in
                item.expected = expected
                self.view.refresh(operation)
                self.copy(operation, item, done: next, fail: fail)
            }
        }
        if item.plan.mode == .replaceCollection {
            item.message = String(localized: "suppression de la collection cible…")
            view.refresh(operation)
            let params = ["connection": operation.targetConnection, "database": operation.targetDatabase, "collection": item.plan.target]
            rpc.request(method: "collections.drop", params: params) { [weak self] result in
                DispatchQueue.main.async {
                    guard let self else { return }
                    if case .failure(let error) = result { return fail(error.localizedDescription) }
                    item.targetDropped = true
                    self.view.refresh(operation)
                    copy()
                }
            }
        } else {
            copy()
        }
    }

    private func count(_ operation: TransferOperation, _ item: TransferItem, done: @escaping (Int?) -> Void) {
        item.message = String(localized: "comptage…")
        view.refresh(operation)
        let params = ["connection": operation.sourceConnection, "database": operation.sourceDatabase, "collection": item.plan.source]
        rpc.request(method: "documents.count", params: params) { result in
            DispatchQueue.main.async {
                done((try? result.get()).flatMap { intValue(($0 as? [String: Any])?["count"]) })
            }
        }
    }

    private func copy(
        _ operation: TransferOperation, _ item: TransferItem, overrideJournalLimit: Bool = false,
        done: @escaping () -> Void, fail: @escaping (String) -> Void
    ) {
        guard !operation.cancelled else { return fail("") }
        let requestId = UUID().uuidString
        operation.requestId = requestId
        item.message = String(localized: "copie des documents…")
        view.refresh(operation)
        var replaceDocuments = false
        if case .append(let replace) = item.plan.mode { replaceDocuments = replace }
        var params: [String: Any] = [
            "connection": operation.sourceConnection, "database": operation.sourceDatabase, "collection": item.plan.source,
            "targetConnection": operation.targetConnection, "targetDatabase": operation.targetDatabase,
            "targetCollection": item.plan.target, "mode": replaceDocuments ? "replace" : "skip",
            "indexes": item.plan.indexes, "requestId": requestId, "journal": operation.targetProduction,
        ]
        if overrideJournalLimit { params["overrideJournalLimit"] = true }
        rpc.copyCollection(
            params: params,
            onProgress: { [weak self] read in
                DispatchQueue.main.async {
                    item.read = read
                    self?.view.refreshProgress(operation, item)
                }
            },
            completion: { [weak self] result in
                DispatchQueue.main.async {
                    operation.requestId = nil
                    switch result {
                    case .success(let value):
                        let object = value as? [String: Any]
                        let inserted = intValue(object?["inserted"]) ?? 0
                        let replaced = intValue(object?["replaced"]) ?? 0
                        let skipped = intValue(object?["skipped"]) ?? 0
                        let indexes = intValue(object?["indexes"]) ?? 0
                        item.read = intValue(object?["copied"]) ?? item.read
                        var parts = [countText(inserted + replaced, one: String(localized: "document copié"), many: String(localized: "documents copiés"))]
                        if replaced > 0 { parts.append(String(localized: "\(grouped(replaced)) remplacés")) }
                        if skipped > 0 { parts.append(String(localized: "\(grouped(skipped)) déjà présents gardés")) }
                        if indexes > 0 { parts.append(String(localized: "\(indexes) index")) }
                        item.message = parts.joined(separator: ", ")
                        item.state = .done
                        item.finished = Date()
                        self?.view.refresh(operation)
                        done()
                    case .failure(let error):
                        // Past the journal's cap nothing was written yet: the user decides, then the copy starts again.
                        if case .overJournalLimit(let count, let limit)? = error as? SwiftEngineError, !overrideJournalLimit, let self {
                            item.message = String(localized: "en attente : plafond du journal dépassé")
                            self.view.refresh(operation)
                            self.confirmOverJournalLimit(count, limit) { go in
                                guard go else { return fail(String(localized: "copie non lancée : plafond du journal")) }
                                self.copy(operation, item, overrideJournalLimit: true, done: done, fail: fail)
                            }
                            return
                        }
                        fail(error.localizedDescription)
                    }
                }
            }
        )
    }

    private func end(_ operation: TransferOperation) {
        close(operation)
        current = nil
        startNext()
    }
}

// MARK: - Operations panel

/// The transfers under the sidebar tree, most recent first, as Studio 3T's Operations: each operation with its
/// source and target, and each collection with its progress.
final class OperationsView: NSView {
    var onCancel: (TransferOperation) -> Void = { _ in }

    private let stack = NSStackView()
    private let scroll = NSScrollView()
    private let clearButton = NSButton()
    private let hideButton = NSButton()
    private let emptyLabel = NSTextField(labelWithString: String(localized: "Aucune opération"))
    private var height: NSLayoutConstraint!
    private var rows: [String: OperationRow] = [:]
    private var operations: [TransferOperation] = []
    private var timer: Timer?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        let separator = NSBox()
        separator.boxType = .separator
        let title = NSTextField(labelWithString: String(localized: "Opérations"))
        title.font = .systemFont(ofSize: 11, weight: .semibold)
        title.textColor = .secondaryLabelColor
        clearButton.image = NSImage(systemSymbolName: "trash", accessibilityDescription: String(localized: "Effacer les opérations terminées"))
        clearButton.toolTip = String(localized: "Effacer les opérations terminées")
        hideButton.image = NSImage(systemSymbolName: "chevron.down", accessibilityDescription: String(localized: "Masquer"))
        hideButton.toolTip = String(localized: "Masquer les opérations")
        for button in [clearButton, hideButton] {
            button.isBordered = false
            button.bezelStyle = .regularSquare
            button.target = self
            button.contentTintColor = .secondaryLabelColor
        }
        clearButton.action = #selector(clearFinished(_:))
        hideButton.action = #selector(hide(_:))
        let header = NSStackView(views: [title, NSView(), clearButton, hideButton])
        header.spacing = 8
        header.edgeInsets = NSEdgeInsets(top: 6, left: 12, bottom: 4, right: 10)

        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 4, left: 12, bottom: 10, right: 10)
        emptyLabel.font = .systemFont(ofSize: 12)
        emptyLabel.textColor = .secondaryLabelColor
        emptyLabel.isHidden = true
        stack.addArrangedSubview(emptyLabel)
        let document = FlippedView()
        document.addSubview(stack)
        stack.translatesAutoresizingMaskIntoConstraints = false
        document.translatesAutoresizingMaskIntoConstraints = false
        scroll.documentView = document
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: document.topAnchor),
            stack.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: document.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: document.bottomAnchor),
            document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
        ])

        let column = NSStackView(views: [separator, header, scroll])
        column.orientation = .vertical
        column.spacing = 0
        column.alignment = .leading
        column.translatesAutoresizingMaskIntoConstraints = false
        addSubview(column)
        for view in [separator, header, scroll] {
            view.widthAnchor.constraint(equalTo: column.widthAnchor).isActive = true
        }
        height = heightAnchor.constraint(equalToConstant: 0)
        NSLayoutConstraint.activate([
            column.topAnchor.constraint(equalTo: topAnchor),
            column.leadingAnchor.constraint(equalTo: leadingAnchor),
            column.trailingAnchor.constraint(equalTo: trailingAnchor),
            column.bottomAnchor.constraint(equalTo: bottomAnchor),
            height,
        ])
        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    var hasOperations: Bool { !operations.isEmpty }

    func add(_ operation: TransferOperation) {
        operations.insert(operation, at: 0)
        emptyLabel.isHidden = true
        let row = OperationRow(operation: operation)
        row.onCancel = { [weak self] in self?.onCancel(operation) }
        rows[operation.id] = row
        stack.insertArrangedSubview(row, at: 0)
        row.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -22).isActive = true
        show()
        scroll.contentView.scroll(to: .zero)
        startTimer()
    }

    func show() {
        guard hasOperations else { return }
        isHidden = false
        height.constant = 240
    }

    /// Shows the panel even after it was hidden, with « Aucune opération » when there is none (menu Présentation).
    func reveal() {
        emptyLabel.isHidden = hasOperations
        isHidden = false
        height.constant = hasOperations ? 240 : 90
        clearButton.isEnabled = operations.contains { !$0.isRunning }
    }

    func refresh(_ operation: TransferOperation) {
        rows[operation.id]?.update()
        clearButton.isEnabled = operations.contains { !$0.isRunning }
    }

    func refreshProgress(_ operation: TransferOperation, _ item: TransferItem) {
        rows[operation.id]?.updateProgress(item)
    }

    private func startTimer() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self else { return }
            let running = self.operations.filter(\.isRunning)
            running.forEach { self.rows[$0.id]?.update() }
            if running.isEmpty {
                self.timer?.invalidate()
                self.timer = nil
            }
        }
    }

    @objc private func clearFinished(_ sender: Any?) {
        for operation in operations where !operation.isRunning {
            rows[operation.id]?.removeFromSuperview()
            rows[operation.id] = nil
        }
        operations.removeAll { !$0.isRunning }
        clearButton.isEnabled = false
        if operations.isEmpty {
            emptyLabel.isHidden = false
            hide(nil)
        }
    }

    @objc private func hide(_ sender: Any?) {
        isHidden = true
        height.constant = 0
    }

    private final class FlippedView: NSView {
        override var isFlipped: Bool { true }
    }
}

/// One operation: its header (state, time, summary), source and target, then a line per collection.
private final class OperationRow: NSStackView {
    var onCancel: () -> Void = {}

    private let operation: TransferOperation
    private let icon = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let detailLabel = NSTextField(labelWithString: "")
    private let cancelButton = NSButton()
    private let disclosure = NSButton()
    private let itemsStack = NSStackView()
    private var itemRows: [ItemRow] = []

    private static let timeFormat: DateFormatter = {
        let format = DateFormatter()
        format.dateFormat = "HH:mm:ss"
        return format
    }()

    init(operation: TransferOperation) {
        self.operation = operation
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        spacing = 3

        disclosure.bezelStyle = .disclosure
        disclosure.setButtonType(.onOff)
        disclosure.title = ""
        disclosure.state = .on
        disclosure.target = self
        disclosure.action = #selector(toggle(_:))
        icon.symbolConfiguration = .init(pointSize: 12, weight: .semibold)
        titleLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        cancelButton.image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: String(localized: "Annuler"))
        cancelButton.toolTip = String(localized: "Annuler la copie")
        cancelButton.isBordered = false
        cancelButton.contentTintColor = .secondaryLabelColor
        cancelButton.target = self
        cancelButton.action = #selector(cancelClicked(_:))
        let header = NSStackView(views: [disclosure, icon, titleLabel, NSView(), cancelButton])
        header.spacing = 4

        detailLabel.font = .systemFont(ofSize: 11)
        detailLabel.textColor = .secondaryLabelColor
        detailLabel.maximumNumberOfLines = 0
        detailLabel.lineBreakMode = .byWordWrapping
        detailLabel.preferredMaxLayoutWidth = 260
        detailLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        itemsStack.orientation = .vertical
        itemsStack.alignment = .leading
        itemsStack.spacing = 6
        for item in operation.items {
            let row = ItemRow(item: item)
            itemRows.append(row)
            itemsStack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: itemsStack.widthAnchor).isActive = true
        }
        let indent = NSStackView(views: [detailLabel, itemsStack])
        indent.orientation = .vertical
        indent.alignment = .leading
        indent.spacing = 6
        indent.edgeInsets = NSEdgeInsets(top: 0, left: 22, bottom: 0, right: 0)
        addArrangedSubview(header)
        addArrangedSubview(indent)
        for view in [header, indent] {
            view.widthAnchor.constraint(equalTo: widthAnchor).isActive = true
        }
        itemsStack.widthAnchor.constraint(equalTo: indent.widthAnchor, constant: -22).isActive = true
        update()
    }

    @available(*, unavailable)
    required init(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func update() {
        let (symbol, color, description) = stateLook()
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: description)
        icon.contentTintColor = color
        let count = operation.items.count
        let what = count == 1 ? String(localized: "Copie de 1 collection") : String(localized: "Copie de \(count) collections")
        titleLabel.stringValue = "\(Self.timeFormat.string(from: operation.created))  \(what)"
        let elapsed = (operation.finished ?? Date()).timeIntervalSince(operation.started ?? operation.created)
        var lines = [
            operation.summary.prefix(1).uppercased() + operation.summary.dropFirst(),
            String(localized: "De \(operation.sourceDatabase) @ \(operation.sourceName)"),
            String(localized: "Vers \(operation.targetDatabase) @ \(operation.targetName)"),
        ]
        if operation.started != nil {
            lines.append(operation.finished == nil
                ? String(localized: "Temps écoulé : \(durationText(elapsed))")
                : String(localized: "Durée totale : \(durationText(elapsed))"))
        }
        detailLabel.stringValue = lines.joined(separator: "\n")
        cancelButton.isHidden = !operation.isRunning || operation.cancelled || operation.items.contains(where: \.holdsCancel)
        itemRows.forEach { $0.update() }
    }

    func updateProgress(_ item: TransferItem) {
        itemRows.first { $0.item === item }?.update()
    }

    private func stateLook() -> (String, NSColor, String) {
        if operation.isRunning {
            return operation.started == nil
                ? ("clock", .secondaryLabelColor, String(localized: "en attente"))
                : ("play.circle.fill", .systemGreen, String(localized: "en cours"))
        }
        if operation.cancelled { return ("xmark.circle", .secondaryLabelColor, String(localized: "annulée")) }
        return operation.failed > 0
            ? ("exclamationmark.triangle.fill", .systemOrange, String(localized: "en échec"))
            : ("checkmark", .controlAccentColor, String(localized: "terminée"))
    }

    @objc private func toggle(_ sender: NSButton) {
        arrangedSubviews.last?.isHidden = sender.state == .off
    }

    @objc private func cancelClicked(_ sender: Any?) {
        onCancel()
    }
}

/// One collection of an operation: `source → target`, its state, a bar while it copies, and the outcome.
private final class ItemRow: NSStackView {
    let item: TransferItem
    private let icon = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let detailLabel = NSTextField(labelWithString: "")
    private let bar = NSProgressIndicator()

    init(item: TransferItem) {
        self.item = item
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        spacing = 2
        icon.symbolConfiguration = .init(pointSize: 11, weight: .semibold)
        titleLabel.font = .systemFont(ofSize: 12)
        titleLabel.lineBreakMode = .byTruncatingMiddle
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let header = NSStackView(views: [icon, titleLabel])
        header.spacing = 4
        detailLabel.font = .systemFont(ofSize: 11)
        detailLabel.textColor = .secondaryLabelColor
        detailLabel.maximumNumberOfLines = 0
        detailLabel.lineBreakMode = .byWordWrapping
        detailLabel.preferredMaxLayoutWidth = 240
        detailLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        bar.style = .bar
        bar.controlSize = .small
        bar.isIndeterminate = true
        let details = NSStackView(views: [bar, detailLabel])
        details.orientation = .vertical
        details.alignment = .leading
        details.spacing = 2
        details.edgeInsets = NSEdgeInsets(top: 0, left: 19, bottom: 0, right: 0)
        addArrangedSubview(header)
        addArrangedSubview(details)
        bar.widthAnchor.constraint(equalTo: details.widthAnchor, constant: -19).isActive = true
        details.widthAnchor.constraint(equalTo: widthAnchor).isActive = true
        update()
    }

    @available(*, unavailable)
    required init(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func update() {
        let plan = item.plan
        titleLabel.stringValue = plan.target == plan.source ? "\(plan.source) → \(plan.target)" : "\(plan.source) → \(plan.target) (\(String(localized: "renommée")))"
        let (symbol, color, description): (String, NSColor, String) = switch item.state {
        case .waiting: ("circle.dotted", .tertiaryLabelColor, String(localized: "en attente"))
        case .running: ("play.circle.fill", .systemGreen, String(localized: "en cours"))
        case .done: ("checkmark", .controlAccentColor, String(localized: "terminée"))
        case .failed: ("exclamationmark.triangle.fill", .systemRed, String(localized: "en échec"))
        case .skipped: ("minus.circle", .secondaryLabelColor, String(localized: "non copiée"))
        case .cancelled: ("xmark.circle", .secondaryLabelColor, String(localized: "annulée"))
        }
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: description)
        icon.contentTintColor = color
        bar.isHidden = item.state != .running
        var lines: [String] = []
        switch item.state {
        case .waiting:
            lines.append(String(localized: "en attente · \(plan.modeText)"))
        case .running:
            if let expected = item.expected, expected > 0 {
                if bar.isIndeterminate {
                    bar.stopAnimation(nil)
                    bar.isIndeterminate = false
                }
                bar.maxValue = Double(expected)
                bar.doubleValue = Double(item.read)
                lines.append(String(localized: "\(grouped(item.read)) / \(grouped(expected)) documents"))
            } else {
                bar.isIndeterminate = true
                bar.startAnimation(nil)
                lines.append(item.read > 0 ? countText(item.read, one: String(localized: "document"), many: String(localized: "documents")) : item.message)
            }
            if let started = item.started { lines.append(String(localized: "Temps écoulé : \(durationText(Date().timeIntervalSince(started)))")) }
        case .done, .failed, .cancelled:
            if !item.message.isEmpty { lines.append(item.message) }
            if let started = item.started, let finished = item.finished {
                lines.append(String(localized: "Durée : \(durationText(finished.timeIntervalSince(started)))"))
            }
        case .skipped:
            lines.append(String(localized: "non copiée"))
        }
        detailLabel.stringValue = lines.joined(separator: "\n")
        // A dropped target left without its copy is a loss, cancelled or not.
        detailLabel.textColor = item.state == .failed || (item.state == .cancelled && item.targetDropped) ? .systemRed : .secondaryLabelColor
    }
}
