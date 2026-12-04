import AppKit
import Engine

/// The value part of a rule's line: an editor fit for the value's type (date picker, number that keeps its
/// BSON type, ObjectId, yes/no, tokens for a list), or the value's shell text. ⌥↩ switches between the two;
/// the value's context menu changes its type.
final class RuleValueEditor: NSStackView, NSTextFieldDelegate, NSTokenFieldDelegate {
    /// The rule with its new values or options.
    var onChange: ((FilterRule) -> Void)?
    var onExecute: (() -> Void)?
    /// A control of the editor got the focus: its line is the selected one.
    var onFocus: (() -> Void)?
    private(set) var rule: FilterRule
    private let fieldKind: ValueKind
    private(set) var raw: Bool
    /// One per value the operator takes; nil while what is typed is not a value.
    private var slots: [MongoValue?] = []
    /// A value « Changer le type » could not convert: its text, shown in red, and a value of the type asked for,
    /// which picks the editor. The slot stays nil (the rule incomplete) until a value is typed.
    private var pending: [Int: (text: String, like: MongoValue)] = [:]

    init(rule: FilterRule, fieldKind: ValueKind, raw: Bool) {
        self.rule = rule
        self.fieldKind = fieldKind
        self.raw = raw
        super.init(frame: .zero)
        orientation = .horizontal
        spacing = 4
        alignment = .centerY
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.defaultLow, for: .horizontal)
        build()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    // MARK: Building

