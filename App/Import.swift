import AppKit
import UniformTypeIdentifiers

/// Where an import writes: a collection, or a database (the collection is then named after the file).
struct ImportTarget {
    var favorite: Favorite
    var database: String
    var collection: String?
}

/// Reads a JSON, JSON Lines, CSV or BSON file and inserts its documents, in batches of 500, with progress and Cancel.
/// The reverse of the export: a JSON Lines export of Lucarne comes back as it was.
final class ImportController: NSObject {
    enum Format: Int, CaseIterable {
        case jsonArray, jsonLines, csv, bson

        var title: String {
            switch self {
            case .jsonArray: return String(localized: "JSON (un tableau de documents)")
            case .jsonLines: return String(localized: "JSON Lines (un document par ligne)")
            case .csv: return "CSV"
            case .bson: return String(localized: "BSON (mongodump)")
            }
        }
    }

    /// The type a CSV column becomes.
    enum ColumnType: Int, CaseIterable {
        case auto, text, number, boolean, date, objectId, skip

        var title: String {
            switch self {
            case .auto: return String(localized: "Auto")
            case .text: return String(localized: "Texte")
            case .number: return String(localized: "Nombre")
            case .boolean: return String(localized: "Booléen")
            case .date: return String(localized: "Date")
            case .objectId: return "ObjectId"
            case .skip: return String(localized: "Ignorer")
            }
        }
    }

    private let rpc: AppEngine
    private let target: ImportTarget
    private weak var parent: NSWindow?
    private var onFinish: ((String?, Bool) -> Void)?
    /// After an import: the connection, database and collection written to.
    var onImported: ((String, String, String) -> Void)?

    private var url: URL?
    private var data = Data()
    private var sheet: NSWindow?
    private let formatPopup = NSPopUpButton()
    private let collectionField = NSTextField()
    private let existingPopup = NSPopUpButton()
    private let separatorPopup = NSPopUpButton()
    private let headerBox = NSButton(checkboxWithTitle: String(localized: "La première ligne donne les noms des champs"), target: nil, action: nil)
    private let csvOptions = NSStackView()
    private let preview = NSStackView()
    private let summary = NSTextField(labelWithString: "")
    private let importButton = NSButton(title: String(localized: "Importer"), target: nil, action: nil)
    private var productionField: NSTextField?
    private var productionGate: BulkProductionGate?
    private var csvRows: [[String]] = []
    private var typePopups: [NSPopUpButton] = []

    private var progressWindow: NSWindow?
    private let progressBar = NSProgressIndicator()
    private let progressLabel = NSTextField(labelWithString: "")
    private var cancelled = false

    init(rpc: AppEngine, target: ImportTarget, parent: NSWindow) {
        self.rpc = rpc
        self.target = target
        self.parent = parent
    }

    func start(done: @escaping (String?, Bool) -> Void) {
        onFinish = done
        guard let parent else { return finish(nil, ok: true) }
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.allowedContentTypes = ["json", "jsonl", "ndjson", "csv", "tsv", "txt", "bson"].compactMap { UTType(filenameExtension: $0) }
        panel.allowsOtherFileTypes = true
        panel.message = String(localized: "Choisissez un fichier JSON, JSON Lines, CSV ou BSON.")
        panel.prompt = String(localized: "Choisir")
        panel.beginSheetModal(for: parent) { [weak self] response in
            guard let self else { return }
            guard response == .OK, let url = panel.url else { return self.finish(nil, ok: true) }
            do {
                self.data = try Data(contentsOf: url, options: .mappedIfSafe)
            } catch {
                return self.finish(String(localized: "import : fichier illisible (\(error.localizedDescription))"), ok: false)
            }
            self.url = url
            DispatchQueue.main.async { self.showSheet() }
        }
    }

    // MARK: - The sheet

