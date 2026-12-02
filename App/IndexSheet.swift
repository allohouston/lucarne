import AppKit
import Engine

/// « Ajouter un index » and « Modifier l’index » : fields proposed from a sample of documents, their direction,
/// the options, a name made from the keys, and the equivalent `createIndexes` command, editable.
/// It asks, then waits: `done` gets the parameters of `indexes.create` (or `indexes.modify` when editing) and a
/// reply to call with nil once the server agreed (the sheet closes) or with its error (shown in the sheet).
final class IndexSheetController: NSObject, NSTextFieldDelegate, NSComboBoxDelegate {
    private let rpc: AppEngine
    private let favorite: Favorite
    private let database: String
    private let collection: String
    /// The index edited, as `indexes.list` gives it; nil to add one.
    private let editing: [String: Any]?
    private weak var parent: NSWindow?
    private var done: (([String: Any], @escaping (String?) -> Void) -> Void)?

    private var sheet: NSWindow?
    private var suggestions: [String] = []
    private let keyRows = NSStackView()
    private var rows: [KeyRow] = []
    private let unique = NSButton(checkboxWithTitle: String(localized: "Unique"), target: nil, action: nil)
    private let sparse = NSButton(checkboxWithTitle: String(localized: "Sparse (ignore les documents sans le champ)"), target: nil, action: nil)
    private let hidden = NSButton(checkboxWithTitle: String(localized: "Masqué (maintenu mais pas utilisé)"), target: nil, action: nil)
    private let ttl = NSTextField()
    private let partial = NSTextField()
    private let locale = NSComboBox()
    private let strength = NSPopUpButton()
    private let name = NSTextField()
    private var nameEdited = false
    private let problem = NSTextField(labelWithString: "")
    private let confirmButton = NSButton(title: "", target: nil, action: nil)
    private let cancelButton = NSButton(title: String(localized: "Annuler"), target: nil, action: nil)
    private let spinner = NSProgressIndicator()
    /// Editing: said when the change drops the index before building it again.
    private let recreateNote = NSTextField(wrappingLabelWithString: "")
    private var waiting = false
    private var productionField: NSTextField?
    private var productionGate: BulkProductionGate?

    private static let directions: [(title: String, value: Any)] = [
        (String(localized: "1 · croissant"), 1), (String(localized: "-1 · décroissant"), -1),
        ("text", "text"), ("2dsphere", "2dsphere"), ("hashed", "hashed"),
    ]

    private final class KeyRow {
        let field = NSComboBox()
        let direction = NSPopUpButton()
        let remove = NSButton()
        let view: NSStackView
        init() {
            view = NSStackView(views: [field, direction, remove])
            view.spacing = 6
            field.setAccessibilityLabel(String(localized: "Champ de l’index"))
            direction.setAccessibilityLabel(String(localized: "Sens ou type du champ"))
        }
    }

    init(rpc: AppEngine, favorite: Favorite, database: String, collection: String, editing: [String: Any]?, parent: NSWindow) {
        self.rpc = rpc
        self.favorite = favorite
        self.database = database
        self.collection = collection
        self.editing = editing
        self.parent = parent
    }

    func start(done: @escaping ([String: Any], @escaping (String?) -> Void) -> Void) {
        self.done = done
        showSheet()
        loadSuggestions()
    }

    // MARK: - The sheet

