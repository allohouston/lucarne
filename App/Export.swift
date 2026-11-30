import AppKit
import Engine

/// What an export reads: documents of one collection (selected, filtered or all), or whole collections of a
/// database.
struct ExportSource {
    var favorite: Favorite
    var database: String
    /// One collection, or the collections of a database.
    var collections: [String]
    var wholeDatabase: Bool
    /// One collection only: the tab's query and the selected documents.
    var filter: [String: Any] = [:]
    var filterText = ""
    var projection: OrderedObject?
    var sort: OrderedObject?
    var selectedIds: [Any] = []
    var preferSelection = false
}

enum ExportFormat: Int, CaseIterable {
    case csv, xlsx, json, jsonLines, bson

    var title: String {
        switch self {
        case .csv: return "CSV"
        case .xlsx: return String(localized: "Excel (.xlsx)")
        case .json: return "JSON"
        case .jsonLines: return "JSON Lines"
        case .bson: return String(localized: "BSON (mongodump)")
        }
    }

    var detail: String {
        switch self {
        case .csv: return String(localized: "Texte en colonnes pour un tableur. Les sous-documents sont aplatis (address.city), les types ne sont pas gardés.")
        case .xlsx: return String(localized: "Classeur Excel avec de vrais nombres et de vraies dates (UTC). Une feuille par collection.")
        case .json: return String(localized: "Un tableau JSON de documents, en Extended JSON.")
        case .jsonLines: return String(localized: "Un document par ligne, comme mongoexport : le dump brut, facile à relire ou à réimporter.")
        case .bson: return String(localized: "Le format de mongodump, sans perte : rechargeable par mongorestore, index compris.")
        }
    }

    var fileExtension: String {
        switch self {
        case .csv: return "csv"
        case .xlsx: return "xlsx"
        case .json: return "json"
        case .jsonLines: return "jsonl"
        case .bson: return "bson"
        }
    }

    var engineName: String {
        switch self {
        case .csv: return "csv"
        case .xlsx: return "xlsx"
        case .json: return "json"
        case .jsonLines: return "jsonl"
        case .bson: return "bson"
        }
    }
}

/// Asks what to export and where, then writes it, collection after collection, with progress and Cancel.
final class ExportController: NSObject {
    private enum Scope: Int { case selection, filter, collection }

    private let rpc: AppEngine
    private let source: ExportSource
    private weak var parent: NSWindow?
    private var onFinish: ((String?, Bool) -> Void)?

    private var sheet: NSWindow?
    private var scopeRadios: [NSButton] = []
    private var formatRadios: [NSButton] = []
    private var collectionBoxes: [NSButton] = []
    private let separatorPopup = NSPopUpButton()
    private let typesPopup = NSPopUpButton()
    private let gzipBox = NSButton(checkboxWithTitle: String(localized: "Compresser (--gzip)"), target: nil, action: nil)
    private let optionsRow = NSStackView()
    private let exportButton = NSButton(title: String(localized: "Exporter…"), target: nil, action: nil)

    private var progressWindow: NSWindow?
    private let progressBar = NSProgressIndicator()
    private let progressTitle = NSTextField(labelWithString: "")
    private let progressLabel = NSTextField(labelWithString: "")
    private var requestId: String?
    private var cancelled = false

    private static let lastFormatKey = "Lucarne.export.format"
    private static let lastSeparatorKey = "Lucarne.export.separator"
    private static let lastCanonicalKey = "Lucarne.export.canonical"
    private static let lastGzipKey = "Lucarne.export.gzip"

    init(rpc: AppEngine, source: ExportSource, parent: NSWindow) {
        self.rpc = rpc
        self.source = source
        self.parent = parent
    }

    func start(done: @escaping (String?, Bool) -> Void) {
        onFinish = done
        showSheet()
    }

    // MARK: - The sheet