    private static func guessFormat(_ url: URL, _ data: Data) -> Format {
        switch url.pathExtension.lowercased() {
        case "bson": return .bson
        case "csv", "tsv", "txt": return .csv
        case "jsonl", "ndjson": return .jsonLines
        default:
            let first = data.prefix(4096).first { !Set<UInt8>([0x20, 0x0A, 0x0D, 0x09, 0xEF, 0xBB, 0xBF]).contains($0) }
            return first == UInt8(ascii: "[") ? .jsonArray : .jsonLines
        }
    }

    private func showSheet() {
        guard let parent, let url else { return }
        let window = ReturnSheetWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled], backing: .buffered, defer: true)
        let title = NSTextField(labelWithString: String(localized: "Importer « \(url.lastPathComponent) »"))
        title.font = .systemFont(ofSize: 15, weight: .semibold)
        title.lineBreakMode = .byTruncatingMiddle
        let place = NSTextField(labelWithString: "\(target.favorite.name) › \(target.database)")
        place.textColor = .secondaryLabelColor

        formatPopup.removeAllItems()
        formatPopup.addItems(withTitles: Format.allCases.map(\.title))
        formatPopup.selectItem(at: Self.guessFormat(url, data).rawValue)
        formatPopup.target = self
        formatPopup.action = #selector(optionsChanged(_:))
        collectionField.stringValue = target.collection ?? url.deletingPathExtension().lastPathComponent
        collectionField.widthAnchor.constraint(equalToConstant: 300).isActive = true
        existingPopup.removeAllItems()
        existingPopup.addItems(withTitles: [String(localized: "Les garder, ne pas importer ceux-là"), String(localized: "Les remplacer (journalisé)")])
        separatorPopup.removeAllItems()
        separatorPopup.addItems(withTitles: [String(localized: "Virgule ( , )"), String(localized: "Point-virgule ( ; )"), String(localized: "Tabulation")])
        separatorPopup.selectItem(at: Self.guessSeparator(data))
        separatorPopup.target = self
        separatorPopup.action = #selector(optionsChanged(_:))
        headerBox.state = .on
        headerBox.target = self
        headerBox.action = #selector(optionsChanged(_:))
        let separatorRow = NSStackView(views: [NSTextField(labelWithString: String(localized: "Séparateur :")), separatorPopup, headerBox])
        separatorRow.spacing = 8
        csvOptions.setViews([separatorRow], in: .top)
        csvOptions.orientation = .vertical
        csvOptions.alignment = .leading

        let grid = NSGridView(views: [
            [NSTextField(labelWithString: String(localized: "Format :")), formatPopup],
            [NSTextField(labelWithString: String(localized: "Collection :")), collectionField],
            [NSTextField(labelWithString: String(localized: "_id déjà présents :")), existingPopup],
        ])
        grid.rowSpacing = 8
        grid.column(at: 0).xPlacement = .trailing
        grid.rowAlignment = .firstBaseline

        preview.orientation = .vertical
        preview.alignment = .leading
        preview.spacing = 4
        let previewDocument = ImportFlippedView()
        previewDocument.addSubview(preview)
        preview.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            preview.topAnchor.constraint(equalTo: previewDocument.topAnchor, constant: 6),
            preview.leadingAnchor.constraint(equalTo: previewDocument.leadingAnchor, constant: 8),
            preview.trailingAnchor.constraint(lessThanOrEqualTo: previewDocument.trailingAnchor, constant: -8),
            previewDocument.bottomAnchor.constraint(equalTo: preview.bottomAnchor, constant: 6),
            previewDocument.widthAnchor.constraint(equalToConstant: 540),
        ])
        let previewScroll = NSScrollView()
        previewScroll.documentView = previewDocument
        previewScroll.hasVerticalScroller = true
        previewScroll.borderType = .bezelBorder
        previewScroll.heightAnchor.constraint(equalToConstant: 220).isActive = true
        summary.textColor = .secondaryLabelColor
        summary.font = .systemFont(ofSize: 12)

        var rows: [NSView] = [title, place, grid, csvOptions, previewScroll, summary]
        if target.favorite.production {
            let field = NSTextField()
            field.placeholderString = target.database
            field.setAccessibilityLabel(String(localized: "Nom de la base de données"))
            field.widthAnchor.constraint(equalToConstant: 240).isActive = true
            let prompt = NSTextField(labelWithString: String(localized: "Production : tapez « \(target.database) » pour confirmer."))
            prompt.textColor = .systemRed
            let row = NSStackView(views: [prompt, field])
            row.spacing = 8
            rows.append(row)
            productionField = field
        }
        let cancel = NSButton(title: String(localized: "Annuler"), target: self, action: #selector(cancelSheet(_:)))
        cancel.keyEquivalent = "\u{1b}"
        importButton.target = self
        importButton.action = #selector(confirmSheet(_:))
        importButton.keyEquivalent = "\r"
        // Return imports and Escape cancels from any field (the sheet drops the button's key equivalent).
        window.returnButton = importButton
        window.cancelButton = cancel
        let buttons = NSStackView(views: [NSView(), cancel, importButton])
        rows.append(buttons)

        let stack = NSStackView(views: rows)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 18, right: 20)
        stack.translatesAutoresizingMaskIntoConstraints = false
        for row in [previewScroll, buttons] {
            row.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -40).isActive = true
        }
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
        if let productionField {
            productionGate = BulkProductionGate(expected: target.database, confirmButton: importButton)
            productionField.delegate = productionGate
        }
        sheet = window
        optionsChanged(nil)
        parent.beginSheet(window)
    }

    private var format: Format { Format(rawValue: formatPopup.indexOfSelectedItem) ?? .jsonLines }
    private var separator: Character { [",", ";", "\t"][max(0, separatorPopup.indexOfSelectedItem)] }

    @objc private func optionsChanged(_ sender: Any?) {
        csvOptions.isHidden = format != .csv
        preview.arrangedSubviews.forEach {
            preview.removeArrangedSubview($0)
            $0.removeFromSuperview()
        }
        typePopups = []
        switch format {
        case .csv:
            showCSVPreview()
        case .jsonArray, .jsonLines, .bson:
            showDocumentPreview()
        }
        if let content = sheet?.contentView {
            content.layoutSubtreeIfNeeded()
            sheet?.setContentSize(content.fittingSize)
        }
    }

    private func previewLine(_ text: String, font: NSFont = .monospacedSystemFont(ofSize: 11, weight: .regular)) -> NSTextField {
        let field = NSTextField(labelWithString: text)
        field.font = font
        field.lineBreakMode = .byTruncatingTail
        field.widthAnchor.constraint(lessThanOrEqualToConstant: 520).isActive = true
        return field
    }

    private func showDocumentPreview() {
        let batches = documentChunks(limit: 3)
        switch batches {
        case .success(let chunks):
            for chunk in chunks.prefix(3) {
                let text: String
                switch chunk {
                case .text(let value): text = value.replacingOccurrences(of: "\n", with: " ")
                case .bson(let value): text = String(localized: "document BSON de \(value.count) octets")
                }
                preview.addArrangedSubview(previewLine(text))
            }
            // Counting reads the whole file: off the main thread, the sheet stays responsive.
            summary.stringValue = String(localized: "comptage…")
            summary.textColor = .secondaryLabelColor
            importButton.isEnabled = false
            countInBackground { [weak self] total in
                guard let self else { return }
                self.summary.stringValue = String(localized: "\(grouped(total)) documents environ")
                self.importButton.isEnabled = total > 0 && self.productionConfirmed
            }
        case .failure(let error):
            summary.stringValue = error.message
            summary.textColor = .systemRed
            importButton.isEnabled = false
        }
    }

    private func showCSVPreview() {
        csvRows = Self.parseCSV(String(decoding: data, as: UTF8.self), separator: separator, limit: 200)
        guard let first = csvRows.first else {
            summary.stringValue = String(localized: "fichier vide")
            importButton.isEnabled = false
            return
        }
        let headers = headerBox.state == .on ? first : first.indices.map { "champ\($0 + 1)" }
        let samples = headerBox.state == .on ? Array(csvRows.dropFirst()) : csvRows
        for (index, header) in headers.enumerated() {
            let values = samples.compactMap { index < $0.count ? $0[index] : nil }
            let popup = NSPopUpButton()
            popup.addItems(withTitles: ColumnType.allCases.map(\.title))
            popup.selectItem(at: Self.guessType(header: header, values: values).rawValue)
            popup.controlSize = .small
            popup.font = .systemFont(ofSize: 11)
            typePopups.append(popup)
            let name = previewLine(header, font: .systemFont(ofSize: 12, weight: .semibold))
            name.widthAnchor.constraint(equalToConstant: 150).isActive = true
            let examples = previewLine(values.filter { !$0.isEmpty }.prefix(3).joined(separator: " · "))
            let row = NSStackView(views: [name, popup, examples])
            row.spacing = 8
            preview.addArrangedSubview(row)
        }
        summary.stringValue = String(localized: "\(headers.count) colonnes · comptage…")
        summary.textColor = .secondaryLabelColor
        importButton.isEnabled = productionConfirmed
        let header = headerBox.state == .on
        countInBackground { [weak self] count in
            guard let self else { return }
            let lines = count - (header ? 1 : 0)
            self.summary.stringValue = String(localized: "\(headers.count) colonnes · \(grouped(max(0, lines))) lignes environ · types devinés sur les 200 premières")
        }
    }

    private var productionConfirmed: Bool {
        productionField == nil || productionField?.stringValue == target.database
    }

    /// Each change of format starts a new count; the answer of an older one is dropped.
    private var countToken = 0

    private func countInBackground(_ done: @escaping (Int) -> Void) {
        countToken += 1
        let token = countToken
        let data = self.data
        let format = self.format
        DispatchQueue.global(qos: .userInitiated).async {
            let total = Self.estimatedCount(data, format: format)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.countToken == token, self.sheet != nil else { return }
                done(total)
            }
        }
    }

    @objc private func cancelSheet(_ sender: Any?) {
        closeSheet()
        finish(nil, ok: true)
    }

    @objc private func confirmSheet(_ sender: Any?) {
        if let productionField, productionField.stringValue != target.database { return }
        let collection = collectionField.stringValue.trimmingCharacters(in: .whitespaces)
        guard !collection.isEmpty else {
            summary.stringValue = String(localized: "Indiquez la collection cible.")
            summary.textColor = .systemRed
            return
        }
        let types = typePopups.map { ColumnType(rawValue: $0.indexOfSelectedItem) ?? .auto }
        let plan = Plan(
            format: format, collection: collection, replace: existingPopup.indexOfSelectedItem == 1,
            separator: separator, header: headerBox.state == .on, types: types
        )
        closeSheet()
        DispatchQueue.main.async { self.run(plan) }
    }

    private func closeSheet() {
        if let sheet { parent?.endSheet(sheet) }
        sheet = nil
        productionGate = nil
    }

    // MARK: - Reading the file

    private struct ImportError: Error {
        let message: String
    }

    private enum Chunk {
        case text(String)
        case bson(Data)
    }

    private struct Plan {
        var format: Format
        var collection: String
        var replace: Bool
        var separator: Character
        var header: Bool
        var types: [ColumnType]
    }

    private static func estimatedCount(_ data: Data, format: Format) -> Int {
        switch format {
        case .jsonLines, .csv: return countLines(data)
        case .jsonArray, .bson: return (try? documentChunks(data, format: format, limit: nil).get().count) ?? 0
        }
    }

    /// The documents of a JSON, JSON Lines or BSON file, each as its own text or bytes, `limit` at most.
    private func documentChunks(limit: Int?) -> Result<[Chunk], ImportError> {
        Self.documentChunks(data, format: format, limit: limit)
    }

    /// `stop` is asked now and then: true ends the reading early (an import cancelled while it prepares).
    private static func documentChunks(
        _ data: Data, format: Format, limit: Int?, stop: (() -> Bool)? = nil
    ) -> Result<[Chunk], ImportError> {
        switch format {
        case .bson:
            var chunks: [Chunk] = []
            var offset = 0
            while offset + 4 <= data.count {
                if chunks.count % 1000 == 999, stop?() == true { break }
                let length = data[data.startIndex + offset ..< data.startIndex + offset + 4].enumerated()
                    .reduce(0) { $0 | Int($1.element) << (8 * $1.offset) }
                guard length >= 5, offset + length <= data.count else {
                    return .failure(ImportError(message: String(localized: "BSON illisible à l’octet \(offset)")))
                }
                chunks.append(.bson(data.subdata(in: data.startIndex + offset ..< data.startIndex + offset + length)))
                offset += length
                if let limit, chunks.count >= limit { break }
            }
            return .success(chunks)
        case .jsonLines:
            var chunks: [Chunk] = []
            for line in String(decoding: data, as: UTF8.self).split(whereSeparator: { $0 == "\n" || $0 == "\r\n" || $0 == "\r" }) {
                if chunks.count % 1000 == 999, stop?() == true { break }
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                guard !trimmed.isEmpty else { continue }
                chunks.append(.text(trimmed))
                if let limit, chunks.count >= limit { break }
            }
            return .success(chunks)
        case .jsonArray:
            return arrayElements(String(decoding: data, as: UTF8.self), limit: limit, stop: stop).map { $0.map(Chunk.text) }
        case .csv:
            return .success([])
        }
    }

    /// The top-level elements of a JSON array, as text, found by depth without parsing them.
    private static func arrayElements(_ text: String, limit: Int?, stop: (() -> Bool)? = nil) -> Result<[String], ImportError> {
        var elements: [String] = []
        var depth = 0
        var inString = false
        var escaped = false
        var start: String.Index?
        var index = text.startIndex
        while index < text.endIndex {
            let character = text[index]
            if inString {
                if escaped { escaped = false } else if character == "\\" { escaped = true } else if character == "\"" { inString = false }
            } else {
                switch character {
                case "\"":
                    inString = true
                case "{", "[":
                    depth += 1
                    if depth == 2 { start = start ?? index }
                case "}", "]":
                    depth -= 1
                    if depth == 1, let begin = start {
                        elements.append(String(text[begin ... index]))
                        start = nil
                        if let limit, elements.count >= limit { return .success(elements) }
                        if elements.count % 1000 == 0, stop?() == true { return .success(elements) }
                    }
                default:
                    break
                }
            }
            index = text.index(after: index)
        }
        guard depth == 0 else { return .failure(ImportError(message: String(localized: "JSON incomplet : un crochet ou une accolade n’est pas fermé"))) }
        return .success(elements)
    }

    private static func countLines(_ data: Data) -> Int {
        var count = data.reduce(0) { $1 == 0x0A ? $0 + 1 : $0 }
        if let final = data.last, final != 0x0A { count += 1 }
        return count
    }

    private static func guessSeparator(_ data: Data) -> Int {
        let line = String(decoding: data.prefix(4096), as: UTF8.self).split(whereSeparator: \.isNewline).first ?? ""
        let counts = [line.filter { $0 == "," }.count, line.filter { $0 == ";" }.count, line.filter { $0 == "\t" }.count]
        return counts.firstIndex(of: counts.max() ?? 0) ?? 0
    }

    /// RFC 4180 CSV: quoted fields, doubled quotes, separators and line breaks inside quotes.
    static func parseCSV(_ text: String, separator: Character, limit: Int?, stop: (() -> Bool)? = nil) -> [[String]] {
        var rows: [[String]] = []
        var row: [String] = []
        var field = ""
        var quoted = false
        var iterator = text.makeIterator()
        var pending: Character?
        func next() -> Character? {
            if let character = pending {
                pending = nil
                return character
            }
            return iterator.next()
        }
        while let character = next() {
            if quoted {
                if character == "\"" {
                    if let following = next() {
                        if following == "\"" { field.append("\"") } else {
                            quoted = false
                            pending = following
                        }
                    } else {
                        quoted = false
                    }
                } else {
                    field.append(character)
                }
                continue
            }
            switch character {
            case "\"" where field.isEmpty:
                quoted = true
            case separator:
                row.append(field)
                field = ""
            case "\n", "\r\n", "\r":
                row.append(field)
                field = ""
                if !(row.count == 1 && row[0].isEmpty) { rows.append(row) }
                row = []
                if let limit, rows.count >= limit { return rows }
                if rows.count % 1000 == 0, stop?() == true { return rows }
            default:
                field.append(character)
            }
        }
        if !field.isEmpty || !row.isEmpty {
            row.append(field)
            rows.append(row)
        }
        return rows
    }

    private static let integerPattern = try! NSRegularExpression(pattern: "^-?(0|[1-9][0-9]{0,17})$")
    private static let decimalPattern = try! NSRegularExpression(pattern: "^-?(0|[1-9][0-9]*)[.,][0-9]+$")
    private static let datePattern = try! NSRegularExpression(pattern: "^[0-9]{4}-[0-9]{2}-[0-9]{2}([T ][0-9]{2}:[0-9]{2}(:[0-9]{2}(\\.[0-9]+)?)?(Z|[+-][0-9]{2}:?[0-9]{2})?)?$")
    private static let objectIdPattern = try! NSRegularExpression(pattern: "^[0-9a-fA-F]{24}$")

    private static func matches(_ pattern: NSRegularExpression, _ text: String) -> Bool {
        pattern.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    private static func guessType(header: String, values: [String]) -> ColumnType {
        let filled = values.filter { !$0.isEmpty }
        guard !filled.isEmpty else { return .auto }
        if filled.allSatisfy({ ["true", "false"].contains($0.lowercased()) }) { return .boolean }
        if filled.allSatisfy({ matches(integerPattern, $0) || matches(decimalPattern, $0) }) { return .number }
        if filled.allSatisfy({ matches(datePattern, $0) }) { return .date }
        if header == "_id" || header.hasSuffix("Id") || header.hasSuffix("_id"), filled.allSatisfy({ matches(objectIdPattern, $0) }) {
            return .objectId
        }
        return .text
    }

    /// One CSV value as Extended JSON text, nil to leave the field out.
    private static func jsonValue(_ raw: String, _ type: ColumnType) -> String? {
        switch type {
        case .skip:
            return nil
        case .text:
            return compactJSON(raw)
        case .auto:
            if raw.isEmpty { return nil }
            if ["true", "false"].contains(raw.lowercased()) { return raw.lowercased() }
            if matches(integerPattern, raw) || matches(decimalPattern, raw) { return raw.replacingOccurrences(of: ",", with: ".") }
            if matches(datePattern, raw), let date = dateJSON(raw) { return date }
            return compactJSON(raw)
        case .number:
            if raw.isEmpty { return nil }
            let normalized = raw.replacingOccurrences(of: ",", with: ".").replacingOccurrences(of: " ", with: "")
            if matches(integerPattern, normalized) || Double(normalized) != nil { return normalized }
            return compactJSON(raw)
        case .boolean:
            switch raw.lowercased() {
            case "true", "1", "oui", "yes", "vrai": return "true"
            case "false", "0", "non", "no", "faux": return "false"
            case "": return nil
            default: return compactJSON(raw)
            }
        case .date:
            if raw.isEmpty { return nil }
            return dateJSON(raw) ?? compactJSON(raw)
        case .objectId:
            if raw.isEmpty { return nil }
            return matches(objectIdPattern, raw) ? "{\"$oid\":\"\(raw.lowercased())\"}" : compactJSON(raw)
        }
    }

    private static func dateJSON(_ raw: String) -> String? {
        let text = raw.replacingOccurrences(of: " ", with: "T")
        let formatters: [ISO8601DateFormatter] = [
            { let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; return f }(),
            { let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime]; return f }(),
        ]
        for formatter in formatters {
            if let date = formatter.date(from: text) { return "{\"$date\":\"\(importDateFormatter.string(from: date))\"}" }
            if let date = formatter.date(from: text + "Z") { return "{\"$date\":\"\(importDateFormatter.string(from: date))\"}" }
        }
        if text.count == 10, let date = formatters[1].date(from: text + "T00:00:00Z") {
            return "{\"$date\":\"\(importDateFormatter.string(from: date))\"}"
        }
        return nil
    }

    /// A CSV row as a document's text, `address.city` nested under `address`, in the columns' order.
    private static func documentText(headers: [String], row: [String], types: [ColumnType]) -> String {
        final class Node {
            var keys: [String] = []
            var leaves: [String: String] = [:]
            var children: [String: Node] = [:]
            func text() -> String {
                "{" + keys.map { key in
                    compactJSON(key) + ":" + (leaves[key] ?? children[key]?.text() ?? "null")
                }.joined(separator: ",") + "}"
            }
        }
        let root = Node()
        for (index, header) in headers.enumerated() {
            let type = index < types.count ? types[index] : .auto
            guard let value = jsonValue(index < row.count ? row[index] : "", type) else { continue }
            let parts = header.split(separator: ".").map(String.init)
            guard !parts.isEmpty else { continue }
            var node = root
            for part in parts.dropLast() {
                if node.children[part] == nil, node.leaves[part] == nil {
                    node.children[part] = Node()
                    node.keys.append(part)
                }
                guard let child = node.children[part] else { break }
                node = child
            }
            let last = parts[parts.count - 1]
            if node.leaves[last] == nil, node.children[last] == nil { node.keys.append(last) }
            node.leaves[last] = value
        }
        return root.text()
    }

    // MARK: - Writing

    private func run(_ plan: Plan) {
        showProgress()
        let started = Date()
        let data = self.data
        progressLabel.stringValue = String(localized: "lecture du fichier…")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            // Cancel is read between batches, and now and then while the file is read: it answers promptly.
            let stop = { [weak self] in self?.cancelled ?? true }
            // Every batch prepared first: text batches of 500 documents, or 500 BSON documents.
            var batches: [[String: Any]] = []
            var failure: String?
            switch plan.format {
            case .csv:
                let rows = Self.parseCSV(String(decoding: data, as: UTF8.self), separator: plan.separator, limit: nil, stop: stop)
                let headers = plan.header ? (rows.first ?? []) : (rows.first ?? []).indices.map { "champ\($0 + 1)" }
                let body = plan.header ? Array(rows.dropFirst()) : rows
                for start in stride(from: 0, to: body.count, by: 500) {
                    if stop() { break }
                    let texts = body[start ..< min(start + 500, body.count)].map { Self.documentText(headers: headers, row: $0, types: plan.types) }
                    batches.append(["text": "[" + texts.joined(separator: ",") + "]", "count": texts.count])
                }
            case .jsonArray, .jsonLines, .bson:
                switch Self.documentChunks(data, format: plan.format, limit: nil, stop: stop) {
                case .success(let chunks):
                    for start in stride(from: 0, to: chunks.count, by: 500) {
                        if stop() { break }
                        let slice = chunks[start ..< min(start + 500, chunks.count)]
                        if plan.format == .bson {
                            let encoded: [String] = slice.compactMap { if case .bson(let bytes) = $0 { return bytes.base64EncodedString() } else { return nil } }
                            batches.append(["bson": encoded, "count": encoded.count])
                        } else {
                            let texts: [String] = slice.compactMap { if case .text(let text) = $0 { return text } else { return nil } }
                            batches.append(["text": "[" + texts.joined(separator: ",") + "]", "count": texts.count])
                        }
                    }
                case .failure(let error):
                    failure = error.message
                }
            }
            DispatchQueue.main.async {
                if self.cancelled { return self.finish(String(localized: "import annulé avant toute écriture"), ok: true) }
                if let failure { return self.finish(String(localized: "import interrompu : \(failure)"), ok: false) }
                self.send(batches, plan: plan, started: started)
            }
        }
    }

    private func send(_ batches: [[String: Any]], plan: Plan, started: Date) {
        let total = batches.reduce(0) { $0 + (($1["count"] as? Int) ?? 0) }
        progressBar.isIndeterminate = false
        progressBar.maxValue = Double(max(total, 1))
        progressBar.doubleValue = 0
        var done = 0, inserted = 0, replaced = 0, skipped = 0
        // Every batch of this import journals into the operation the first one created: one entry to restore.
        var journalOperation: Any?
        func next(_ position: Int) {
            guard !cancelled else {
                onImported?(target.favorite.id, target.database, plan.collection)
                return finish(String(localized: "import annulé après \(grouped(inserted + replaced)) documents écrits"), ok: true)
            }
            guard position < batches.count else {
                onImported?(target.favorite.id, target.database, plan.collection)
                let seconds = String(format: "%.1f", Date().timeIntervalSince(started))
                let written = countText(inserted + replaced, one: String(localized: "document importé"), many: String(localized: "documents importés"))
                var message = String(localized: "\(written) dans \(target.database).\(plan.collection) · \(seconds) s")
                if skipped > 0 { message += String(localized: ", \(grouped(skipped)) déjà présents gardés") }
                if replaced > 0 { message += String(localized: ", \(grouped(replaced)) remplacés") }
                return finish(message, ok: true)
            }
            var params = batches[position]
            let count = params["count"] as? Int ?? 0
            params["count"] = nil
            params["connection"] = target.favorite.id
            params["database"] = target.database
            params["collection"] = plan.collection
            params["mode"] = plan.replace ? "replace" : "skip"
            params["overrideJournalLimit"] = true
            params["journalKind"] = "import"
            if let journalOperation { params["journalOperation"] = journalOperation }
            rpc.request(method: "documents.import", params: params) { [weak self] result in
                DispatchQueue.main.async {
                    guard let self else { return }
                    switch result {
                    case .success(let value):
                        let object = value as? [String: Any]
                        if let operation = object?["journalOperation"] { journalOperation = operation }
                        inserted += intValue(object?["inserted"]) ?? 0
                        replaced += intValue(object?["replaced"]) ?? 0
                        skipped += intValue(object?["skipped"]) ?? 0
                        done += count
                        self.progressBar.doubleValue = Double(done)
                        self.progressLabel.stringValue = String(localized: "\(grouped(done)) / \(grouped(total)) documents")
                        next(position + 1)
                    case .failure(let error):
                        self.onImported?(self.target.favorite.id, self.target.database, plan.collection)
                        let first = done + 1
                        self.finish(
                            String(localized: "import interrompu vers le document \(grouped(first)) : \(error.localizedDescription) (\(grouped(inserted + replaced)) déjà écrits)"),
                            ok: false
                        )
                    }
                }
            }
        }
        next(0)
    }

    // MARK: - Progress

    private func showProgress() {
        guard let parent else { return }
        let window = ReturnSheetWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 110), styleMask: [.titled], backing: .buffered, defer: false)
        let title = NSTextField(labelWithString: String(localized: "Import de \(url?.lastPathComponent ?? "")"))
        title.font = .systemFont(ofSize: 13, weight: .semibold)
        title.lineBreakMode = .byTruncatingMiddle
        progressBar.isIndeterminate = true
        progressBar.style = .bar
        progressBar.startAnimation(nil)
        progressBar.setAccessibilityLabel(String(localized: "Progression de l’import"))
        progressLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        progressLabel.textColor = .secondaryLabelColor
        let cancel = NSButton(title: String(localized: "Annuler"), target: self, action: #selector(cancel(_:)))
        cancel.keyEquivalent = "\u{1b}"
        window.cancelButton = cancel
        let bottom = NSStackView(views: [progressLabel, NSView(), cancel])
        let stack = NSStackView(views: [title, progressBar, bottom])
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
        ])
        progressWindow = window
        parent.beginSheet(window)
    }

    /// Stops before the next batch: the one being written finishes.
    @objc private func cancel(_ sender: Any?) {
        cancelled = true
        progressLabel.stringValue = String(localized: "annulation…")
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

private let importDateFormatter: ISO8601DateFormatter = {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return formatter
}()

private final class ImportFlippedView: NSView {
    override var isFlipped: Bool { true }
}