    private func showSheet() {
        guard let parent else { return }
        let window = ReturnSheetWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 400), styleMask: [.titled], backing: .buffered, defer: true)
        let title = NSTextField(labelWithString: editing == nil
            ? String(localized: "Ajouter un index à \(database).\(collection)")
            : String(localized: "Modifier l’index « \(editing?["name"] as? String ?? "") »"))
        title.font = .systemFont(ofSize: 15, weight: .semibold)

        keyRows.orientation = .vertical
        keyRows.alignment = .leading
        keyRows.spacing = 6
        let addField = NSButton(title: String(localized: "Ajouter un champ"), target: self, action: #selector(addFieldClicked(_:)))
        addField.image = NSImage(systemSymbolName: "plus", accessibilityDescription: nil)
        addField.imagePosition = .imageLeading
        addField.bezelStyle = .accessoryBarAction

        ttl.placeholderString = String(localized: "secondes, vide = pas de TTL")
        ttl.widthAnchor.constraint(equalToConstant: 200).isActive = true
        partial.placeholderString = String(localized: "{ status: \"active\" } · vide = tout")
        partial.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        partial.widthAnchor.constraint(equalToConstant: 360).isActive = true
        locale.addItems(withObjectValues: ["", "fr", "en", "de", "es", "it", "simple"])
        locale.placeholderString = String(localized: "aucune")
        locale.widthAnchor.constraint(equalToConstant: 110).isActive = true
        strength.addItems(withTitles: [
            String(localized: "1 · lettres de base"), String(localized: "2 · + accents"), String(localized: "3 · + casse"),
            String(localized: "4 · + ponctuation"), String(localized: "5 · tout"),
        ])
        strength.selectItem(at: 2)
        let collationRow = NSStackView(views: [locale, NSTextField(labelWithString: String(localized: "force :")), strength])
        collationRow.spacing = 6
        name.placeholderString = String(localized: "proposé depuis les clés")
        name.delegate = self
        ttl.delegate = self
        partial.delegate = self
        locale.delegate = self
        for control in [unique, sparse, hidden, strength] as [NSControl] {
            control.target = self
            control.action = #selector(optionChanged(_:))
        }
        name.widthAnchor.constraint(equalToConstant: 360).isActive = true

        let grid = NSGridView(views: [
            [label(String(localized: "Champs :")), keyRows],
            [NSGridCell.emptyContentView, addField],
            [label(String(localized: "Options :")), unique],
            [NSGridCell.emptyContentView, sparse],
            [NSGridCell.emptyContentView, hidden],
            [label(String(localized: "TTL :")), ttl],
            [label(String(localized: "Filtre partiel :")), partial],
            [label(String(localized: "Collation :")), collationRow],
            [label(String(localized: "Nom :")), name],
        ])
        grid.rowSpacing = 8
        grid.columnSpacing = 10
        grid.column(at: 0).xPlacement = .trailing
        grid.rowAlignment = .firstBaseline

        var views: [NSView] = [title, grid]
        recreateNote.font = .systemFont(ofSize: 12)
        recreateNote.textColor = .systemOrange
        recreateNote.isHidden = true
        views.append(recreateNote)
        if favorite.production {
            let field = NSTextField()
            field.placeholderString = database
            field.setAccessibilityLabel(String(localized: "Nom de la base de données"))
            field.widthAnchor.constraint(equalToConstant: 240).isActive = true
            let prompt = label(String(localized: "Production : tapez « \(database) » pour confirmer."))
            prompt.textColor = .systemRed
            let row = NSStackView(views: [prompt, field])
            row.spacing = 8
            views.append(row)
            productionField = field
        }
        problem.textColor = .systemRed
        problem.font = .systemFont(ofSize: 12)
        problem.lineBreakMode = .byWordWrapping
        problem.maximumNumberOfLines = 3
        problem.isHidden = true
        views.append(problem)

        let json = NSButton(title: String(localized: "JSON…"), target: self, action: #selector(jsonClicked(_:)))
        let cancel = cancelButton
        cancel.target = self
        cancel.action = #selector(cancelClicked(_:))
        cancel.keyEquivalent = "\u{1b}"
        confirmButton.title = editing == nil ? String(localized: "Créer l’index") : String(localized: "Modifier l’index")
        confirmButton.target = self
        confirmButton.action = #selector(confirmClicked(_:))
        confirmButton.keyEquivalent = "\r"
        // Return confirms and Escape cancels from any field: the sheet drops the button's key equivalent.
        window.returnButton = confirmButton
        window.cancelButton = cancel
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.setAccessibilityLabel(String(localized: "En attente du serveur"))
        let buttons = NSStackView(views: [json, NSView(), spinner, cancel, confirmButton])
        buttons.spacing = 8
        views.append(buttons)

        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 14
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 18, right: 20)
        stack.translatesAutoresizingMaskIntoConstraints = false
        buttons.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -40).isActive = true
        problem.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -40).isActive = true
        let content = NSView()
        content.addSubview(stack)
        window.contentView = content
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            content.widthAnchor.constraint(equalToConstant: 600),
        ])
        fill(from: editing)
        updateRecreateNote()
        if let productionField {
            productionGate = BulkProductionGate(expected: database, confirmButton: confirmButton)
            productionField.delegate = productionGate
        }
        sheet = window
        resize()
        parent.beginSheet(window)
    }

    @objc private func optionChanged(_ sender: Any?) {
        updateRecreateNote()
    }

    /// Editing: whether the server will drop the index before building it again (same keys, other options), as
    /// `indexes.modify` decides. Only the TTL and hidden change in place; other keys build the new one first.
    private func updateRecreateNote() {
        guard let editing else { return }
        var recreated = false
        if let params = try? parameters() {
            func keyText(_ index: [String: Any]?) -> String {
                ((index?["keys"] as? [[Any]]) ?? []).map { pair in
                    let value = pair.count > 1 ? pair[1] : ""
                    return "\(pair.first as? String ?? ""):\(intValue(value as? NSNumber).map(String.init) ?? "\(value)")"
                }.joined(separator: ",")
            }
            func flag(_ index: [String: Any], _ key: String) -> Bool { index[key] as? Bool == true }
            func json(_ value: Any?) -> String { value.map(compactJSON) ?? "" }
            let sameKeys = keyText(editing) == keyText(params)
            let newName = params["name"] as? String ?? ""
            let inPlace = newName == editing["name"] as? String ?? ""
                && flag(editing, "unique") == flag(params, "unique")
                && flag(editing, "sparse") == flag(params, "sparse")
                && json(editing["partialFilterExpression"]) == json(params["partialFilterExpression"])
                && editing["collation"] == nil && params["collation"] == nil
                && (editing["expireAfterSeconds"] == nil) == (params["expireAfterSeconds"] == nil)
            recreated = sameKeys && !inPlace
        }
        recreateNote.stringValue = recreated
            ? String(localized: "Mêmes clés, autres options : l’index sera supprimé puis recréé. Pendant sa construction, les requêtes ne pourront pas l’utiliser.")
            : ""
        let changed = recreateNote.isHidden == recreated
        recreateNote.isHidden = !recreated
        if changed { resize() }
    }

    private func label(_ text: String) -> NSTextField {
        let field = NSTextField(labelWithString: text)
        field.font = .systemFont(ofSize: 12)
        return field
    }

    private func resize() {
        guard let sheet, let content = sheet.contentView else { return }
        content.layoutSubtreeIfNeeded()
        sheet.setContentSize(content.fittingSize)
    }

    // MARK: - Fields

    @discardableResult
    private func addRow(field: String = "", direction: Any = 1) -> KeyRow {
        let row = KeyRow()
        row.field.addItems(withObjectValues: suggestions)
        row.field.stringValue = field
        row.field.completes = true
        row.field.placeholderString = String(localized: "champ")
        row.field.delegate = self
        row.field.widthAnchor.constraint(equalToConstant: 240).isActive = true
        row.direction.addItems(withTitles: Self.directions.map(\.title))
        let position = Self.directions.firstIndex { "\($0.value)" == "\(direction)" } ?? 0
        row.direction.selectItem(at: position)
        row.direction.target = self
        row.direction.action = #selector(directionChanged(_:))
        row.remove.image = NSImage(systemSymbolName: "minus", accessibilityDescription: String(localized: "Retirer ce champ"))
        row.remove.bezelStyle = .accessoryBarAction
        row.remove.target = self
        row.remove.action = #selector(removeRowClicked(_:))
        rows.append(row)
        keyRows.addArrangedSubview(row.view)
        updateRemoveButtons()
        return row
    }

    private func updateRemoveButtons() {
        rows.forEach { $0.remove.isEnabled = rows.count > 1 }
    }

    @objc private func addFieldClicked(_ sender: Any?) {
        let row = addRow()
        resize()
        sheet?.makeFirstResponder(row.field)
        updateName()
    }

    @objc private func removeRowClicked(_ sender: NSButton) {
        guard rows.count > 1, let index = rows.firstIndex(where: { $0.remove === sender }) else { return }
        let row = rows.remove(at: index)
        keyRows.removeArrangedSubview(row.view)
        row.view.removeFromSuperview()
        updateRemoveButtons()
        resize()
        updateName()
        updateRecreateNote()
    }

    @objc private func directionChanged(_ sender: Any?) {
        updateName()
        updateRecreateNote()
    }

    func controlTextDidChange(_ notification: Notification) {
        if notification.object as? NSTextField === name {
            nameEdited = !name.stringValue.isEmpty
        } else {
            updateName()
        }
        updateRecreateNote()
    }

    func comboBoxSelectionDidChange(_ notification: Notification) {
        DispatchQueue.main.async {
            self.updateName()
            self.updateRecreateNote()
        }
    }

    private var keys: [[Any]] {
        rows.compactMap { row in
            let field = row.field.stringValue.trimmingCharacters(in: .whitespaces)
            guard !field.isEmpty else { return nil }
            return [field, Self.directions[max(0, row.direction.indexOfSelectedItem)].value]
        }
    }

    /// `champ_1_autre_-1`, as MongoDB names an index by default, until the name is typed.
    private var automaticName: String {
        keys.map { "\($0[0])_\($0[1])" }.joined(separator: "_")
    }

    private func updateName() {
        if !nameEdited { name.stringValue = automaticName }
    }

    /// The field paths of a sample of documents, offered in each field's list.
    private func loadSuggestions() {
        let params: [String: Any] = ["connection": favorite.id, "database": database, "collection": collection, "size": 1000]
        rpc.request(method: "schema.analyze", params: params) { [weak self] result in
            guard case .success(let value) = result,
                  let fields = (value as? [String: Any])?["fields"] as? [[String: Any]] else { return }
            let paths = fields.compactMap { $0["path"] as? String }
            DispatchQueue.main.async {
                guard let self else { return }
                self.suggestions = paths
                for row in self.rows {
                    row.field.removeAllItems()
                    row.field.addItems(withObjectValues: paths)
                }
            }
        }
    }

    /// Puts an index definition (as `indexes.list` gives it, or read back from the JSON) into the form.
    private func fill(from index: [String: Any]?) {
        rows.forEach {
            keyRows.removeArrangedSubview($0.view)
            $0.view.removeFromSuperview()
        }
        rows = []
        let pairs = (index?["keys"] as? [[Any]]) ?? []
        if pairs.isEmpty { addRow() }
        for pair in pairs where pair.count == 2 {
            addRow(field: pair[0] as? String ?? "", direction: intValue(pair[1] as? NSNumber).map { $0 as Any } ?? pair[1])
        }
        unique.state = index?["unique"] as? Bool == true ? .on : .off
        sparse.state = index?["sparse"] as? Bool == true ? .on : .off
        hidden.state = index?["hidden"] as? Bool == true ? .on : .off
        ttl.stringValue = intValue(index?["expireAfterSeconds"]).map(String.init) ?? ""
        partial.stringValue = (index?["partialFilterExpression"] as? [String: Any]).map(compactJSON) ?? ""
        let collation = index?["collation"] as? [String: Any]
        locale.stringValue = collation?["locale"] as? String ?? ""
        strength.selectItem(at: max(0, min(4, (intValue(collation?["strength"]) ?? 3) - 1)))
        let given = index?["name"] as? String ?? ""
        nameEdited = !given.isEmpty && given != automaticName
        name.stringValue = given.isEmpty ? automaticName : given
    }

    // MARK: - Reading the form

    private struct FormError: Error {
        let message: String
    }

    /// The parameters of `indexes.create`, or why the form cannot make an index.
    private func parameters() throws -> [String: Any] {
        let keys = self.keys
        guard !keys.isEmpty else { throw FormError(message: String(localized: "Indiquez au moins un champ.")) }
        var params: [String: Any] = ["keys": keys]
        let chosenName = name.stringValue.trimmingCharacters(in: .whitespaces)
        params["name"] = chosenName.isEmpty ? automaticName : chosenName
        if unique.state == .on { params["unique"] = true }
        if sparse.state == .on { params["sparse"] = true }
        if hidden.state == .on { params["hidden"] = true }
        let ttlText = ttl.stringValue.trimmingCharacters(in: .whitespaces)
        if !ttlText.isEmpty {
            guard let seconds = Int(ttlText), seconds >= 0 else {
                throw FormError(message: String(localized: "TTL invalide : un nombre de secondes est attendu."))
            }
            guard keys.count == 1 else { throw FormError(message: String(localized: "Un index TTL porte sur un seul champ.")) }
            params["expireAfterSeconds"] = seconds
        }
        let partialText = partial.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if !partialText.isEmpty {
            do {
                params["partialFilterExpression"] = try ShellSyntax.parse(partialText)
            } catch {
                throw FormError(message: String(localized: "Filtre partiel illisible : \(Self.syntaxMessage(error))"))
            }
        }
        let localeText = locale.stringValue.trimmingCharacters(in: .whitespaces)
        if !localeText.isEmpty {
            params["collation"] = ["locale": localeText, "strength": strength.indexOfSelectedItem + 1]
        }
        return params
    }

    private static func syntaxMessage(_ error: Error) -> String {
        if case .syntax(let message, let position)? = error as? ShellSyntax.Error {
            let next = position + 1
            return String(localized: "\(message) (position \(next))")
        }
        return error.localizedDescription
    }

    private func showProblem(_ text: String?) {
        problem.stringValue = text ?? ""
        problem.isHidden = text == nil
        resize()
    }

    // MARK: - JSON

    /// The `createIndexes` command the form stands for, keys in their order.
    private func commandText(_ params: [String: Any]) -> String {
        let keys = (params["keys"] as? [[Any]] ?? []).map { pair in
            "\(compactJSON(pair[0])): \(compactJSON(pair[1]))"
        }.joined(separator: ", ")
        var lines = ["    \"key\": { \(keys) }", "    \"name\": \(compactJSON(params["name"] ?? ""))"]
        for option in ["unique", "sparse", "hidden", "expireAfterSeconds", "partialFilterExpression", "collation"] {
            if let value = params[option] { lines.append("    \"\(option)\": \(compactJSON(value))") }
        }
        return "{\n  \"createIndexes\": \(compactJSON(collection)),\n  \"indexes\": [ {\n" + lines.joined(separator: ",\n") + "\n  } ]\n}"
    }

    @objc private func jsonClicked(_ sender: Any?) {
        guard let sheet else { return }
        let params: [String: Any]
        do {
            params = try parameters()
        } catch {
            return showProblem((error as? FormError)?.message ?? error.localizedDescription)
        }
        let alert = NSAlert()
        alert.messageText = String(localized: "Commande createIndexes")
        alert.informativeText = String(localized: "Modifiez-la puis « Appliquer » : le formulaire reprend la définition.")
        let scroll = NSTextView.scrollableTextView()
        scroll.frame = NSRect(x: 0, y: 0, width: 460, height: 220)
        scroll.borderType = .bezelBorder
        let text = scroll.documentView as? NSTextView
        text?.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        text?.isAutomaticQuoteSubstitutionEnabled = false
        text?.string = commandText(params)
        alert.accessoryView = scroll
        alert.addButton(withTitle: String(localized: "Appliquer"))
        alert.addButton(withTitle: String(localized: "Annuler"))
        alert.beginSheetModal(for: sheet) { [weak self] response in
            guard let self, response == .alertFirstButtonReturn, let edited = text?.string else { return }
            self.apply(json: edited)
        }
    }

    /// Reads a `createIndexes` command (or a single index definition) back into the form.
    private func apply(json: String) {
        do {
            let command = try ShellSyntax.parseOrdered(json)
            var definition = command
            if let indexes = command["indexes"] as? [Any], let first = indexes.first as? OrderedObject {
                definition = first
            }
            guard let key = definition["key"] as? OrderedObject, key.count > 0 else {
                throw FormError(message: String(localized: "« key » manquant"))
            }
            var index = definition.dictionary
            index["keys"] = key.pairs.map { [$0.key, $0.value] }
            fill(from: index)
            updateRecreateNote()
            showProblem(nil)
            resize()
        } catch {
            showProblem(String(localized: "JSON illisible : \((error as? FormError)?.message ?? Self.syntaxMessage(error))"))
        }
    }

    // MARK: - Buttons

    @objc private func cancelClicked(_ sender: Any?) {
        close()
    }

    @objc private func confirmClicked(_ sender: Any?) {
        guard !waiting else { return }
        if let productionField, productionField.stringValue != database { return }
        do {
            var params = try parameters()
            if let editing {
                // `name` is the index changed; the name chosen in the form becomes `newName`.
                params["newName"] = params["name"]
                params["name"] = editing["name"]
            }
            // The sheet stays until the server answers: its error is shown here, the form kept to correct it.
            setWaiting(true)
            showProblem(nil)
            done?(params) { [weak self] error in
                guard let self else { return }
                self.setWaiting(false)
                if let error {
                    self.showProblem(error)
                } else {
                    self.close()
                }
            }
        } catch {
            showProblem((error as? FormError)?.message ?? error.localizedDescription)
        }
    }

    private func setWaiting(_ on: Bool) {
        waiting = on
        if on { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
        confirmButton.isEnabled = !on && (productionField == nil || productionField?.stringValue == database)
        cancelButton.isEnabled = !on
    }

    private func close() {
        if let sheet { parent?.endSheet(sheet) }
        sheet = nil
        productionGate = nil
        done = nil
    }
}
