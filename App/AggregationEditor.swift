import AppKit
import Engine

/// A pipeline written on several lines, in shell syntax, run against the collection of the main window:
/// the documents go to the usual results table.
final class AggregationEditorController: NSWindowController, NSTextViewDelegate {
    /// Runs the pipeline, as written, in the main window.
    var onRun: ((String) -> Void)?

    private let scroll = NSTextView.scrollableTextView()
    private var textView: NSTextView { scroll.documentView as! NSTextView }
    private let problem = NSTextField(labelWithString: "")
    private let runButton = NSButton(title: String(localized: "Exécuter"), target: nil, action: nil)
    private let stagePopup = NSPopUpButton(frame: .zero, pullsDown: true)
    /// The text as last set from the main window or run: other text is an edit not run yet.
    private var cleanText = ""

    /// Edited since the text was last set or run: the main window keeps it rather than replace it.
    var isDirty: Bool { textView.string != cleanText }

    /// « database.collection », in the window's title.
    var namespaceTitle: String = "" {
        didSet { window?.title = String(localized: "Agrégation · \(namespaceTitle)") }
    }

    static let stages: [(String, String)] = [
        ("$match", String(localized: "{ $match: { champ: \"valeur\" } }")),
        ("$group", String(localized: "{ $group: { _id: \"$champ\", total: { $sum: 1 } } }")),
        ("$sort", "{ $sort: { total: -1 } }"),
        ("$project", String(localized: "{ $project: { _id: 0, champ: 1 } }")),
        ("$limit", "{ $limit: 20 }"),
        ("$skip", "{ $skip: 0 }"),
        ("$unwind", String(localized: "{ $unwind: \"$tableau\" }")),
        ("$lookup", String(localized: "{ $lookup: { from: \"autre\", localField: \"champ\", foreignField: \"_id\", as: \"lies\" } }")),
        ("$count", "{ $count: \"total\" }"),
        ("$addFields", String(localized: "{ $addFields: { nouveau: \"$champ\" } }")),
    ]

    init(namespace: String, pipeline: String) {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 420),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.minSize = NSSize(width: 420, height: 260)
        window.isReleasedWhenClosed = false
        super.init(window: window)
        setNamespace(namespace)

        textView.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.allowsUndo = true
        textView.delegate = self
        textView.setAccessibilityLabel(String(localized: "Pipeline d’agrégation"))
        let trimmed = pipeline.trimmingCharacters(in: .whitespacesAndNewlines)
        textView.string = trimmed.isEmpty ? "[\n  { $match: {} }\n]" : Self.layout(trimmed)
        cleanText = textView.string
        scroll.borderType = .bezelBorder

        problem.font = .systemFont(ofSize: 12)
        problem.lineBreakMode = .byTruncatingTail
        problem.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        problem.setContentHuggingPriority(.defaultLow, for: .horizontal)

        stagePopup.addItem(withTitle: String(localized: "Ajouter une étape"))
        for (name, _) in Self.stages { stagePopup.addItem(withTitle: name) }
        stagePopup.target = self
        stagePopup.action = #selector(addStage(_:))
        stagePopup.setAccessibilityLabel(String(localized: "Ajouter une étape au pipeline"))
        runButton.target = self
        runButton.action = #selector(run(_:))
        runButton.bezelStyle = .rounded
        runButton.keyEquivalent = "\r"
        runButton.keyEquivalentModifierMask = [.command]
        runButton.toolTip = String(localized: "Exécuter le pipeline (⌘↩)")
        let bottom = NSStackView(views: [stagePopup, problem, runButton])
        bottom.orientation = .horizontal