    private func build() {
        arrangedSubviews.forEach { $0.removeFromSuperview() }
        slots = []
        let op = rule.op
        switch op.arity {
        case 0:
            return
        case nil:
            slots = rule.values.map { $0 }
            addArrangedSubview(raw ? rawField(.array(rule.values), slot: -1) : tokenField())
        default:
            let count = op.arity ?? 1
            slots = (0 ..< count).map { rule.values.indices.contains($0) ? rule.values[$0] : nil }
            for index in 0 ..< count {
                if index > 0 { addArrangedSubview(smallLabel(String(localized: "et"))) }
                addArrangedSubview(editor(slot: index))
            }
            if op == .between {
                let inclusive = NSButton(checkboxWithTitle: String(localized: "bornes incluses"), target: self, action: #selector(inclusiveChanged(_:)))
                inclusive.controlSize = .small
                inclusive.font = .systemFont(ofSize: 12.5)
                inclusive.state = rule.inclusive ? .on : .off
                addArrangedSubview(inclusive)
            }
            if op.isText {
                let caseButton = NSButton(title: "Aa", target: self, action: #selector(caseChanged(_:)))
                caseButton.setButtonType(.pushOnPushOff)
                caseButton.bezelStyle = .accessoryBarAction
                caseButton.font = .systemFont(ofSize: 12.5, weight: .medium)
                // « Aa » lit: the case counts, as in Find panels.
                caseButton.state = rule.caseInsensitive ? .off : .on
                caseButton.toolTip = String(localized: "Respecter la casse")
                caseButton.setAccessibilityLabel(String(localized: "Respecter la casse"))
                addArrangedSubview(caseButton)
            }
        }
        let menu = typeMenu()
        self.menu = menu
        arrangedSubviews.forEach { $0.menu = menu }
    }

    /// The editor of one value: the kind of the value already there, else the field's.
    private func editor(slot: Int) -> NSView {
        let value = slots[slot]
        if raw { return rawField(value, slot: slot) }
        if rule.op == .type { return typePopup(value, slot: slot) }
        if rule.op.isText { return textField(value, slot: slot) }
        let shape = value ?? pending[slot]?.like
        let kind = shape.map(ValueKind.init(value:)) ?? fieldKind
        switch (kind, shape) {
        case (.number, _): return numberField(value, slot: slot)
        // A date picker always shows a date: an unreadable one stays as text, in red.
        case (.date, _): return pending[slot] != nil ? rawField(value, slot: slot) : datePicker(value, slot: slot)
        case (.objectId, _): return objectIdField(value, slot: slot)
        case (.bool, _): return boolControl(value, slot: slot)
        case (_, nil), (_, .string?): return textField(value, slot: slot)
        default: return rawField(value, slot: slot)
        }
    }

    /// The text a slot shows when it has no value: what « Changer le type » could not convert.
    private func pendingText(_ slot: Int) -> String {
        pending[slot]?.text ?? ""
    }

    /// The first control to type in, for a rule that cannot run yet.
    func focusValue() {
        func first<T: NSView>(_ type: T.Type, in view: NSView) -> NSView? {
            for subview in view.subviews where !subview.isHidden {
                if subview is T, (subview as? NSControl)?.isEnabled != false { return subview }
                if let found = first(type, in: subview) { return found }
            }
            return nil
        }
        guard let target = first(NSTextField.self, in: self) ?? first(NSControl.self, in: self) else { return }
        window?.makeFirstResponder(target)
    }

    private func smallLabel(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 12.5)
        label.textColor = .secondaryLabelColor
        return label
    }

    private func field(_ text: String, slot: Int, role: FieldRole, width: CGFloat = 150, placeholder: String? = nil) -> ValueTextField {
        let field = ValueTextField()
        field.stringValue = text
        field.placeholderString = placeholder
        field.font = role == .raw ? .monospacedSystemFont(ofSize: 12.5, weight: .regular) : .systemFont(ofSize: 13)
        field.controlSize = .small
        field.delegate = self
        field.slot = slot
        field.role = role
        field.translatesAutoresizingMaskIntoConstraints = false
        field.widthAnchor.constraint(greaterThanOrEqualToConstant: width).isActive = true
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        if text.isEmpty, !pendingText(slot).isEmpty {
            field.stringValue = pendingText(slot)
            field.textColor = .systemRed
        }
        switch role {
        case .text: field.setAccessibilityLabel(String(localized: "Valeur"))
        case .number: field.setAccessibilityLabel(String(localized: "Valeur numérique"))
        case .objectId: field.setAccessibilityLabel(String(localized: "Valeur ObjectId"))
        case .raw: field.setAccessibilityLabel(String(localized: "Valeur en syntaxe shell"))
        }
        return field
    }

    private func textField(_ value: MongoValue?, slot: Int) -> NSView {
        var text = ""
        if case .string(let string)? = value { text = string }
        return field(text, slot: slot, role: .text, placeholder: String(localized: "texte"))
    }

    private func numberField(_ value: MongoValue?, slot: Int) -> NSView {
        let field = field(value.map(Self.numberText) ?? "", slot: slot, role: .number, width: 90, placeholder: "0")
        field.original = value ?? pending[slot]?.like
        let tag = smallLabel((value ?? pending[slot]?.like).map(Self.numberKindName) ?? "")
        tag.font = .monospacedSystemFont(ofSize: 11.5, weight: .regular)
        field.kindLabel = tag
        let stack = NSStackView(views: [field, tag])
        stack.spacing = 3
        return stack
    }

    private func objectIdField(_ value: MongoValue?, slot: Int) -> NSView {
        var text = ""
        if case .objectId(let hex)? = value { text = hex }
        let field = field(text, slot: slot, role: .objectId, width: 190, placeholder: String(localized: "24 caractères hexadécimaux"))
        field.font = .monospacedSystemFont(ofSize: 12.5, weight: .regular)
        return field
    }

    private func rawField(_ value: MongoValue?, slot: Int) -> NSView {
        let text = value.map { MongoQueryText.format($0, style: .shellCompact) } ?? ""
        let field = field(text, slot: slot, role: .raw, width: 150, placeholder: "ISODate(\"…\")")
        field.toolTip = String(localized: "Valeur en syntaxe shell (⌥↩ : éditeur typé)")
        return field
    }

    private func tokenField() -> NSView {
        let tokens = NSTokenField()
        tokens.controlSize = .small
        tokens.font = .systemFont(ofSize: 13)
        tokens.delegate = self
        tokens.tokenizingCharacterSet = CharacterSet(charactersIn: ",\n")
        // Each token holds its value: editing one does not read the others again from their text.
        tokens.objectValue = rule.values.map(TokenValue.init)
        tokens.setAccessibilityLabel(String(localized: "Valeurs"))
        tokens.placeholderString = String(localized: "valeurs, séparées par des virgules")
        tokens.translatesAutoresizingMaskIntoConstraints = false
        tokens.widthAnchor.constraint(greaterThanOrEqualToConstant: 200).isActive = true
        tokens.setContentHuggingPriority(.defaultLow, for: .horizontal)
        return tokens
    }

    private func boolControl(_ value: MongoValue?, slot: Int) -> NSView {
        let control = NSSegmentedControl(
            labels: [String(localized: "vrai"), String(localized: "faux")], trackingMode: .selectOne, target: self, action: #selector(boolChanged(_:))
        )
        control.controlSize = .small
        control.tag = slot
        control.setAccessibilityLabel(String(localized: "Valeur booléenne"))
        if case .bool(let flag)? = value { control.selectedSegment = flag ? 0 : 1 }
        return control
    }

    private func typePopup(_ value: MongoValue?, slot: Int) -> NSView {
        let popup = NSPopUpButton()
        popup.controlSize = .small
        popup.font = .systemFont(ofSize: 13)
        popup.tag = slot
        popup.addItems(withTitles: Self.bsonTypes)
        popup.setAccessibilityLabel(String(localized: "Type BSON"))
        // A type written otherwise (`2`, `"javascript"`) is shown as it is, never replaced.
        switch value {
        case .string(let name)?:
            if !Self.bsonTypes.contains(name) { popup.addItem(withTitle: name) }
            popup.selectItem(withTitle: name)
        case .int(let number)?:
            popup.addItem(withTitle: String(number))
            popup.selectItem(withTitle: String(number))
        default:
            popup.selectItem(at: 0)
            setSlot(slot, .string(Self.bsonTypes[0]), notify: false)
        }
        popup.target = self
        popup.action = #selector(typeChosen(_:))
        return popup
    }

    private static let bsonTypes = [
        "string", "number", "int", "long", "double", "decimal", "bool", "date", "objectId", "array", "object", "null", "regex", "binData", "timestamp",
    ]

    private func datePicker(_ value: MongoValue?, slot: Int) -> NSView {
        let picker = ValueDatePicker()
        picker.datePickerStyle = .textFieldAndStepper
        picker.datePickerElements = [.yearMonthDay, .hourMinuteSecond]
        picker.controlSize = .small
        picker.font = .monospacedDigitSystemFont(ofSize: 12.5, weight: .regular)
        picker.timeZone = DateZone.current.timeZone
        picker.locale = Locale.current
        picker.tag = slot
        picker.setAccessibilityLabel(String(localized: "Date"))
        picker.onOptionReturn = { [weak self] in self?.toggleRaw() }
        picker.onReturn = { [weak self] in self?.onExecute?() }
        if case .date(let milliseconds)? = value {
            picker.dateValue = Date(timeIntervalSince1970: Double(milliseconds) / 1000)
        } else {
            picker.dateValue = DateZone.current.startOfDay(Date())
            setSlot(slot, Self.dateValue(picker.dateValue), notify: false)
        }
        picker.target = self
        picker.action = #selector(dateChanged(_:))

        let zone = NSPopUpButton()
        zone.controlSize = .small
        zone.font = .systemFont(ofSize: 12.5)
        zone.addItems(withTitles: [String(localized: "UTC"), String(localized: "heure locale")])
        zone.selectItem(at: DateZone.current == .utc ? 0 : 1)
        zone.toolTip = String(localized: "Fuseau dans lequel la date est lue et écrite")
        zone.setAccessibilityLabel(String(localized: "Fuseau horaire"))
        zone.target = self
        zone.action = #selector(zoneChanged(_:))

        let shortcuts = NSPopUpButton(frame: .zero, pullsDown: true)
        shortcuts.controlSize = .small
        shortcuts.bezelStyle = .accessoryBarAction
        shortcuts.toolTip = String(localized: "Raccourcis de date")
        shortcuts.setAccessibilityLabel(String(localized: "Raccourcis de date"))
        let menu = NSMenu()
        let title = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        title.image = NSImage(systemSymbolName: "calendar", accessibilityDescription: String(localized: "Raccourcis de date"))
        menu.addItem(title)
        for (index, name) in [String(localized: "Maintenant"), String(localized: "Aujourd’hui"), String(localized: "Il y a 7 jours"), String(localized: "Début du mois")].enumerated() {
            let item = NSMenuItem(title: name, action: #selector(dateShortcut(_:)), keyEquivalent: "")
            item.target = self
            item.tag = slot * 10 + index
            menu.addItem(item)
        }
        shortcuts.menu = menu
        let stack = NSStackView(views: [picker, zone, shortcuts])
        stack.spacing = 2
        return stack
    }

    // MARK: Values

    private func setSlot(_ slot: Int, _ value: MongoValue?, notify: Bool = true) {
        guard slots.indices.contains(slot) else { return }
        slots[slot] = value
        if value != nil { pending[slot] = nil }
        // A value missing: the rule is incomplete, left out of the filter until it is typed.
        rule.values = slots.contains { $0 == nil } ? [] : slots.compactMap { $0 }
        if notify { onChange?(rule) }
    }

    private func setValues(_ values: [MongoValue]) {
        slots = values
        rule.values = values
        onChange?(rule)
    }

    func controlTextDidBeginEditing(_ obj: Notification) {
        onFocus?()
    }

    func controlTextDidChange(_ obj: Notification) {
        if let tokens = obj.object as? NSTokenField {
            setValues(((tokens.objectValue as? [Any]) ?? []).compactMap { token -> MongoValue? in
                if let token = token as? TokenValue { return token.value }
                return (token as? String).flatMap(parseToken)
            })
            return
        }
        guard let field = obj.object as? ValueTextField else { return }
        let text = field.stringValue
        var value: MongoValue?
        switch field.role {
        case .text:
            value = .string(text)
        case .number:
            value = Self.number(text, like: field.original)
            field.kindLabel?.stringValue = value.map(Self.numberKindName) ?? ""
        case .objectId:
            value = Self.objectId(text)
        case .raw:
            value = Self.shellValue(text)
            if field.slot == -1 {
                field.textColor = value == nil ? .systemRed : .labelColor
                if case .array(let values)? = value { setValues(values) }
                return
            }
        }
        field.textColor = value == nil && !text.isEmpty ? .systemRed : .labelColor
        setSlot(field.slot, value)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        switch commandSelector {
        case #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)):
            toggleRaw()
            return true
        case #selector(NSResponder.insertNewline(_:)):
            // A token field turns the typed text into a token on Return: let it, then run.
            if control is NSTokenField { return false }
            onExecute?()
            return true
        default:
            return false
        }
    }

    func tokenField(_ tokenField: NSTokenField, displayStringForRepresentedObject representedObject: Any) -> String? {
        if let token = representedObject as? TokenValue { return tokenText(token.value) }
        return representedObject as? String
    }

    /// A token typed (or edited): its value, read once.
    func tokenField(_ tokenField: NSTokenField, representedObjectForEditing editingString: String) -> Any? {
        guard let value = parseToken(editingString) else { return editingString }
        return TokenValue(value)
    }

    /// The text a token is edited as: what reads back as the same value.
    func tokenField(_ tokenField: NSTokenField, editingStringForRepresentedObject representedObject: Any) -> String? {
        guard let token = representedObject as? TokenValue else { return representedObject as? String }
        return editingText(token.value)
    }

    /// ⌥↩: from the typed editor to the shell text of the value, and back, without losing it.
    func toggleRaw() {
        raw.toggle()
        build()
        window?.makeFirstResponder(arrangedSubviews.first { $0 is NSTextField } ?? arrangedSubviews.first)
    }

    @objc private func inclusiveChanged(_ sender: NSButton) {
        rule.inclusive = sender.state == .on
        onChange?(rule)
    }

    @objc private func caseChanged(_ sender: NSButton) {
        rule.caseInsensitive = sender.state == .off
        onChange?(rule)
    }

    @objc private func boolChanged(_ sender: NSSegmentedControl) {
        onFocus?()
        setSlot(sender.tag, .bool(sender.selectedSegment == 0))
    }

    @objc private func typeChosen(_ sender: NSPopUpButton) {
        let title = sender.titleOfSelectedItem ?? "string"
        setSlot(sender.tag, Int(title).map(MongoValue.int) ?? .string(title))
    }

    @objc private func dateChanged(_ sender: NSDatePicker) {
        onFocus?()
        setSlot(sender.tag, Self.dateValue(sender.dateValue))
    }

    @objc private func zoneChanged(_ sender: NSPopUpButton) {
        DateZone.current = sender.indexOfSelectedItem == 0 ? .utc : .local
        build()
    }

    @objc private func dateShortcut(_ sender: NSMenuItem) {
        let slot = sender.tag / 10
        let zone = DateZone.current
        let now = Date()
        let date: Date
        switch sender.tag % 10 {
        case 0: date = now
        case 1: date = zone.startOfDay(now)
        case 2: date = zone.startOfDay(now.addingTimeInterval(-7 * 86_400))
        default: date = zone.startOfMonth(now)
        }
        setSlot(slot, Self.dateValue(date))
        build()
    }

    // MARK: Type menu

    private enum Target: Int, CaseIterable {
        case text, int, long, double, decimal, date, objectId, bool, null

        var title: String {
            switch self {
            case .text: return String(localized: "Texte")
            case .int: return String(localized: "Entier")
            case .long: return String(localized: "Entier long (NumberLong)")
            case .double: return String(localized: "Décimal (double)")
            case .decimal: return String(localized: "Décimal exact (NumberDecimal)")
            case .date: return String(localized: "Date")
            case .objectId: return String(localized: "ObjectId")
            case .bool: return String(localized: "Booléen")
            case .null: return String(localized: "null")
            }
        }

        /// A value of the type, for the editor of a value not converted.
        var sample: MongoValue {
            switch self {
            case .text: return .string("")
            case .int: return .int(0)
            case .long: return .int64(0)
            case .double: return .double(0)
            case .decimal: return .decimal("0")
            case .date: return .date(0)
            case .objectId: return .objectId(String(repeating: "0", count: 24))
            case .bool: return .bool(false)
            case .null: return .null
            }
        }
    }

    private func typeMenu() -> NSMenu {
        let menu = NSMenu()
        let rawItem = NSMenuItem(
            title: raw ? String(localized: "Éditeur typé (⌥↩)") : String(localized: "Texte brut (⌥↩)"), action: #selector(rawChosen(_:)), keyEquivalent: ""
        )
        rawItem.target = self
        menu.addItem(rawItem)
        guard rule.op.arity == 1 || rule.op.arity == 2, !rule.op.isText, rule.op != .type else { return menu }
        menu.addItem(.separator())
        let header = NSMenuItem(title: String(localized: "Changer le type"), action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        for target in Target.allCases {
            let item = NSMenuItem(title: target.title, action: #selector(targetChosen(_:)), keyEquivalent: "")
            item.target = self
            item.tag = target.rawValue
            item.indentationLevel = 1
            menu.addItem(item)
        }
        return menu
    }

    @objc private func rawChosen(_ sender: Any?) {
        toggleRaw()
    }

    @objc private func targetChosen(_ sender: NSMenuItem) {
        guard let target = Target(rawValue: sender.tag) else { return }
        for index in slots.indices {
            let text = slots[index].map(Self.plainText) ?? pendingText(index)
            let converted = Self.convert(slots[index], text: text, to: target)
            slots[index] = converted
            // Unreadable as the new type: no value (the rule waits, in red), never a made-up 0 or false.
            pending[index] = converted == nil ? (text, target.sample) : nil
        }
        raw = false
        rule.values = slots.contains { $0 == nil } ? [] : slots.compactMap { $0 }
        onChange?(rule)
        build()
    }

    /// `value` (or, without one, the `text` shown) as `target`; nil when it does not read as one.
    private static func convert(_ value: MongoValue?, text: String, to target: Target) -> MongoValue? {
        let text = text.trimmingCharacters(in: .whitespaces)
        let number = Double(text).flatMap { $0.isFinite ? $0 : nil }
        switch target {
        case .text: return .string(text)
        case .int: return Int(text).map(MongoValue.int) ?? number.flatMap { Int(exactly: $0.rounded(.towardZero)) }.map(MongoValue.int)
        case .long: return Int64(text).map(MongoValue.int64) ?? number.flatMap { Int64(exactly: $0.rounded(.towardZero)) }.map(MongoValue.int64)
        case .double: return number.map(MongoValue.double)
        case .decimal: return number != nil ? .decimal(text) : nil
        case .date:
            if case .date = value { return value }
            guard !text.isEmpty else { return nil }
            if case .date(let milliseconds) = MongoValue(any: ["$date": text]) { return .date(milliseconds) }
            return nil
        case .objectId: return objectId(text)
        case .bool:
            if case .bool = value { return value }
            switch text.lowercased() {
            case "true", "1", "vrai": return .bool(true)
            case "false", "0", "faux": return .bool(false)
            default: return nil
            }
        case .null: return .null
        }
    }

    // MARK: Text of values

    /// The value as one types it in its editor: a string bare, a number in digits, a date in ISO.
    static func plainText(_ value: MongoValue) -> String {
        switch value {
        case .string(let text): return text
        case .int, .int32, .int64, .double, .decimal: return numberText(value)
        case .objectId(let hex): return hex
        case .date: return isoText(value)
        default: return MongoQueryText.format(value, style: .shellCompact)
        }
    }

    private static func isoText(_ value: MongoValue) -> String {
        let text = MongoQueryText.format(value, style: .shellCompact)
        return text.replacingOccurrences(of: "ISODate(\"", with: "").replacingOccurrences(of: "\")", with: "")
    }

    static func numberText(_ value: MongoValue) -> String {
        switch value {
        case .int(let number): return String(number)
        case .int32(let number): return String(number)
        case .int64(let number): return String(number)
        case .double(let number): return MongoQueryText.format(.double(number), style: .shellCompact)
        case .decimal(let text): return text
        default: return ""
        }
    }

    private static func numberKindName(_ value: MongoValue) -> String {
        switch value {
        case .int32: return "int32"
        case .int64: return "long"
        case .double: return "double"
        case .decimal: return "decimal"
        default: return "int"
        }
    }

    /// The number typed, in the BSON type of the value it replaces when it fits there.
    static func number(_ text: String, like original: MongoValue?) -> MongoValue? {
        let text = text.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return nil }
        if text.contains("("), let value = shellValue(text) { return value }
        switch original {
        case .int32?: if let value = Int32(text) { return .int32(value) }
        case .int64?: if let value = Int64(text) { return .int64(value) }
        case .double?: if let value = Double(text), value.isFinite { return .double(value) }
        case .decimal?: if Double(text) != nil { return .decimal(text) }
        default: break
        }
        if let value = Int(text) { return .int(value) }
        if let value = Double(text), value.isFinite { return .double(value) }
        return nil
    }

    /// 24 hex characters, bare or as `ObjectId("…")` pasted from elsewhere.
    static func objectId(_ text: String) -> MongoValue? {
        var hex = text.trimmingCharacters(in: .whitespaces)
        for prefix in ["ObjectId(\"", "ObjectId('", "{\"$oid\":\"", "{ \"$oid\": \""] where hex.hasPrefix(prefix) {
            hex = String(hex.dropFirst(prefix.count))
            hex = String(hex.prefix { $0.isHexDigit })
        }
        guard hex.count == 24, hex.allSatisfy(\.isHexDigit) else { return nil }
        return .objectId(hex.lowercased())
    }

    /// A value in shell syntax, `ISODate("…")`, `[1, 2]`, `"text"`.
    static func shellValue(_ text: String) -> MongoValue? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let object = try? ShellSyntax.parseOrdered("{ v: \(trimmed) }"), object.count == 1 else { return nil }
        return MongoObject(any: object)["v"]
    }

    private static func dateValue(_ date: Date) -> MongoValue {
        .date(Int64((date.timeIntervalSince1970 * 1000).rounded()))
    }

    /// A token of « est parmi » as a value: text for a text field, else what its shell syntax says. On a text
    /// field, a quoted token is read as shell text (`""` is the empty text).
    private func parseToken(_ token: String) -> MongoValue? {
        let text = token.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return nil }
        if fieldKind == .text, !text.hasPrefix("\""), !text.hasPrefix("'") { return .string(text) }
        if fieldKind == .objectId, let id = Self.objectId(text) { return id }
        return Self.shellValue(text) ?? .string(text)
    }

    /// How a token shows its value: a text bare on a text field (quoted when empty, or elsewhere when it would read
    /// as another type: `"001"` on a number field).
    private func tokenText(_ value: MongoValue) -> String {
        if case .string(let text) = value {
            if text.isEmpty { return "\"\"" }
            if fieldKind == .text || parseToken(text) == value { return text }
            return MongoQueryText.format(value, style: .shellCompact)
        }
        if case .objectId(let hex) = value, fieldKind == .objectId { return hex }
        return MongoQueryText.format(value, style: .shellCompact)
    }

    /// The text of a token being edited: one `parseToken` reads back as the same value.
    private func editingText(_ value: MongoValue) -> String {
        let shown = tokenText(value)
        if parseToken(shown) == value { return shown }
        return MongoQueryText.format(value, style: .shellCompact)
    }
}

/// UTC or local time, for the date editors; remembered.
enum DateZone: Equatable {
    case utc, local