    private func showSheet() {
        guard let parent else { return }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 540, height: 300), styleMask: [.titled], backing: .buffered, defer: true)
        var rows: [NSView] = []

        let accent = favoriteColor(source.favorite.color)
        let title = NSTextField(labelWithString: source.wholeDatabase
            ? String(localized: "Exporter la base \(source.database)")
            : String(localized: "Exporter \(source.collections.first ?? "")"))
        title.font = .systemFont(ofSize: 15, weight: .semibold)
        rows.append(title)
        rows.append(destination(accent: accent))

        if source.wholeDatabase {
            rows.append(sectionLabel(String(localized: "Collections")))
            rows.append(collectionList())
        } else {
            rows.append(sectionLabel(String(localized: "Documents")))
            rows.append(scopeChoice())
        }

        rows.append(sectionLabel(String(localized: "Format")))
        rows.append(formatChoice())
        optionsRow.orientation = .horizontal
        optionsRow.spacing = 8
        optionsRow.alignment = .centerY
        rows.append(optionsRow)

        let cancel = NSButton(title: String(localized: "Annuler"), target: self, action: #selector(cancelSheet(_:)))
        cancel.keyEquivalent = "\u{1b}"
        exportButton.target = self
        exportButton.action = #selector(confirmSheet(_:))
        exportButton.keyEquivalent = "\r"
        let buttons = NSStackView(views: [NSView(), cancel, exportButton])
        buttons.spacing = 8
        rows.append(buttons)

        let stack = NSStackView(views: rows)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 18, right: 20)
        stack.translatesAutoresizingMaskIntoConstraints = false
        for row in rows where row !== title {
            row.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -40).isActive = true
        }
        let band = NSView()
        band.wantsLayer = true
        band.layer?.backgroundColor = (accent ?? .clear).cgColor
        band.isHidden = accent == nil
        band.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView()
        content.addSubview(band)
        content.addSubview(stack)
        window.contentView = content
        NSLayoutConstraint.activate([
            band.topAnchor.constraint(equalTo: content.topAnchor),
            band.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            band.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            band.heightAnchor.constraint(equalToConstant: 5),
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            content.widthAnchor.constraint(equalToConstant: 540),
        ])
        formatChanged(nil)
        content.layoutSubtreeIfNeeded()
        window.setContentSize(content.fittingSize)
        sheet = window
        parent.beginSheet(window)
    }

    private func sectionLabel(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text.uppercased())
        label.font = .systemFont(ofSize: 10.5, weight: .semibold)
        label.textColor = .secondaryLabelColor
        return label
    }

    /// Connection › database › collection, the connection in its own color.
    private func destination(accent: NSColor?) -> NSView {
        func symbolView(_ name: String, _ tint: NSColor, _ size: CGFloat = 11) -> NSImageView {
            let view = NSImageView(image: NSImage(systemSymbolName: name, accessibilityDescription: nil) ?? NSImage())
            view.symbolConfiguration = .init(pointSize: size, weight: .semibold)
            view.contentTintColor = tint
            return view
        }
        func text(_ string: String, _ color: NSColor, _ weight: NSFont.Weight) -> NSTextField {
            let field = NSTextField(labelWithString: string)
            field.font = .systemFont(ofSize: 12, weight: weight)
            field.textColor = color
            field.lineBreakMode = .byTruncatingMiddle
            field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            return field
        }
        var views: [NSView] = []
        if let accent {
            let pill = NSStackView(views: [symbolView("server.rack", .white, 10), text(source.favorite.name, .white, .bold)])
            pill.spacing = 5
            pill.edgeInsets = NSEdgeInsets(top: 3, left: 8, bottom: 3, right: 8)
            pill.wantsLayer = true
            pill.layer?.backgroundColor = accent.cgColor
            pill.layer?.cornerRadius = 6
            views.append(pill)
        } else {
            views.append(symbolView("server.rack", .secondaryLabelColor))
            views.append(text(source.favorite.name, .labelColor, .semibold))
        }
        views.append(symbolView("chevron.right", .tertiaryLabelColor, 9))
        views.append(symbolView("cylinder", .secondaryLabelColor))
        views.append(text(source.database, .labelColor, source.wholeDatabase ? .semibold : .regular))
        if !source.wholeDatabase, let collection = source.collections.first {
            views.append(symbolView("chevron.right", .tertiaryLabelColor, 9))
            views.append(symbolView("tablecells", .secondaryLabelColor))
            views.append(text(collection, .labelColor, .semibold))
        }
        let row = NSStackView(views: views)
        row.alignment = .centerY
        row.spacing = 6
        row.edgeInsets = NSEdgeInsets(top: 8, left: 10, bottom: 8, right: 10)
        row.wantsLayer = true
        row.layer?.cornerRadius = 8
        row.layer?.borderWidth = 1
        row.layer?.borderColor = NSColor.separatorColor.cgColor
        return row
    }

    private func scopeChoice() -> NSView {
        let count = source.selectedIds.count
        let options: [(Scope, String, Bool)] = [
            (.selection, countText(count, one: String(localized: "document sélectionné"), many: String(localized: "documents sélectionnés")), count > 0),
            (.filter, String(localized: "Le filtre courant : \(source.filterText.isEmpty ? "{}" : source.filterText)"), !source.filter.isEmpty),
            (.collection, String(localized: "Toute la collection"), true),
        ]
        let preferred: Scope = source.preferSelection && count > 0 ? .selection : (!source.filter.isEmpty ? .filter : .collection)
        scopeRadios = options.map { scope, title, enabled in
            let radio = NSButton(radioButtonWithTitle: title, target: self, action: #selector(scopeChanged(_:)))
            radio.tag = scope.rawValue
            radio.isEnabled = enabled
            radio.state = scope == preferred ? .on : .off
            radio.lineBreakMode = .byTruncatingTail
            return radio
        }
        let stack = NSStackView(views: scopeRadios)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 4
        return stack
    }

    private func collectionList() -> NSView {
        let list = NSStackView()
        list.orientation = .vertical
        list.alignment = .leading
        list.spacing = 2
        collectionBoxes = source.collections.map { name in
            let box = NSButton(checkboxWithTitle: name, target: self, action: #selector(collectionToggled(_:)))
            box.state = .on
            list.addArrangedSubview(box)
            return box
        }
        let document = ExportFlippedView()
        document.addSubview(list)
        list.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            list.topAnchor.constraint(equalTo: document.topAnchor, constant: 6),
            list.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: 8),
            list.trailingAnchor.constraint(lessThanOrEqualTo: document.trailingAnchor),
            document.bottomAnchor.constraint(equalTo: list.bottomAnchor, constant: 6),
            document.widthAnchor.constraint(equalToConstant: 480),
        ])
        let scroll = NSScrollView()
        scroll.documentView = document
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.heightAnchor.constraint(equalToConstant: min(180, CGFloat(source.collections.count) * 20 + 14)).isActive = true
        let all = NSButton(title: String(localized: "Tout cocher"), target: self, action: #selector(checkAll(_:)))
        all.bezelStyle = .accessoryBarAction
        all.controlSize = .small
        let none = NSButton(title: String(localized: "Tout décocher"), target: self, action: #selector(checkNone(_:)))
        none.bezelStyle = .accessoryBarAction
        none.controlSize = .small
        let buttons = NSStackView(views: [all, none, NSView()])
        let stack = NSStackView(views: [scroll, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 4
        scroll.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        buttons.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        return stack
    }

    private func formatChoice() -> NSView {
        let saved = ExportFormat(rawValue: UserDefaults.standard.integer(forKey: Self.lastFormatKey)) ?? .csv
        var rows: [NSView] = []
        formatRadios = ExportFormat.allCases.map { format in
            let radio = NSButton(radioButtonWithTitle: format.title, target: self, action: #selector(formatChanged(_:)))
            radio.tag = format.rawValue
            radio.state = format == saved ? .on : .off
            let detail = NSTextField(wrappingLabelWithString: format.detail)
            detail.font = .systemFont(ofSize: 11)
            detail.textColor = .secondaryLabelColor
            // The explanation lines up under the radio's title.
            let indent = NSStackView(views: [detail])
            indent.edgeInsets = NSEdgeInsets(top: 0, left: 20, bottom: 0, right: 0)
            let block = NSStackView(views: [radio, indent])
            block.orientation = .vertical
            block.alignment = .leading
            block.spacing = 1
            indent.widthAnchor.constraint(equalTo: block.widthAnchor).isActive = true
            rows.append(block)
            return radio
        }
        let stack = NSStackView(views: rows)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        for row in rows { row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }

        separatorPopup.addItems(withTitles: [String(localized: "Virgule ( , )"), String(localized: "Point-virgule ( ; )"), String(localized: "Tabulation")])
        separatorPopup.selectItem(at: UserDefaults.standard.integer(forKey: Self.lastSeparatorKey))
        typesPopup.addItems(withTitles: [String(localized: "Lisible (EJSON relaxed)"), String(localized: "Types gardés (EJSON canonique)")])
        typesPopup.selectItem(at: UserDefaults.standard.bool(forKey: Self.lastCanonicalKey) ? 1 : 0)
        gzipBox.state = UserDefaults.standard.bool(forKey: Self.lastGzipKey) ? .on : .off
        return stack
    }

    private var format: ExportFormat {
        ExportFormat(rawValue: formatRadios.first { $0.state == .on }?.tag ?? 0) ?? .csv
    }

    private var scope: Scope {
        Scope(rawValue: scopeRadios.first { $0.state == .on }?.tag ?? Scope.collection.rawValue) ?? .collection
    }

    private var chosenCollections: [String] {
        source.wholeDatabase ? collectionBoxes.filter { $0.state == .on }.map(\.title) : source.collections
    }

    @objc private func scopeChanged(_ sender: NSButton) {
        scopeRadios.forEach { $0.state = $0 === sender ? .on : .off }
    }

    @objc private func formatChanged(_ sender: NSButton?) {
        if let sender { formatRadios.forEach { $0.state = $0 === sender ? .on : .off } }
        optionsRow.arrangedSubviews.forEach {
            optionsRow.removeArrangedSubview($0)
            $0.removeFromSuperview()
        }
        func label(_ text: String) -> NSTextField {
            let field = NSTextField(labelWithString: text)
            field.font = .systemFont(ofSize: 12)
            return field
        }
        switch format {
        case .csv:
            optionsRow.addArrangedSubview(label(String(localized: "Séparateur :")))
            optionsRow.addArrangedSubview(separatorPopup)
        case .json, .jsonLines:
            optionsRow.addArrangedSubview(label(String(localized: "Valeurs :")))
            optionsRow.addArrangedSubview(typesPopup)
        case .bson:
            optionsRow.addArrangedSubview(gzipBox)
        case .xlsx:
            optionsRow.addArrangedSubview(label(String(localized: "Colonnes détectées sur les 1 000 premiers documents de chaque collection.")))
        }
        if format == .csv {
            optionsRow.addArrangedSubview(label(String(localized: "Colonnes détectées sur les 1 000 premiers documents.")))
        }
        updateExportButton()
    }

    @objc private func collectionToggled(_ sender: NSButton) {
        updateExportButton()
    }

    @objc private func checkAll(_ sender: Any?) {
        collectionBoxes.forEach { $0.state = .on }
        updateExportButton()
    }

    @objc private func checkNone(_ sender: Any?) {
        collectionBoxes.forEach { $0.state = .off }
        updateExportButton()
    }

    private func updateExportButton() {
        exportButton.isEnabled = !chosenCollections.isEmpty
    }

    @objc private func cancelSheet(_ sender: Any?) {
        closeSheet()
        finish(nil, ok: true)
    }

    @objc private func confirmSheet(_ sender: Any?) {
        UserDefaults.standard.set(format.rawValue, forKey: Self.lastFormatKey)
        UserDefaults.standard.set(separatorPopup.indexOfSelectedItem, forKey: Self.lastSeparatorKey)
        UserDefaults.standard.set(typesPopup.indexOfSelectedItem == 1, forKey: Self.lastCanonicalKey)
        UserDefaults.standard.set(gzipBox.state == .on, forKey: Self.lastGzipKey)
        let plan = Plan(
            format: format, collections: chosenCollections, scope: scope,
            separator: [",", ";", "\t"][max(0, separatorPopup.indexOfSelectedItem)],
            canonical: typesPopup.indexOfSelectedItem == 1, gzip: gzipBox.state == .on
        )
        closeSheet()
        DispatchQueue.main.async { self.chooseDestination(plan) }
    }

    private func closeSheet() {
        if let sheet { parent?.endSheet(sheet) }
        sheet = nil
    }

    // MARK: - Destination

    private struct Plan {
        var format: ExportFormat
        var collections: [String]
        var scope: Scope
        var separator: String
        var canonical: Bool
        var gzip: Bool
    }

    /// One file (a collection, or a workbook of the whole base), or a folder: `<base>/` with one file per
    /// collection, laid out like mongodump's for BSON.
    private func chooseDestination(_ plan: Plan) {
        guard let parent else { return }
        let oneFile = plan.format == .xlsx || (!source.wholeDatabase && plan.format != .bson)
        if oneFile {
            let panel = NSSavePanel()
            let base = source.wholeDatabase ? source.database : (source.collections.first ?? "export")
            panel.nameFieldStringValue = "\(base).\(plan.format.fileExtension)"
            panel.canCreateDirectories = true
            panel.beginSheetModal(for: parent) { [weak self] response in
                guard let self else { return }
                guard response == .OK, let url = panel.url else { return self.finish(nil, ok: true) }
                DispatchQueue.main.async { self.run(plan, file: url, folder: nil) }
            }
        } else {
            let panel = NSOpenPanel()
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            panel.canCreateDirectories = true
            panel.prompt = String(localized: "Exporter ici")
            panel.message = plan.format == .bson
                ? String(localized: "Le dossier « \(source.database) » y sera créé, au format de mongodump.")
                : String(localized: "Le dossier « \(source.database) » y sera créé, avec un fichier par collection.")
            panel.beginSheetModal(for: parent) { [weak self] response in
                guard let self else { return }
                guard response == .OK, let url = panel.url else { return self.finish(nil, ok: true) }
                DispatchQueue.main.async { self.run(plan, file: nil, folder: url) }
            }
        }
    }

    /// `<parent>/<base>`, or `<base> 2`… when that name is taken.
    private func freshFolder(in parent: URL) throws -> URL {
        var url = parent.appendingPathComponent(source.database)
        var counter = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = parent.appendingPathComponent("\(source.database) \(counter)")
            counter += 1
        }
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    // MARK: - Writing

    private func run(_ plan: Plan, file: URL?, folder: URL?) {
        let target: URL
        do {
            target = try folder.map(freshFolder(in:)) ?? file!
        } catch {
            return finish(String(localized: "export : impossible de créer le dossier"), ok: false)
        }
        showProgress()
        let started = Date()
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("lucarne-export-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        var sheets: [XLSXPackage.Sheet] = []
        var total = 0
        var truncated: [String] = []

        func cleanUp() {
            try? FileManager.default.removeItem(at: scratch)
        }

        func next(_ position: Int) {
            guard !cancelled else {
                cleanUp()
                return finish(String(localized: "export annulé"), ok: true)
            }
            guard position < plan.collections.count else {
                if plan.format == .xlsx {
                    progressLabel.stringValue = String(localized: "écriture du classeur…")
                    progressBar.isIndeterminate = true
                    progressBar.startAnimation(nil)
                    DispatchQueue.global(qos: .userInitiated).async {
                        let result = Result { try XLSXPackage.write(sheets: sheets, to: target) }
                        DispatchQueue.main.async {
                            cleanUp()
                            if case .failure(let error) = result {
                                try? FileManager.default.removeItem(at: target)
                                return self.finish(String(localized: "export interrompu : \(error.localizedDescription)"), ok: false)
                            }
                            self.done(total: total, collections: plan.collections.count, target: target, started: started, truncated: truncated)
                        }
                    }
                } else {
                    cleanUp()
                    done(total: total, collections: plan.collections.count, target: target, started: started, truncated: truncated)
                }
                return
            }
            let collection = plan.collections[position]
            progressTitle.stringValue = plan.collections.count > 1
                ? String(localized: "\(collection) · \(position + 1) / \(plan.collections.count)")
                : String(localized: "Export de \(source.database).\(collection)")
            let output: URL
            switch plan.format {
            case .xlsx: output = scratch.appendingPathComponent("\(position).xml")
            case .bson: output = target.appendingPathComponent("\(collection).bson" + (plan.gzip ? ".gz" : ""))
            default: output = folder == nil ? target : target.appendingPathComponent("\(collection).\(plan.format.fileExtension)")
            }
            exportCollection(collection, plan: plan, to: output) { [weak self] result in
                guard let self else { return }
                switch result {
                case .success(let outcome):
                    total += outcome.exported
                    if outcome.truncated { truncated.append(collection) }
                    if plan.format == .xlsx { sheets.append(.init(name: collection, rows: output)) }
                    if plan.format == .bson {
                        self.writeMetadata(collection, plan: plan, folder: target) { error in
                            if let error {
                                cleanUp()
                                return self.finish(String(localized: "export interrompu : \(error.localizedDescription)"), ok: false)
                            }
                            next(position + 1)
                        }
                    } else {
                        next(position + 1)
                    }
                case .failure(let error):
                    cleanUp()
                    try? FileManager.default.removeItem(at: output)
                    self.finish(
                        self.cancelled ? String(localized: "export annulé") : String(localized: "export interrompu : \(error.localizedDescription)"),
                        ok: self.cancelled
                    )
                }
            }
        }
        next(0)
    }

    private struct Outcome {
        var exported: Int
        var truncated: Bool
    }

    private func exportCollection(_ collection: String, plan: Plan, to url: URL, done: @escaping (Result<Outcome, Error>) -> Void) {
        var params: [String: Any] = ["connection": source.favorite.id, "database": source.database, "collection": collection]
        if !source.wholeDatabase {
            switch plan.scope {
            case .selection: params["filter"] = ["_id": ["$in": source.selectedIds]]
            case .filter: params["filter"] = source.filter
            case .collection: break
            }
            if plan.scope != .selection {
                if let projection = source.projection { params["projection"] = projection }
                if let sort = source.sort { params["sort"] = sort }
            }
        }
        params["format"] = plan.format.engineName
        switch plan.format {
        case .csv: params["separator"] = plan.separator
        case .json, .jsonLines: params["canonical"] = plan.canonical
        default: break
        }
        progressBar.isIndeterminate = true
        progressBar.startAnimation(nil)
        progressLabel.stringValue = String(localized: "comptage…")
        var countParams = params
        countParams["format"] = nil
        rpc.request(method: "documents.count", params: countParams) { [weak self] result in
            DispatchQueue.main.async {
                guard let self, !self.cancelled else { return done(.failure(CancellationError())) }
                let expected = (try? result.get()).flatMap { intValue(($0 as? [String: Any])?["count"]) }
                self.write(params, to: url, gzip: plan.format == .bson && plan.gzip, expected: expected, done: done)
            }
        }
    }

    private func write(_ params: [String: Any], to url: URL, gzip: Bool, expected: Int?, done: @escaping (Result<Outcome, Error>) -> Void) {
        let sink: (write: (Data) throws -> Void, close: () throws -> Void)
        do {
            if gzip {
                let writer = try GzipFileWriter(url: url)
                sink = (writer.write, writer.close)
            } else {
                guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
                    throw RpcFailure(message: String(localized: "impossible d’écrire \(url.lastPathComponent)"))
                }
                let handle = try FileHandle(forWritingTo: url)
                sink = ({ try handle.write(contentsOf: $0) }, { try handle.close() })
            }
        } catch {
            return done(.failure(error))
        }
        var params = params
        let requestId = UUID().uuidString
        self.requestId = requestId
        params["requestId"] = requestId
        if let expected {
            progressBar.isIndeterminate = false
            progressBar.maxValue = Double(max(expected, 1))
            progressBar.doubleValue = 0
        }
        rpc.export(
            params: params,
            write: sink.write,
            onProgress: { [weak self] written in
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.progressBar.doubleValue = Double(written)
                    self.progressLabel.stringValue = expected.map { String(localized: "\(grouped(written)) / \(grouped($0)) documents") }
                        ?? countText(written, one: String(localized: "document"), many: String(localized: "documents"))
                }
            },
            completion: { result in
                let closed = Result { try sink.close() }
                DispatchQueue.main.async {
                    switch (result, closed) {
                    case (.success(let value), .success):
                        let object = value as? [String: Any]
                        done(.success(Outcome(exported: intValue(object?["exported"]) ?? 0, truncated: object?["truncated"] as? Bool == true)))
                    case (.failure(let error), _), (_, .failure(let error)):
                        done(.failure(error))
                    }
                }
            }
        )
    }

    private func writeMetadata(_ collection: String, plan: Plan, folder: URL, done: @escaping (Error?) -> Void) {
        let params: [String: Any] = ["connection": source.favorite.id, "database": source.database, "collection": collection]
        rpc.request(method: "export.metadata", params: params) { result in
            DispatchQueue.main.async {
                do {
                    let text = try ((result.get() as? [String: Any])?["text"] as? String).unwrap()
                    let url = folder.appendingPathComponent("\(collection).metadata.json" + (plan.gzip ? ".gz" : ""))
                    if plan.gzip {
                        let writer = try GzipFileWriter(url: url)
                        try writer.write(Data(text.utf8))
                        try writer.close()
                    } else {
                        try Data(text.utf8).write(to: url)
                    }
                    done(nil)
                } catch {
                    done(error)
                }
            }
        }
    }

    private func done(total: Int, collections: Int, target: URL, started: Date, truncated: [String]) {
        let seconds = String(format: "%.1f", Date().timeIntervalSince(started))
        let counted = countText(total, one: String(localized: "document exporté"), many: String(localized: "documents exportés"))
        var message = collections > 1
            ? String(localized: "\(counted) (\(collections) collections) dans \(target.lastPathComponent) · \(seconds) s")
            : String(localized: "\(counted) dans \(target.lastPathComponent) · \(seconds) s")
        if !truncated.isEmpty {
            message += String(localized: " — limite Excel atteinte : \(truncated.joined(separator: ", "))")
        }
        finish(message, ok: truncated.isEmpty)
        NSWorkspace.shared.activateFileViewerSelecting([target])
    }

    // MARK: - Progress

    private func showProgress() {
        guard let parent else { return }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 110), styleMask: [.titled], backing: .buffered, defer: false)
        progressTitle.font = .systemFont(ofSize: 13, weight: .semibold)
        progressTitle.lineBreakMode = .byTruncatingMiddle
        progressBar.isIndeterminate = true
        progressBar.style = .bar
        progressBar.startAnimation(nil)
        progressBar.setAccessibilityLabel(String(localized: "Progression de l’export"))
        progressLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        progressLabel.textColor = .secondaryLabelColor
        let cancel = NSButton(title: String(localized: "Annuler"), target: self, action: #selector(cancel(_:)))
        cancel.bezelStyle = .rounded
        cancel.keyEquivalent = "\u{1b}"
        let bottom = NSStackView(views: [progressLabel, NSView(), cancel])
        let stack = NSStackView(views: [progressTitle, progressBar, bottom])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.edgeInsets = NSEdgeInsets(top: 16, left: 16, bottom: 12, right: 16)
        stack.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView()
        content.addSubview(stack)
        window.contentView = content
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            progressBar.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -32),
            bottom.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -32),
            progressTitle.widthAnchor.constraint(lessThanOrEqualTo: stack.widthAnchor, constant: -32),
        ])
        progressWindow = window
        parent.beginSheet(window)
    }

    @objc private func cancel(_ sender: Any?) {
        cancelled = true
        progressLabel.stringValue = String(localized: "annulation…")
        if let requestId {
            rpc.request(method: "queries.cancel", params: ["requestId": requestId]) { _ in }
        }
    }

    private func finish(_ message: String?, ok: Bool) {
        if let progressWindow {
            parent?.endSheet(progressWindow)
            self.progressWindow = nil
        }
        let done = onFinish
        onFinish = nil
        done?(message, ok)
    }
}

private extension Optional {
    func unwrap() throws -> Wrapped {
        guard let self else { throw RpcFailure(message: String(localized: "réponse illisible")) }
        return self
    }
}

private final class ExportFlippedView: NSView {
    override var isFlipped: Bool { true }
}