        let content = NSStackView(views: [scroll, bottom])
        content.orientation = .vertical
        content.spacing = 8
        content.edgeInsets = NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        content.translatesAutoresizingMaskIntoConstraints = false
        let contentView = NSView()
        window.contentView = contentView
        contentView.addSubview(content)
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: contentView.topAnchor),
            content.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
            content.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            scroll.widthAnchor.constraint(equalTo: content.widthAnchor, constant: -24),
            bottom.widthAnchor.constraint(equalTo: content.widthAnchor, constant: -24),
        ])
        validate()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setNamespace(_ namespace: String) {
        namespaceTitle = namespace
    }

    /// The pipeline of the main window, in place of the text (⌘Z brings the old one back), marked clean.
    func setPipelineText(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let next = trimmed.isEmpty ? "[\n  { $match: {} }\n]" : Self.layout(trimmed)
        if next != textView.string { replaceText(next) }
        cleanText = textView.string
        window?.isDocumentEdited = false
    }

    /// Through the text system, so that the change is undone by ⌘Z.
    private func replaceText(_ text: String) {
        let whole = NSRange(location: 0, length: (textView.string as NSString).length)
        textView.insertText(text, replacementRange: whole)
        validate()
    }

    func showResult(_ text: String, ok: Bool) {
        problem.stringValue = text
        problem.textColor = ok ? .secondaryLabelColor : .systemRed
    }

    func textDidChange(_ notification: Notification) {
        validate()
        window?.isDocumentEdited = isDirty
    }

    /// Checks the syntax as it is typed; the run button waits for a pipeline that parses.
    @discardableResult
    private func validate() -> Bool {
        switch parsePipeline(textView.string) {
        case .success(let stages):
            showResult(countText(stages.count, one: String(localized: "étape"), many: String(localized: "étapes")), ok: true)
            runButton.isEnabled = true
            return true
        case .failure(let error):
            showResult(error.message, ok: false)
            runButton.isEnabled = false
            return false
        }
    }

    @objc private func run(_ sender: Any?) {
        guard validate() else { return }
        showResult(String(localized: "exécution…"), ok: true)
        cleanText = textView.string
        window?.isDocumentEdited = false
        onRun?(textView.string)
    }

    @objc private func addStage(_ sender: NSPopUpButton) {
        let index = sender.indexOfSelectedItem - 1
        guard Self.stages.indices.contains(index) else { return }
        let stage = Self.stages[index].1
        var text = textView.string.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasSuffix("]") {
            text.removeLast()
            text = text.trimmingCharacters(in: .whitespacesAndNewlines)
            let empty = text == "["
            text += (empty ? "\n  " : ",\n  ") + stage + "\n]"
        } else {
            text = "[\n  \(stage)\n]"
        }
        replaceText(text)
        window?.makeFirstResponder(textView)
    }

    /// One stage per line, for a pipeline that comes from the one-line field of the main window.
    private static func layout(_ text: String) -> String {
        guard !text.contains("\n"), text.hasPrefix("["), text.hasSuffix("]") else { return text }
        var stages: [String] = []
        var depth = 0
        var current = ""
        var quote: Character?
        for char in text.dropFirst().dropLast() {
            if let open = quote {
                if char == open { quote = nil }
            } else if char == "\"" || char == "'" {
                quote = char
            } else if char == "{" || char == "[" {
                depth += 1
            } else if char == "}" || char == "]" {
                depth -= 1
            } else if char == ",", depth == 0 {
                stages.append(current.trimmingCharacters(in: .whitespaces))
                current = ""
                continue
            }
            current.append(char)
        }
        let last = current.trimmingCharacters(in: .whitespaces)
        if !last.isEmpty { stages.append(last) }
        return stages.isEmpty ? "[\n]" : "[\n  " + stages.joined(separator: ",\n  ") + "\n]"
    }
}

struct PipelineSyntaxError: Error {
    let message: String
}

/// A pipeline in strict JSON or in shell syntax: `[{ $match: { _id: ObjectId("…") } }]`.
func parsePipeline(_ text: String) -> Result<[Any], PipelineSyntaxError> {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty { return .success([]) }
    // Shell syntax is a superset of JSON, and keeps the key order a `$sort` or a `$project` depends on.
    do {
        return validStages(try ShellSyntax.parseArray(trimmed))
    } catch ShellSyntax.Error.syntax(let message, let position) {
        let prefix = trimmed.prefix(position)
        let line = prefix.filter(\.isNewline).count + 1
        let column = prefix.count - (prefix.lastIndex(where: \.isNewline).map { prefix.distance(from: prefix.startIndex, to: $0) + 1 } ?? 0) + 1
        return .failure(PipelineSyntaxError(message: String(localized: "\(message) (ligne \(line), colonne \(column))")))
    } catch {
        return .failure(PipelineSyntaxError(message: error.localizedDescription))
    }
}

private func validStages(_ array: [Any]) -> Result<[Any], PipelineSyntaxError> {
    for (index, stage) in array.enumerated() {
        guard let object = stage as? OrderedObject, object.count == 1, let key = object.keys.first, key.hasPrefix("$") else {
            let number = index + 1
            return .failure(PipelineSyntaxError(message: String(localized: "étape \(number) : un objet avec un seul opérateur est attendu, { $match: … }")))
        }
    }
    return .success(array)
}