    private static let key = "Lucarne.builderLocalTime"

    static var current: DateZone {
        get { UserDefaults.standard.bool(forKey: key) ? .local : .utc }
        set { UserDefaults.standard.set(newValue == .local, forKey: key) }
    }

    var timeZone: TimeZone { self == .utc ? TimeZone(identifier: "UTC")! : .current }

    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar
    }

    func startOfDay(_ date: Date) -> Date {
        calendar.startOfDay(for: date)
    }

    func startOfMonth(_ date: Date) -> Date {
        calendar.date(from: calendar.dateComponents([.year, .month], from: date)) ?? date
    }
}

private enum FieldRole {
    case text, number, objectId, raw
}

private final class ValueTextField: NSTextField {
    var slot = 0
    var role = FieldRole.text
    /// The value the field opened with: a number typed keeps its BSON type.
    var original: MongoValue?
    var kindLabel: NSTextField?
}

private final class ValueDatePicker: NSDatePicker {
    var onOptionReturn: (() -> Void)?
    var onReturn: (() -> Void)?

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 36 || event.keyCode == 76 {
            event.modifierFlags.contains(.option) ? onOptionReturn?() : onReturn?()
            return
        }
        super.keyDown(with: event)
    }
}

/// A token of a list editor: the value it stands for, kept as is while other tokens are edited.
private final class TokenValue: NSObject {
    let value: MongoValue

    init(_ value: MongoValue) {
        self.value = value
    }
}
