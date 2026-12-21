import AppKit
import Engine

private struct QuerySyntaxError: Error {
    let message: String
}

final class MainWindowController: NSWindowController, NSTextFieldDelegate {
    private let colorBar = NSView()
    private let connectionLabel = NSTextField(labelWithString: String(localized: "Aucune connexion"))
    private let closeSessionButton = NSButton(title: String(localized: "Déconnecter"), target: nil, action: nil)
    private let connectionButton = NSButton(title: String(localized: "Connexion…"), target: nil, action: nil)
    /// « ● MCP »: the switch and the indicator of the MCP server.
    private let mcpControl = MCPToolbarControl()
    /// Agents waiting for a connection they asked to open, by connection id.
    private var agentOpenWaiters: [String: (AgentOpenResult) -> Void] = [:]
    /// Questions of agents waiting for the sheet in front to close.
    private var agentQuestions: [() -> Void] = []
    private let reloadButton = NSButton(title: String(localized: "Recharger"), target: nil, action: nil)
    private let reconnectButton = NSButton(title: String(localized: "Reconnecter"), target: nil, action: nil)
    private let cancelButton = NSButton(title: String(localized: "Annuler"), target: nil, action: nil)
    /// Shown for a while after a write: the write history, where it can be undone.
    private let undoHintButton = NSButton(title: String(localized: "Annuler l’écriture…"), target: nil, action: nil)
    private var undoHintTimer: Timer?
    /// The find or aggregation the cancel button and Escape cancel; nil when none runs or it was left behind.
    private var runningRequestId: String?
    private lazy var statusBeforeCancel = status.trailingAnchor.constraint(
        lessThanOrEqualTo: cancelButton.leadingAnchor, constant: -8
    )
    /// The connection the reconnect button reopens, shown after a write whose outcome is unknown.
    private var reconnectId: String?
    private lazy var statusBeforeReconnect = status.trailingAnchor.constraint(
        lessThanOrEqualTo: reconnectButton.leadingAnchor, constant: -8
    )
    private let store = ConnectionStore()
    private var connectionSheet: ConnectionSheetController?
    private let sidebar = SidebarView()
    private let results = ResultsTable()
    private let status = NSTextField(labelWithString: String(localized: "démarrage du moteur…"))
    private var rpc: AppEngine?
    /// Copies of collections pasted in the sidebar, run one after the other under the tree.
    private var transfers: CollectionTransferRunner?
    /// The panel shown while a connection opens, and the connections stopped with its Annuler.
    private var connecting: ConnectingPanel?
    private var cancelledConnects: Set<String> = []

    /// A failed connection's session and tabs, gone.
    private func dropFailedSession(_ id: String) {
        finishAgentOpen(id, .refused)
        MCPController.shared.connectionClosed(id)
        storeFields()
        sessions.removeAll { $0.id == id }
        databasesByConnection[id] = nil
        if activeId == id {
            activeId = sessions.last?.id
            findToken += 1
        }
        dropTabs(of: id)
        reloadSidebar()
    }
    /// Insert, save and delete in the results bar: off on a read-only connection.
    private var writeButtons: [NSButton] = []
    private var sessions: [Favorite] = []
    private var bulkProductionGate: BulkProductionGate?
    private var pasteSheet: PasteSheet?
    private var writeHistory: WriteHistoryController?
    private var indexPanel: IndexPanelController?
    private var schemaPanel: SchemaPanelController?
    private var explainPanel: ExplainPanelController?
    private var aggregationEditor: AggregationEditorController?
    private var exporter: ExportController?
    private let welcome = WelcomeView()
    private var activeId: String?
    private var selection: (database: String, collection: String)?
    /// Each new query, and each change of connection or tab, drops the answer of the one before.
    private var findToken = 0 {
        didSet { hideCancel() }
    }
    /// What a bulk write did, shown by the status in place of the count of the reload that follows it.
    private var statusAfterReload: String?
    private var databasesByConnection: [String: [String]] = [:]
    /// Databases created in Lucarne and still empty: MongoDB only keeps a database once it holds a collection, so
    /// they are listed here until the server lists them, for the session.
    private var pendingDatabases: [String: Set<String>] = [:]
    private var suppressChrome = false
    private let filterField = queryField(String(localized: "Filtre"))
    private let queryBuilder = FilterBuilderView()
    private let firstPageButton = symbolButton("arrow.left.to.line", tip: String(localized: "Première page"))
    private let previousPageButton = symbolButton("arrow.left", tip: String(localized: "Page précédente"))
    private let nextPageButton = symbolButton("arrow.right", tip: String(localized: "Page suivante"))
    private let lastPageButton = symbolButton("arrow.right.to.line", tip: String(localized: "Dernière page"))
    private let pageField = queryField(String(localized: "Page"))
    private let rangeLabel = NSTextField(labelWithString: "")
    private let viewModeControl = NSSegmentedControl(
        labels: [String(localized: "Table"), String(localized: "Arbre"), String(localized: "Carte")], trackingMode: .selectOne, target: nil, action: nil
    )
    private let mapView = GeoMapView()
    private let selectionLabel = NSTextField(labelWithString: "")
    private let countButton = NSButton(title: String(localized: "Compter"), target: nil, action: nil)
    private var page = 1
    private var knownCount: Int?
    /// Where the documents on screen start when scrolling past the end added some: the next page goes on from there.
    private var pageStart: Int?
    private var loadingMore = false
    private var browseToken = 0
    private var pagingEnabled = false
    private let projectionField = queryField(String(localized: "Projection"))
    private let sortField = queryField(String(localized: "Tri"))
    private let limitField = queryField(String(localized: "Limite"))
    private let pipelineField = queryField(String(localized: "Pipeline []"))
    private let historyPopup = NSPopUpButton()
    private let tabBar = TabStrip()
    private let locationBar = LocationBar()
    private let queryLog = QueryLog()
    private let defaultQueries = DefaultQueries()
    private var historyMenuQueries: [SavedQuery] = []
    private let jsonSheet = JsonSheetController()
    private lazy var queryFields = QueryFields(filter: filterField, projection: projectionField, sort: sortField, limit: limitField)
    private let copyQueryControl = QueryCopyControl()
    private var pipelineRow: NSView?
    /// Shows the aggregation pipeline line: hidden until asked for, or while a pipeline is written in it.
    private let pipelineToggle = symbolButton(
        "square.stack.3d.up", title: String(localized: "Pipeline"), tip: String(localized: "Afficher la ligne du pipeline d’agrégation")
    )
    private static let pipelineShownKey = "Lucarne.pipelineShown"
    private var tabs = [ResultTab()]
    private var tabIndex = 0
    private let splitView = NSSplitView()

    init() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 960, height: 640),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = About.name
        window.minSize = NSSize(width: 800, height: 560)
        window.setFrameAutosaveName("MainWindow")
        let contentHeight = window.contentRect(forFrameRect: window.frame).height
        if contentHeight < 560 {
            var frame = window.frame
            frame.origin.y -= 640 - contentHeight
            frame.size.height += 640 - contentHeight
            if frame.size.width < 960 { frame.size.width = 960 }
            window.setFrame(frame, display: false)
            window.center()
        }
        super.init(window: window)
        window.delegate = self
        let toolbar = NSToolbar(identifier: "MainToolbar")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        window.toolbar = toolbar
        window.toolbarStyle = .unified

        colorBar.wantsLayer = true
        colorBar.translatesAutoresizingMaskIntoConstraints = false

        connectionLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        connectionLabel.lineBreakMode = .byTruncatingTail
        connectionLabel.translatesAutoresizingMaskIntoConstraints = false
        connectionLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        closeSessionButton.target = self
        closeSessionButton.action = #selector(closeSession(_:))
        closeSessionButton.bezelStyle = .toolbar
        closeSessionButton.image = NSImage(systemSymbolName: "eject", accessibilityDescription: nil)
        closeSessionButton.imagePosition = .imageLeading
        closeSessionButton.toolTip = String(localized: "Fermer la connexion active")
        closeSessionButton.font = .systemFont(ofSize: 12, weight: .regular)
        closeSessionButton.isEnabled = false
        closeSessionButton.translatesAutoresizingMaskIntoConstraints = false

        connectionButton.target = self
        connectionButton.action = #selector(showConnectionSheet(_:))
        connectionButton.bezelStyle = .toolbar
        connectionButton.image = NSImage(systemSymbolName: "bolt.horizontal.circle", accessibilityDescription: nil)
        connectionButton.imagePosition = .imageLeading
        connectionButton.toolTip = String(localized: "Ouvrir le gestionnaire de connexions")
        connectionButton.font = .systemFont(ofSize: 12, weight: .regular)
        connectionButton.translatesAutoresizingMaskIntoConstraints = false

        let sheet = ConnectionSheetController(store: store)
        sheet.onConnect = { [weak self] favorite, secrets in
            self?.connect(favorite, secrets: secrets)
        }
        sheet.onTest = { [weak self] favorite, secrets, onStep, done in
            self?.testConnection(favorite, secrets: secrets, onStep: onStep, done: done)
        }
        sheet.onDismiss = { [weak self] in
            self?.reloadSidebar()
            self?.offerReconnectForChangedSettings()
        }
        connectionSheet = sheet

        reloadButton.target = self
        reloadButton.action = #selector(reloadPage(_:))
        reloadButton.bezelStyle = .accessoryBarAction
        reloadButton.showsBorderOnlyWhileMouseInside = true
        reloadButton.image = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: String(localized: "Recharger"))
        reloadButton.imagePosition = .imageOnly
        reloadButton.symbolConfiguration = .init(pointSize: 12, weight: .medium)
        reloadButton.toolTip = String(localized: "Recharger (⌘R)")
        reloadButton.setContentHuggingPriority(.required, for: .horizontal)
        reloadButton.isEnabled = false
        reloadButton.translatesAutoresizingMaskIntoConstraints = false

        reconnectButton.target = self
        reconnectButton.action = #selector(reconnectSession(_:))
        reconnectButton.bezelStyle = .rounded
        reconnectButton.controlSize = .small
        reconnectButton.font = .systemFont(ofSize: 11, weight: .regular)
        reconnectButton.toolTip = String(localized: "Rouvrir la connexion sans renvoyer l’écriture")
        reconnectButton.isHidden = true
        reconnectButton.translatesAutoresizingMaskIntoConstraints = false

        undoHintButton.target = self
        undoHintButton.action = #selector(showWriteHistory(_:))
        undoHintButton.bezelStyle = .rounded
        undoHintButton.controlSize = .small
        undoHintButton.font = .systemFont(ofSize: 11, weight: .regular)
        undoHintButton.toolTip = String(localized: "Ouvre l’historique des écritures, d’où l’on restaure les documents d’avant")
        undoHintButton.isHidden = true
        undoHintButton.translatesAutoresizingMaskIntoConstraints = false

        cancelButton.target = self
        cancelButton.action = #selector(cancelRunningQuery(_:))
        cancelButton.bezelStyle = .rounded
        cancelButton.controlSize = .small
        cancelButton.font = .systemFont(ofSize: 11, weight: .regular)
        cancelButton.toolTip = String(localized: "Annuler la requête en cours (Échap)")
        cancelButton.isHidden = true
        cancelButton.translatesAutoresizingMaskIntoConstraints = false

        status.font = .systemFont(ofSize: 12, weight: .regular)
        status.textColor = .secondaryLabelColor
        status.lineBreakMode = .byTruncatingTail
        status.translatesAutoresizingMaskIntoConstraints = false
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        // Return runs the query from any of its fields, the pipeline field runs the aggregation; Escape stops it.
        for field in [filterField, projectionField, sortField, limitField, pipelineField] { field.delegate = self }
        queryBuilder.onChange = { [weak self] text in
            self?.filterField.stringValue = text
            self?.forgetCount()
        }
        // A pasted db.other.find(…): the fields take the query, the status says the other collection was ignored.
        queryFields.currentCollection = { [weak self] in self?.selection?.collection }
        queryFields.onNote = { [weak self] text in self?.showStatus(text, ok: false) }
        queryFields.onSpread = { [weak self] in
            guard let self else { return }
            self.queryBuilder.load(text: self.filterField.stringValue)
            self.forgetCount()
        }
        queryBuilder.attach(queryFields)
        queryBuilder.context = { [weak self] in
            guard let self, let rpc = self.rpc, let id = self.activeId, let selection = self.selection else { return nil }
            let favorite = self.sessions.first { $0.id == id }
            return BuilderContext(
                engine: rpc, connection: id, database: selection.database, collection: selection.collection,
                isProtected: favorite?.readOnly != false || favorite?.production == true, documents: self.results.snapshot()
            )
        }
        queryBuilder.onExecute = { [weak self] in self?.executeQuery(nil) }
        queryBuilder.onEditText = { [weak self] in self?.editQueryText(nil) }
        queryBuilder.onStatus = { [weak self] text, ok in self?.showStatus(text, ok: ok) }
        copyQueryControl.onCopy = { [weak self] format in
            guard let self else { return }
            let result = self.queryFields.copy(format, collection: self.selection?.collection)
            self.showStatus(result.status, ok: result.ok)
        }
        setFilter("{}")
        pageField.font = .systemFont(ofSize: 12, weight: .regular)
        pageField.stringValue = "1"
        pageField.alignment = .center
        pageField.target = self
        pageField.action = #selector(jumpToPage(_:))
        pageField.widthAnchor.constraint(equalToConstant: 52).isActive = true
        configurePager(firstPageButton, #selector(showFirstPage(_:)), String(localized: "Première page"))
        configurePager(previousPageButton, #selector(showPreviousPage(_:)), String(localized: "Page précédente"))
        configurePager(nextPageButton, #selector(showNextPage(_:)), String(localized: "Page suivante"))
        configurePager(lastPageButton, #selector(showLastPage(_:)), String(localized: "Dernière page"))
        rangeLabel.font = .systemFont(ofSize: 12, weight: .regular)
        rangeLabel.textColor = .secondaryLabelColor
        rangeLabel.lineBreakMode = .byTruncatingTail
        rangeLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        selectionLabel.font = .systemFont(ofSize: 12, weight: .regular)
        selectionLabel.textColor = .secondaryLabelColor
        selectionLabel.translatesAutoresizingMaskIntoConstraints = false
        selectionLabel.setContentHuggingPriority(.required, for: .horizontal)
        countButton.target = self
        countButton.action = #selector(countCollection(_:))
        countButton.bezelStyle = .rounded
        countButton.controlSize = .small
        countButton.font = .systemFont(ofSize: 11, weight: .regular)
        countButton.toolTip = String(localized: "Compter les documents")
        countButton.translatesAutoresizingMaskIntoConstraints = false
        countButton.setContentHuggingPriority(.required, for: .horizontal)
        limitField.stringValue = "50"
        limitField.setContentHuggingPriority(.required, for: .horizontal)
        limitField.widthAnchor.constraint(equalToConstant: 70).isActive = true

        let executeButton = toolButton(String(localized: "Exécuter"), #selector(executeQuery(_:)))
        executeButton.image = NSImage(systemSymbolName: "play.fill", accessibilityDescription: nil)
        executeButton.imagePosition = .imageLeading
        executeButton.symbolConfiguration = .init(pointSize: 11, weight: .bold)
        executeButton.bezelColor = .controlAccentColor
        executeButton.contentTintColor = .white
        executeButton.controlSize = .large
        executeButton.font = .systemFont(ofSize: 13, weight: .semibold)
        executeButton.toolTip = String(localized: "Exécuter la requête (⌘↩)")
        executeButton.setContentHuggingPriority(.required, for: .horizontal)
        let aggregateButton = symbolButton(
            "play", title: String(localized: "Agréger"), tip: String(localized: "Lancer le pipeline d’agrégation"),
            target: self, action: #selector(runAggregate(_:))
        )
        let aggregationEditorButton = symbolButton(
            "square.and.pencil", title: String(localized: "Pipeline…"),
            tip: String(localized: "Éditer le pipeline sur plusieurs lignes (⌥⌘A)"), target: self, action: #selector(showAggregationEditor(_:))
        )
        let saveQueryButton = symbolButton(
            "bookmark", title: String(localized: "Enregistrer sous…"), tip: String(localized: "Enregistrer la requête (⇧⌘S)"),
            target: self, action: #selector(saveQueryAs(_:))
        )
        let insertButton = symbolButton("plus.rectangle", title: String(localized: "Insérer…"), tip: String(localized: "Insérer un document (⌘D)"), target: self, action: #selector(insertDocument(_:)))
        let documentButton = symbolButton("curlybraces", title: String(localized: "JSON…"), tip: String(localized: "Éditer le document en JSON (⌘J)"), target: self, action: #selector(editDocument(_:)))
        let saveButton = symbolButton("checkmark.rectangle", title: String(localized: "Enregistrer"), tip: String(localized: "Enregistrer les cellules modifiées (⌘S)"), target: self, action: #selector(saveRow(_:)))
        let deleteButton = symbolButton("trash", title: String(localized: "Supprimer…"), tip: String(localized: "Supprimer les documents sélectionnés (⌫)"), target: self, action: #selector(deleteRow(_:)))
        deleteButton.contentTintColor = .systemRed
        writeButtons = [insertButton, saveButton, deleteButton]
        insertButton.toolTip = String(localized: "Insérer un document… (⌘D)")
        let explainButton = symbolButton("gauge.with.dots.needle.33percent", title: String(localized: "Explain"), tip: String(localized: "Plan d’exécution de la requête"), target: self, action: #selector(explainFind(_:)))
        let indexButton = symbolButton("list.bullet.indent", title: String(localized: "Index"), tip: String(localized: "Index de la collection"), target: self, action: #selector(showIndexes(_:)))
        let exportButton = symbolButton("square.and.arrow.up", title: String(localized: "Exporter…"), tip: String(localized: "Exporter les documents (⇧⌘E)"), target: self, action: #selector(exportDocuments(_:)))
        historyPopup.target = self
        historyPopup.action = #selector(historyChosen(_:))
        historyPopup.font = .systemFont(ofSize: 12, weight: .regular)
        historyPopup.translatesAutoresizingMaskIntoConstraints = false
        // The filter gets the width, not the recent queries menu.
        historyPopup.widthAnchor.constraint(lessThanOrEqualToConstant: 160).isActive = true
        historyPopup.setContentHuggingPriority(.required, for: .horizontal)
        filterField.setContentHuggingPriority(.defaultLow - 1, for: .horizontal)
        reloadHistory()
        tabBar.onSelect = { [weak self] index in
            guard let self, self.proceedDroppingEdits({ [weak self] in self?.selectTab(index) }) else { return }
            self.selectTab(index)
        }
        tabBar.onClose = { [weak self] index in
            guard let self else { return }
            guard index != self.tabIndex || self.proceedDroppingEdits({ [weak self] in self?.closeTab(index) }) else { return }
            self.closeTab(index)
        }
        tabBar.onNew = { [weak self] in
            self?.newResultTab(nil)
        }
        reloadTabs()

        func row(_ views: [NSView], spacing: CGFloat = 6) -> NSStackView {
            let row = NSStackView(views: views)
            row.orientation = .horizontal
            row.alignment = .centerY
            row.spacing = spacing
            row.translatesAutoresizingMaskIntoConstraints = false
            return row
        }
        historyPopup.bezelStyle = .accessoryBarAction
        historyPopup.toolTip = String(localized: "Requêtes récentes et enregistrées")
        historyPopup.setContentHuggingPriority(.required, for: .horizontal)
        // A form like Studio 3T's: one labelled line per part of the query.
        pipelineToggle.target = self
        pipelineToggle.action = #selector(togglePipeline(_:))
        let expandButton = symbolButton(
            "arrow.up.left.and.arrow.down.right", tip: String(localized: "Éditer la requête sur plusieurs lignes (⌥⌘E)"),
            target: self, action: #selector(editQueryText(_:))
        )
        let queryRow = row([formLabel(String(localized: "Filtre")), filterField, expandButton, queryBuilder.toggleButton, executeButton, copyQueryControl, saveQueryButton, historyPopup])
        let optionRow = row([
            formLabel(String(localized: "Projection")), projectionField,
            formLabel(String(localized: "Tri"), width: 30), sortField,
            formLabel(String(localized: "Limite"), width: 50), limitField, pipelineToggle,
        ])
        sortField.widthAnchor.constraint(equalTo: projectionField.widthAnchor).isActive = true
        let pipelineRow = row([formLabel(String(localized: "Pipeline")), pipelineField, aggregateButton, aggregationEditorButton])
        self.pipelineRow = pipelineRow
        // The builder lines up under the filter field, past the labels' column.
        let builderWrap = NSView()
        builderWrap.translatesAutoresizingMaskIntoConstraints = false
        builderWrap.addSubview(queryBuilder)
        let queryStack = NSStackView(views: [queryRow, optionRow, builderWrap, pipelineRow])
        queryStack.orientation = .vertical
        queryStack.alignment = .leading
        queryStack.spacing = 8
        queryStack.detachesHiddenViews = true
        queryStack.translatesAutoresizingMaskIntoConstraints = false
        for view in [queryRow, optionRow, builderWrap, pipelineRow] {
            view.widthAnchor.constraint(equalTo: queryStack.widthAnchor).isActive = true
        }
        let queryPanel = QueryPanel()
        queryPanel.translatesAutoresizingMaskIntoConstraints = false
        queryBuilder.onCollapse = { [weak builderWrap] collapsed in builderWrap?.isHidden = collapsed }
        // The results bar: paging on the left, document actions in the middle, the view on the right.
        let pagerRow = row([
            reloadButton, toolbarDivider(),
            firstPageButton, previousPageButton, pageField, nextPageButton, lastPageButton, rangeLabel,
        ], spacing: 4)
        let actionRow = row([
            insertButton, documentButton, saveButton, deleteButton, toolbarDivider(), explainButton, indexButton, exportButton,
        ], spacing: 2)
        let resultsBar = ToolbarBand()
        resultsBar.translatesAutoresizingMaskIntoConstraints = false
        viewModeControl.controlSize = .small
        viewModeControl.font = .systemFont(ofSize: 11)
        viewModeControl.target = self
        viewModeControl.action = #selector(viewModeChanged(_:))
        viewModeControl.selectedSegment = 0
        viewModeControl.setImage(NSImage(systemSymbolName: "tablecells", accessibilityDescription: nil), forSegment: 0)
        viewModeControl.setImage(NSImage(systemSymbolName: "list.bullet.indent", accessibilityDescription: nil), forSegment: 1)
        viewModeControl.setImageScaling(.scaleProportionallyDown, forSegment: 0)
        viewModeControl.setImageScaling(.scaleProportionallyDown, forSegment: 1)
        viewModeControl.setImage(NSImage(systemSymbolName: "map", accessibilityDescription: nil), forSegment: 2)
        viewModeControl.setImageScaling(.scaleProportionallyDown, forSegment: 2)
        viewModeControl.toolTip = String(localized: "Afficher les documents en table (⌘1), en arbre (⌘2) ou sur une carte (⌘3)")
        mapView.translatesAutoresizingMaskIntoConstraints = false
        mapView.isHidden = true
        // A point chosen on the map is the document the edit and delete buttons act on.
        mapView.onSelectDocument = { [weak self] index in self?.results.selectDocument(at: index) }
        viewModeControl.setAccessibilityLabel(String(localized: "Affichage des documents"))
        viewModeControl.translatesAutoresizingMaskIntoConstraints = false
        viewModeControl.setContentHuggingPriority(.required, for: .horizontal)
        pageField.controlSize = .small

        let right = NSView(frame: NSRect(x: 0, y: 0, width: 720, height: 560))
        results.translatesAutoresizingMaskIntoConstraints = false
        tabBar.translatesAutoresizingMaskIntoConstraints = false
        locationBar.translatesAutoresizingMaskIntoConstraints = false
        right.addSubview(colorBar)
        right.addSubview(tabBar)
        right.addSubview(locationBar)
        right.addSubview(queryPanel)
        right.addSubview(queryStack)
        right.addSubview(resultsBar)
        right.addSubview(pagerRow)
        right.addSubview(actionRow)
        right.addSubview(viewModeControl)
        right.addSubview(results)
        right.addSubview(mapView)
        welcome.translatesAutoresizingMaskIntoConstraints = false
        right.addSubview(welcome)
        NSLayoutConstraint.activate([
            colorBar.topAnchor.constraint(equalTo: right.topAnchor),
            colorBar.leadingAnchor.constraint(equalTo: right.leadingAnchor),
            colorBar.trailingAnchor.constraint(equalTo: right.trailingAnchor),
            colorBar.heightAnchor.constraint(equalToConstant: 3),
            tabBar.topAnchor.constraint(equalTo: colorBar.bottomAnchor),
            tabBar.leadingAnchor.constraint(equalTo: right.leadingAnchor),
            tabBar.trailingAnchor.constraint(equalTo: right.trailingAnchor),
            tabBar.heightAnchor.constraint(equalToConstant: TabStrip.height),
            locationBar.topAnchor.constraint(equalTo: tabBar.bottomAnchor),
            locationBar.leadingAnchor.constraint(equalTo: right.leadingAnchor),
            locationBar.trailingAnchor.constraint(equalTo: right.trailingAnchor),
            locationBar.heightAnchor.constraint(equalToConstant: 30),
            queryPanel.topAnchor.constraint(equalTo: locationBar.bottomAnchor),
            queryPanel.leadingAnchor.constraint(equalTo: right.leadingAnchor),
            queryPanel.trailingAnchor.constraint(equalTo: right.trailingAnchor),
            queryPanel.bottomAnchor.constraint(equalTo: resultsBar.topAnchor),
            queryStack.topAnchor.constraint(equalTo: locationBar.bottomAnchor, constant: 10),
            queryStack.leadingAnchor.constraint(equalTo: right.leadingAnchor, constant: 4),
            queryStack.trailingAnchor.constraint(equalTo: right.trailingAnchor, constant: -12),
            queryBuilder.topAnchor.constraint(equalTo: builderWrap.topAnchor),
            queryBuilder.bottomAnchor.constraint(equalTo: builderWrap.bottomAnchor),
            queryBuilder.leadingAnchor.constraint(equalTo: filterField.leadingAnchor),
            queryBuilder.trailingAnchor.constraint(equalTo: builderWrap.trailingAnchor),
            resultsBar.topAnchor.constraint(equalTo: queryStack.bottomAnchor, constant: 10),
            resultsBar.leadingAnchor.constraint(equalTo: right.leadingAnchor),
            resultsBar.trailingAnchor.constraint(equalTo: right.trailingAnchor),
            resultsBar.heightAnchor.constraint(equalToConstant: 34),
            pagerRow.leadingAnchor.constraint(equalTo: right.leadingAnchor, constant: 8),
            pagerRow.centerYAnchor.constraint(equalTo: resultsBar.centerYAnchor),
            actionRow.leadingAnchor.constraint(greaterThanOrEqualTo: pagerRow.trailingAnchor, constant: 12),
            actionRow.trailingAnchor.constraint(equalTo: viewModeControl.leadingAnchor, constant: -12),
            actionRow.centerYAnchor.constraint(equalTo: resultsBar.centerYAnchor),
            viewModeControl.trailingAnchor.constraint(equalTo: right.trailingAnchor, constant: -10),
            viewModeControl.centerYAnchor.constraint(equalTo: resultsBar.centerYAnchor),
            results.heightAnchor.constraint(greaterThanOrEqualToConstant: 160),
            results.topAnchor.constraint(equalTo: resultsBar.bottomAnchor),
            results.leadingAnchor.constraint(equalTo: right.leadingAnchor),
            results.trailingAnchor.constraint(equalTo: right.trailingAnchor),
            results.bottomAnchor.constraint(equalTo: right.bottomAnchor),
            mapView.topAnchor.constraint(equalTo: resultsBar.bottomAnchor),
            mapView.leadingAnchor.constraint(equalTo: right.leadingAnchor),
            mapView.trailingAnchor.constraint(equalTo: right.trailingAnchor),
            mapView.bottomAnchor.constraint(equalTo: right.bottomAnchor),
            welcome.topAnchor.constraint(equalTo: right.topAnchor),
            welcome.bottomAnchor.constraint(equalTo: right.bottomAnchor),
            welcome.leadingAnchor.constraint(equalTo: right.leadingAnchor),
            welcome.trailingAnchor.constraint(equalTo: right.trailingAnchor),
        ])
        welcome.onOpen = { [weak self] in self?.showConnectionSheet(nil) }
        welcome.onCreate = { [weak self] in
            guard let self, let window = self.window else { return }
            self.connectionSheet?.presentNew(on: window)
        }
        welcome.onConnect = { [weak self] id in
            guard let self, let favorite = self.store.favorites.first(where: { $0.id == id }) else { return }
            let password = favorite.user.isEmpty ? "" : self.store.secret(id, kind: .password) ?? ""
            self.connect(favorite, secrets: ConnectSecrets(password: password, passphrase: ""))
        }
        welcome.onImport = { [weak self] in
            guard let self, let window = self.window else { return }
            self.connectionSheet?.presentImport(on: window)
        }

        splitView.isVertical = true
        splitView.dividerStyle = .thin
        splitView.translatesAutoresizingMaskIntoConstraints = false
        splitView.delegate = self
        sidebar.frame = NSRect(x: 0, y: 0, width: 240, height: 560)
        splitView.addSubview(sidebar)
        splitView.addSubview(right)
        // Above the hugging of the stacks inside (250): at equal priority the divider snapped back after a drag.
        // The sidebar holds a little more, so resizing the window widens the results.
        splitView.setHoldingPriority(NSLayoutConstraint.Priority(270), forSubviewAt: 0)
        splitView.setHoldingPriority(NSLayoutConstraint.Priority(260), forSubviewAt: 1)

        let content = NSView()
        let footer = ToolbarBand()
        footer.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(footer)
        content.addSubview(splitView)
        content.addSubview(selectionLabel)
        content.addSubview(status)
        content.addSubview(countButton)
        content.addSubview(reconnectButton)
        content.addSubview(cancelButton)
        content.addSubview(undoHintButton)
        window.contentView = content

        NSLayoutConstraint.activate([
            splitView.topAnchor.constraint(equalTo: content.topAnchor),
            splitView.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            splitView.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            footer.topAnchor.constraint(equalTo: splitView.bottomAnchor),
            footer.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            footer.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            footer.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            footer.heightAnchor.constraint(equalToConstant: 30),
            status.centerYAnchor.constraint(equalTo: footer.centerYAnchor),
            selectionLabel.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            selectionLabel.centerYAnchor.constraint(equalTo: status.centerYAnchor),
            status.leadingAnchor.constraint(equalTo: selectionLabel.trailingAnchor, constant: 12),
            status.trailingAnchor.constraint(lessThanOrEqualTo: countButton.leadingAnchor, constant: -8),
            countButton.leadingAnchor.constraint(greaterThanOrEqualTo: status.trailingAnchor, constant: 8),
            countButton.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
            countButton.centerYAnchor.constraint(equalTo: status.centerYAnchor),
            reconnectButton.trailingAnchor.constraint(equalTo: countButton.leadingAnchor, constant: -8),
            reconnectButton.centerYAnchor.constraint(equalTo: status.centerYAnchor),
            cancelButton.trailingAnchor.constraint(equalTo: countButton.leadingAnchor, constant: -8),
            cancelButton.centerYAnchor.constraint(equalTo: status.centerYAnchor),
            undoHintButton.trailingAnchor.constraint(equalTo: countButton.leadingAnchor, constant: -8),
            undoHintButton.centerYAnchor.constraint(equalTo: status.centerYAnchor),
        ])

        sidebar.agentLook = { id in
            let controller = MCPController.shared
            return (AgentExposureStore.shared.isExposed(id), controller.isOn && controller.isApproved(id), controller.isReading(id),
                    controller.isOn && controller.isWriting(id))
        }
        NotificationCenter.default.addObserver(forName: .agentExposureChanged, object: nil, queue: .main) { [weak self] _ in
            self?.sidebar.refreshAgentLook()
        }
        sidebar.onSelectConnection = { [weak self] id in
            self?.moveToTab(of: id, browsing: false)
            self?.focus(id)
        }
        sidebar.onOpenConnection = { [weak self] in
            self?.showConnectionSheet(nil)
        }
        sidebar.onNeedDatabases = { [weak self] id in
            self?.ensureDatabases(id)
        }
        sidebar.onOpenDatabase = { [weak self] id, name, done in
            self?.loadCollections(connection: id, database: name, done: done)
        }
        sidebar.onNeedIndexes = { [weak self] id, database, collection, done in
            guard let rpc = self?.rpc else { return done(nil) }
            rpc.request(method: "indexes.list", params: ["connection": id, "database": database, "collection": collection]) { result in
                DispatchQueue.main.async {
                    let value = try? result.get()
                    done(((value as? [String: Any])?["indexes"] as? [Any])?.compactMap { $0 as? [String: Any] })
                }
            }
        }
        sidebar.onSelectCollection = { [weak self] id, database, collection in
            guard let self, self.proceedDroppingEdits({ [weak self] in self?.sidebar.onSelectCollection(id, database, collection) }) else { return }
            self.moveToTab(of: id, browsing: true, title: collection)
            self.focus(id)
            self.browseCollection(database: database, collection: collection)
        }
        sidebar.onOpenCollection = { [weak self] id, database, collection in
            guard let self, self.proceedDroppingEdits({ [weak self] in self?.openCollectionTab(connection: id, database: database, collection: collection) }) else { return }
            self.openCollectionTab(connection: id, database: database, collection: collection)
        }
        sidebar.onAction = { [weak self] action, node in
            self?.sideAction(action, node)
        }
        sidebar.isReadOnly = { [weak self] id in
            self?.sessions.first { $0.id == id }?.readOnly ?? true
        }
        sidebar.onNeedStats = { [weak self] id, database, names in
            self?.loadStats(connection: id, database: database, collections: names)
        }
        sidebar.onCopyCollections = { [weak self] id, database, names in
            CollectionClipboard(connection: id, database: database, collections: names).write()
            self?.showStatus(
                names.count == 1
                    ? String(localized: "collection « \(names[0]) » copiée : ⌘V sur une base pour la coller")
                    : String(localized: "\(names.count) collections copiées : ⌘V sur une base pour les coller"),
                ok: true
            )
        }
        sidebar.onPasteCollections = { [weak self] id, database in
            self?.pasteCollections(into: id, database: database)
        }
        sidebar.canPasteCollections = { CollectionClipboard.available }
        reloadSidebar()
        results.onFilterValue = { [weak self] path, value, op in
            guard let self, self.queryBuilder.addRule(path: path, value: value, op: op) else { return }
            self.executeQuery(nil)
        }
        results.onSortCollection = { [weak self] path, direction in
            guard let self, let selection = self.selection else { return }
            self.sortField.stringValue = compactJSON([path: direction])
            // The builder's sort chips follow the field.
            NotificationCenter.default.post(name: NSControl.textDidChangeNotification, object: self.sortField)
            self.resetPage()
            self.runFind(database: selection.database, collection: selection.collection, record: true)
        }
        results.onLocalSort = { [weak self] column in
            self?.showStatus(
                String(localized: "« \(column) » trié sur les documents affichés seulement (⌥-clic) · un clic sur l’en-tête trie toute la collection"), ok: true
            )
        }
        results.onOpenValue = { [weak self] id, path, value in
            self?.editValue(id: id, path: path, value: value)
        }
        results.onCommit = { [weak self] update in
            self?.write(update)
        }
        results.onReachEnd = { [weak self] in self?.loadMore() }
        results.onCommitSelection = { [weak self] update, ids in
            self?.offerSelectionWrite(update, ids: ids)
        }
        // Edited cells not saved yet: asked before anything drops them; the window shows the unsaved dot meanwhile.
        results.confirmDiscardEdits = { [weak self] answer in
            guard let self, let window = self.window else { return answer(true) }
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = String(localized: "Abandonner les modifications non enregistrées ?")
            alert.informativeText = String(localized: "Des cellules modifiées ne sont pas enregistrées. ⌘S les enregistre ; continuer les abandonne.")
            alert.addButton(withTitle: String(localized: "Abandonner")).keyEquivalent = ""
            alert.addButton(withTitle: String(localized: "Annuler")).keyEquivalent = "\r"
            alert.beginSheetModal(for: window) { answer($0 == .alertFirstButtonReturn) }
        }
        results.onPendingEditsChange = { [weak self] pending in
            self?.window?.isDocumentEdited = pending
        }
        results.onEditError = { [weak self] message in
            self?.showStatus(message, ok: false)
        }
        results.onSelection = { [weak self] count in
            guard let self else { return }
            self.selectionLabel.stringValue = count == 0
                ? ""
                : countText(count, one: String(localized: "document sélectionné"), many: String(localized: "documents sélectionnés"))
        }
        updatePager(shown: 0, paging: false)
        updatePipelineRow()

        content.layoutSubtreeIfNeeded()
        let sidebarWidth = UserDefaults.standard.object(forKey: WorkbenchDefaults.sidebarWidth) as? Double ?? 240
        splitView.setPosition(CGFloat(sidebarWidth), ofDividerAt: 0)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func ready(rpc: AppEngine) {
        self.rpc = rpc
        let transfers = CollectionTransferRunner(rpc: rpc, view: sidebar.operations)
        transfers.onTargetChanged = { [weak self] connection, database in
            guard self?.sessions.contains(where: { $0.id == connection }) == true else { return }
            self?.sidebar.reloadDatabase(connection: connection, database: database)
        }
        transfers.onFinished = { [weak self] operation in
            let message = String(localized: "copie vers \(operation.targetDatabase) @ \(operation.targetName) \(operation.summary)")
            self?.showStatus(message, ok: operation.failed == 0)
        }
        transfers.confirmOverJournalLimit = { [weak self] count, limit, answer in
            guard let self, let window = self.window else { return answer(false) }
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = String(localized: "La copie peut remplacer jusqu’à \(grouped(count)) documents de production")
            alert.informativeText = String(localized: "C’est plus que le plafond du journal (\(grouped(limit))). L’ancienne version de chaque document remplacé sera quand même enregistrée dans le journal, en une seule opération restaurable : cela peut être long et occuper beaucoup d’espace disque.")
            alert.addButton(withTitle: String(localized: "Copier quand même")).keyEquivalent = ""
            alert.addButton(withTitle: String(localized: "Annuler")).keyEquivalent = "\r"
            var host = window
            while let sheet = host.attachedSheet { host = sheet }
            alert.beginSheetModal(for: host) { answer($0 == .alertFirstButtonReturn) }
        }
        self.transfers = transfers
        showStatus(String(localized: "moteur prêt"), ok: true)
    }

    func showStatus(_ text: String, ok: Bool, elapsed: TimeInterval? = nil) {
        let timing = elapsed.map { " · \(max(0, Int($0 * 1000))) ms" } ?? ""
        status.stringValue = "\(connectionLabel.stringValue) · \(text)\(timing)"
        // Long errors are cut at the end of the bar: the whole text on hover.
        status.toolTip = status.stringValue
        status.textColor = ok ? .labelColor : .systemRed
        showReconnect(nil)
    }

    /// After a write that lost its connection, offers to reopen `id`; nil hides the offer.
    private func showReconnect(_ id: String?) {
        reconnectId = id
        reconnectButton.isHidden = id == nil
        statusBeforeReconnect.isActive = id != nil
    }

    private func offerReconnect(after error: Error, on id: String) {
        if case .connectionLost? = error as? SwiftEngineError { showReconnect(id) }
    }

    /// Reopens the session (tunnel then client) without sending the lost write again.
    @objc func reconnectSession(_ sender: Any?) {
        guard let rpc, let id = reconnectId else { return }
        showStatus(String(localized: "reconnexion…"), ok: true)
        rpc.request(method: "connections.reconnect", params: ["connection": id]) { [weak self] result in
            DispatchQueue.main.async {
                guard let self else { return }
                guard self.activeId == id else {
                    let name = self.sessions.first { $0.id == id }?.name ?? id
                    if case .failure(let error) = result {
                        self.showStatus(String(localized: "reconnexion de « \(name) » en échec : \(error.localizedDescription)"), ok: false)
                    } else {
                        self.showStatus(String(localized: "« \(name) » reconnectée"), ok: true)
                    }
                    return
                }
                switch result {
                case .success:
                    self.showStatus(String(localized: "reconnecté"), ok: true)
                case .failure(let error):
                    self.showStatus(error.localizedDescription, ok: false)
                    self.showReconnect(id)
                }
            }
        }
    }

    /// Fichier › Nouvelle connexion… (⌘N): the manager on an empty form.
    @objc func newConnection(_ sender: Any?) {
        guard let window, window.attachedSheet == nil else { return }
        connectionSheet?.presentNew(on: window)
    }

    /// Fichier › Importer… (⌘I): a file into the collection on screen.
    @objc func importIntoCurrent(_ sender: Any?) {
        guard let id = activeId, let selection else { return showStatus(String(localized: "aucune collection"), ok: false) }
        let node = SideNode(kind: .collection, id: selection.collection, name: selection.collection, connectionId: id, database: selection.database)
        sideAction(.importCollection, node)
    }

    @objc func showConnectionSheet(_ sender: Any?) {
        guard let window else { return }
        connectionSheet?.present(on: window)
    }

    @objc func closeSession(_ sender: Any?) {
        guard let id = activeId else { return }
        confirmDisconnect([id]) { [weak self] in self?.disconnect(id) }
    }

    private static let disconnectWithoutAsking = "Lucarne.disconnectWithoutAsking"

    /// Disconnecting closes that connection's tabs with their queries and results: asked first when some hold work.
    private func confirmDisconnect(_ ids: [String], then proceed: @escaping () -> Void) {
        storeFields()
        let used = tabs.filter { tab in
            guard let connection = tab.connectionId, ids.contains(connection) else { return false }
            return tab.collection != nil || !tab.documents.isEmpty
        }.count
        guard used > 0, let window, !UserDefaults.standard.bool(forKey: Self.disconnectWithoutAsking) else { return proceed() }
        let names = ids.compactMap { id in sessions.first { $0.id == id }?.name }
        let alert = NSAlert()
        alert.messageText = names.count == 1
            ? String(localized: "Déconnecter « \(names[0]) » ?")
            : String(localized: "Déconnecter \(names.count) connexions ?")
        alert.informativeText = countText(used, one: String(localized: "onglet sera fermé"), many: String(localized: "onglets seront fermés"))
            + String(localized: ", avec leurs requêtes et leurs résultats.")
        alert.addButton(withTitle: String(localized: "Déconnecter"))
        alert.addButton(withTitle: String(localized: "Annuler"))
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = String(localized: "Ne plus demander")
        alert.beginSheetModal(for: window) { response in
            guard response == .alertFirstButtonReturn else { return }
            if alert.suppressionButton?.state == .on { UserDefaults.standard.set(true, forKey: Self.disconnectWithoutAsking) }
            proceed()
        }
    }

    private func disconnect(_ id: String) {
        guard let rpc else { return }
        let name = sessions.first { $0.id == id }?.name ?? id
        MCPController.shared.connectionClosed(id)
        rpc.request(method: "connections.disconnect", params: ["connection": id]) { [weak self] result in
            DispatchQueue.main.async {
                guard let self else { return }
                self.storeFields()
                self.sessions.removeAll { $0.id == id }
                self.databasesByConnection[id] = nil
                if self.activeId == id {
                    self.activeId = self.sessions.last?.id
                    self.findToken += 1
                }
                self.dropTabs(of: id)
                self.reloadSidebar()
                if case .failure(let error) = result {
                    self.showStatus(error.localizedDescription, ok: false)
                    return
                }
                self.showStatus(String(localized: "« \(name) » déconnectée"), ok: true)
                if let activeId = self.activeId, self.databasesByConnection[activeId] == nil {
                    self.listDatabases(activeId)
                }
            }
        }
    }

    /// Asked only when the key needs it (a key without passphrase connects without any question). Never stored:
    /// asked again at each connection.
    private func askPassphrase(
        for favorite: Favorite, on parent: NSWindow?, action: String, wrong: Bool = false,
        done: @escaping (String?) -> Void
    ) {
        let alert = NSAlert()
        alert.messageText = wrong
            ? String(localized: "Passphrase incorrecte")
            : String(localized: "Passphrase de la clé SSH")
        alert.informativeText = String(localized: "La clé SSH de « \(favorite.name) » est protégée par une passphrase.")
        alert.addButton(withTitle: action)
        alert.addButton(withTitle: String(localized: "Annuler"))
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        field.setAccessibilityLabel(String(localized: "Passphrase de la clé SSH"))
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        guard let parent else {
            done(nil)
            return
        }
        alert.beginSheetModal(for: parent) { response in
            done(response == .alertFirstButtonReturn ? field.stringValue : nil)
        }
    }

    private func chooseIdentity(for favorite: Favorite, on parent: NSWindow?, done: @escaping (Favorite?) -> Void) {
        let panel = NSOpenPanel()
        panel.directoryURL = URL(fileURLWithPath: SSHPaths.directory(), isDirectory: true)
        panel.showsHiddenFiles = true
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.message = String(localized: "\(favorite.name) : choisir la clé SSH à utiliser")
        panel.prompt = String(localized: "Choisir")
        guard let parent else {
            done(nil)
            return
        }
        panel.beginSheetModal(for: parent) { [weak self] response in
            guard response == .OK, let url = panel.url else {
                done(nil)
                return
            }
            var chosen = favorite
            chosen.ssh?.identityFile = url.path
            chosen.ssh?.identityBookmark = SSHIdentityAccess.bookmark(for: url)
            self?.saveIdentity(favorite.id, file: url.path, bookmark: chosen.ssh?.identityBookmark)
            done(chosen)
        }
    }

    private func saveIdentity(_ id: String, file: String, bookmark: Data?) {
        guard var stored = store.favorites.first(where: { $0.id == id }), stored.ssh != nil else { return }
        stored.ssh?.identityFile = file
        stored.ssh?.identityBookmark = bookmark
        try? store.upsert(stored, makeLast: false)
    }

    private func saveCABookmark(_ id: String, bookmark: Data) {
        guard var stored = store.favorites.first(where: { $0.id == id }) else { return }
        stored.caBookmark = bookmark
        try? store.upsert(stored, makeLast: false)
    }

    /// Asks what a connection through SSH needs before it starts: access to `~/.ssh`, the key file, its passphrase.
    /// The prompts are sheets of `parent`. `proceed` gets the favorite and secrets to use, `cancelled` runs when the user backs out.
    private func prepareSSH(
        _ favorite: Favorite,
        _ secrets: ConnectSecrets,
        on parent: NSWindow?,
        action: String,
        askFirst: Bool = false,
        cancelled: @escaping () -> Void,
        proceed: @escaping (Favorite, ConnectSecrets) -> Void
    ) {
        guard favorite.ssh != nil else {
            proceed(favorite, secrets)
            return
        }
        if !SSHFolderAccess.coversSSHDirectory, !SSHFolderAccess.declined {
            SSHFolderAccess.request(on: parent) { [weak self] _ in
                self?.prepareSSH(favorite, secrets, on: parent, action: action, askFirst: askFirst, cancelled: cancelled, proceed: proceed)
            }
            return
        }
        if let ssh = favorite.ssh, let file = ssh.identityFile, !file.isEmpty,
           SSHPaths.keyAccess(
               file,
               hasKeyBookmark: SSHIdentityAccess.hasWorkingBookmark(ssh),
               grantedFolder: SSHFolderAccess.grantedPath
           ) == .none,
           SSHIdentityAccess.isPermissionDenied(path: file) {
            chooseIdentity(for: favorite, on: parent) { [weak self] chosen in
                guard let chosen else {
                    cancelled()
                    return
                }
                self?.prepareSSH(chosen, secrets, on: parent, action: action, askFirst: askFirst, cancelled: cancelled, proceed: proceed)
            }
            return
        }
        var next = secrets
        store.forgetStoredPassphrase(favorite.id)
        guard askFirst, next.passphrase.isEmpty else { return proceed(favorite, next) }
        askPassphrase(for: favorite, on: parent, action: action) { passphrase in
            guard let passphrase else {
                cancelled()
                return
            }
            next.passphrase = passphrase
            proceed(favorite, next)
        }
    }

    private func connect(_ favorite: Favorite, secrets: ConnectSecrets) {
        guard rpc != nil else { return }
        prepareSSH(favorite, secrets, on: window, action: String(localized: "Connecter"), cancelled: { [weak self] in
            self?.finishAgentOpen(favorite.id, .refused)
            guard let self, self.sessions.isEmpty else { return }
            self.showStatus(String(localized: "moteur prêt"), ok: true)
        }, proceed: { [weak self] favorite, secrets in
            self?.openConnection(favorite, secrets: secrets)
        })
    }

    /// The params of `connections.connect` and `connections.test`. The engine never reads the disk: it gets the
    /// certificate's text, read through the bookmark. The key stays readable through `access` until the call ends.
    private func engineParams(
        _ favorite: Favorite, _ secrets: ConnectSecrets
    ) throws -> (params: [String: Any], access: SSHIdentityAccess?) {
        var caCertificate: Data?
        if let bookmark = favorite.caBookmark {
            let access = SSHIdentityAccess(bookmark: bookmark)
            defer { access?.stop() }
            guard let access, let pem = try? Data(contentsOf: access.url) else {
                throw RpcFailure(message: String(localized: "certificat CA illisible : choisissez-le à nouveau"))
            }
            caCertificate = pem
            if let refreshed = access.refreshedBookmark { saveCABookmark(favorite.id, bookmark: refreshed) }
        }
        var params: [String: Any] = [
            "connection": favorite.id,
            "uri": favorite.uri,
            "readOnly": favorite.readOnly,
        ]
        if !favorite.user.isEmpty {
            params["user"] = favorite.user
            params["password"] = secrets.password
        }
        let access = favorite.ssh.flatMap { SSHIdentityAccess($0) }
        if let ssh = favorite.ssh {
            var tunnel: [String: Any] = [
                "host": ssh.host,
                "mongoHost": ssh.mongoHost,
                "mongoPort": ssh.mongoPort,
            ]
            if !ssh.user.isEmpty { tunnel["user"] = ssh.user }
            if let identity = access?.url.path ?? ssh.identityFile, !identity.isEmpty { tunnel["identityFile"] = identity }
            if let access, let refreshed = access.refreshedBookmark {
                saveIdentity(favorite.id, file: access.url.path, bookmark: refreshed)
            }
            if !secrets.passphrase.isEmpty { tunnel["passphrase"] = secrets.passphrase }
            params["ssh"] = tunnel
        }
        // The favorite's own timeouts, else the defaults of Settings, else the engine's.
        if let connectTimeout = favorite.connectTimeout ?? AppSettings.connectTimeout { params["connectTimeout"] = connectTimeout }
        if let serverSelectionTimeout = favorite.serverSelectionTimeout ?? AppSettings.serverSelectionTimeout {
            params["serverSelectionTimeout"] = serverSelectionTimeout
        }
        if let socketTimeout = favorite.socketTimeout ?? AppSettings.socketTimeout { params["socketTimeout"] = socketTimeout }
        if let caCertificate { params["caCertificate"] = caCertificate }
        return (params, access)
    }

    /// The steps of the connection, one by one, with the values of the form (`onStep` and `done` run on the main thread).
    /// `done` gets an error when the test could not start, and nil when it ran or the user backed out.
    private func testConnection(
        _ favorite: Favorite,
        secrets: ConnectSecrets,
        onStep: @escaping ([String: Any]) -> Void,
        done: @escaping (Error?) -> Void
    ) {
        guard let rpc else {
            done(nil)
            return
        }
        prepareSSH(
            favorite, secrets, on: connectionSheet?.window, action: String(localized: "Tester"), askFirst: true, cancelled: { done(nil) }
        ) { [weak self] favorite, secrets in
            guard let self else { return }
            let built: (params: [String: Any], access: SSHIdentityAccess?)
            do {
                built = try self.engineParams(favorite, secrets)
            } catch {
                done(error)
                return
            }
            rpc.testConnection(
                params: built.params,
                onStep: { step in DispatchQueue.main.async { onStep(step) } }
            ) { result in
                built.access?.stop()
                DispatchQueue.main.async {
                    if case .failure(let error) = result { done(error) } else { done(nil) }
                }
            }
        }
    }

    private func openConnection(_ favorite: Favorite, secrets: ConnectSecrets) {
        guard let rpc else { return }
        let built: (params: [String: Any], access: SSHIdentityAccess?)
        do {
            built = try engineParams(favorite, secrets)
        } catch {
            showStatus(error.localizedDescription, ok: false)
            return
        }
        let params = built.params
        let access = built.access
        // The tab on screen keeps its query and results: it belongs to the connection shown until now.
        storeFields()
        if let index = sessions.firstIndex(where: { $0.id == favorite.id }) {
            sessions[index] = favorite
        } else {
            sessions.append(favorite)
            pendingDatabases[favorite.id] = nil
        }
        activeId = favorite.id
        findToken += 1
        databasesByConnection[favorite.id] = nil
        showTab(of: favorite.id)
        reloadSidebar()
        showStatus(String(localized: "connexion…"), ok: true)
        let requested = favorite.id
        showConnecting(favorite)
        rpc.request(method: "connections.connect", params: params) { [weak self] result in
            access?.stop()
            DispatchQueue.main.async {
                guard let self else { return }
                self.hideConnecting(requested)
                // Stopped with Annuler: said once, the form does not come back.
                let wasCancelled = self.cancelledConnects.remove(requested) != nil
                switch result {
                case .success:
                    if let stored = self.store.favorites.first(where: { $0.id == favorite.id }) {
                        // It worked: the changes made in the connection window are kept, without « Enregistrer ».
                        // What the app stored meanwhile (password flag, key and certificate access) stays.
                        var saved = favorite
                        saved.hasPassword = stored.hasPassword
                        if var tunnel = saved.ssh, tunnel.identityBookmark == nil {
                            tunnel.identityFile = tunnel.identityFile ?? stored.ssh?.identityFile
                            tunnel.identityBookmark = stored.ssh?.identityBookmark
                            saved.ssh = tunnel
                        }
                        if saved.caBookmark == nil { saved.caBookmark = stored.caBookmark }
                        if saved != stored {
                            try? self.store.upsert(saved, makeLast: false)
                            self.reloadSidebar()
                        }
                        try? self.store.markLast(favorite.id)
                    } else if self.connectionSheet?.wasConnecting(favorite.id) == true {
                        // A new connection made in the manager and connected without « Enregistrer »: it worked, keep it.
                        try? self.store.upsert(favorite)
                        if !secrets.password.isEmpty {
                            try? self.store.setSecret(favorite.id, kind: .password, value: secrets.password)
                        }
                        try? self.store.markLast(favorite.id)
                        self.reloadSidebar()
                    }
                    guard self.sessions.contains(where: { $0.id == requested }) else {
                        // Closed while connecting: the engine opened it after the disconnect.
                        rpc.request(method: "connections.disconnect", params: ["connection": requested]) { _ in }
                        self.finishAgentOpen(requested, .refused)
                        return
                    }
                    self.listDatabases(requested)
                    self.finishAgentOpen(requested, .opened)
                case .failure(let error):
                    // The SSH key is protected: ask its passphrase now (or again if the typed one is wrong) and retry.
                    if !wasCancelled, favorite.ssh != nil, error.localizedDescription.lowercased().contains("passphrase") {
                        let wrong = !secrets.passphrase.isEmpty
                        self.askPassphrase(for: favorite, on: self.window, action: String(localized: "Connecter"), wrong: wrong) { passphrase in
                            guard let passphrase, !passphrase.isEmpty else {
                                self.dropFailedSession(requested)
                                self.showStatus(String(localized: "connexion annulée"), ok: true)
                                return
                            }
                            var next = secrets
                            next.passphrase = passphrase
                            self.openConnection(favorite, secrets: next)
                        }
                        return
                    }
                    self.finishAgentOpen(requested, wasCancelled ? .refused : .failed(error.localizedDescription))
                    self.storeFields()
                    self.sessions.removeAll { $0.id == requested }
                    self.databasesByConnection[requested] = nil
                    if self.activeId == requested {
                        self.activeId = self.sessions.last?.id
                        self.findToken += 1
                    }
                    self.dropTabs(of: requested)
                    self.reloadSidebar()
                    self.showStatus(wasCancelled ? String(localized: "connexion annulée") : error.localizedDescription, ok: wasCancelled)
                    if wasCancelled {
                        // Nothing to explain: the user stopped it.
                    } else if case .hostKeyChanged(let message)? = error as? SwiftEngineError {
                        KnownHosts.showRefusal(message, on: self.window)
                    } else if self.connectionSheet?.wasConnecting(favorite.id) == true, let window = self.window, window.attachedSheet == nil {
                        // Started from the manager: it comes back with the form as it was typed, and the reason.
                        self.connectionSheet?.presentAgain(on: window, error: error.localizedDescription)
                    } else if ErrorMessages.isCredentialRefusal(error.localizedDescription) {
                        self.showCredentialRefusal(error.localizedDescription, favorite: favorite)
                    }
                    if let activeId = self.activeId, self.databasesByConnection[activeId] == nil {
                        self.listDatabases(activeId)
                    }
                }
            }
        }
    }

    private func reloadSidebar() {
        syncSessionLooks()
        sidebar.show(
            sessions: sessions.map { session in store.favorites.first { $0.id == session.id } ?? session },
            activeId: activeId,
            databases: databasesByConnection
        )
        reloadTabs()
        closeSessionButton.isEnabled = activeId != nil
        welcome.isHidden = !sessions.isEmpty
        welcome.update(hasFavorites: !store.favorites.isEmpty, recent: store.recentFavorites())
        applyChrome()
    }

    /// An open connection edited in the connection manager shows its new name, color and production mark
    /// at once, in the tabs and the window as in the sidebar. Read-only stays as connected: the engine holds it.
    /// What a session was opened with: read-only, URI, user, tunnel, certificate and timeouts. A change there only
    /// applies once the connection is opened again.
    private static func connectionSettings(_ favorite: Favorite) -> Favorite {
        var settings = favorite
        settings.name = ""
        settings.color = nil
        settings.production = false
        settings.folderId = nil
        settings.hasPassword = false
        settings.caBookmark = nil
        if var tunnel = settings.ssh {
            tunnel.identityBookmark = nil
            settings.ssh = tunnel
        }
        return settings
    }

    /// Settings already answered with « Plus tard », not asked again until they change once more.
    private var reconnectDeclined: [String: Favorite] = [:]

    /// After the connection manager closes: an open connection whose read-only flag, URI, user or tunnel changed is
    /// still running with the old ones (a production marked read-only is not protected yet): offer to reconnect.
    private func offerReconnectForChangedSettings() {
        guard let window, window.attachedSheet == nil else { return }
        let changed = sessions.compactMap { session -> Favorite? in
            guard let saved = store.favorites.first(where: { $0.id == session.id }) else { return nil }
            let now = Self.connectionSettings(saved)
            guard now != Self.connectionSettings(session), reconnectDeclined[session.id] != now else { return nil }
            return saved
        }
        guard let favorite = changed.first else { return }
        let session = sessions.first { $0.id == favorite.id }
        let alert = NSAlert()
        alert.messageText = String(localized: "« \(favorite.name) » est encore ouverte avec ses anciens réglages")
        var lines: [String] = []
        if session?.readOnly != favorite.readOnly {
            lines.append(favorite.readOnly
                ? String(localized: "Lecture seule n’est pas encore appliquée : les écritures restent possibles.")
                : String(localized: "Les écritures restent refusées jusqu’à la reconnexion."))
        }
        lines.append(String(localized: "Les changements d’URI, d’utilisateur, de tunnel SSH ou de délais s’appliquent à la reconnexion."))
        alert.informativeText = lines.joined(separator: "\n")
        alert.addButton(withTitle: String(localized: "Reconnecter"))
        alert.addButton(withTitle: String(localized: "Plus tard"))
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self else { return }
            guard response == .alertFirstButtonReturn else {
                self.reconnectDeclined[favorite.id] = Self.connectionSettings(favorite)
                return
            }
            let secrets = ConnectSecrets(password: self.store.secret(favorite.id, kind: .password) ?? "", passphrase: "")
            self.connect(favorite, secrets: secrets)
        }
    }

    private func syncSessionLooks() {
        for index in sessions.indices {
            guard let saved = store.favorites.first(where: { $0.id == sessions[index].id }) else { continue }
            sessions[index].name = saved.name
            sessions[index].color = saved.color
            sessions[index].production = saved.production
        }
    }

    private func focus(_ id: String) {
        guard sessions.contains(where: { $0.id == id }) else { return }
        guard id != activeId else {
            applyChrome()
            return
        }
        storeFields()
        activeId = id
        findToken += 1
        showTab(of: id)
        reloadSidebar()
        if databasesByConnection[id] == nil {
            listDatabases(id)
        }
    }

    private func ensureDatabases(_ id: String) {
        guard sessions.contains(where: { $0.id == id }) else { return }
        if databasesByConnection[id] != nil {
            reloadSidebar()
            return
        }
        listDatabases(id)
    }

    private func applyChrome() {
        // A read-only connection: no write button, no edit in a cell.
        let readOnly = sessions.first(where: { $0.id == activeId })?.readOnly ?? true
        results.isReadOnly = readOnly
        writeButtons.forEach { $0.isEnabled = !readOnly }
        guard let favorite = sessions.first(where: { $0.id == activeId }) else {
            connectionLabel.stringValue = String(localized: "Aucune connexion")
            connectionLabel.textColor = .labelColor
            colorBar.layer?.backgroundColor = NSColor.clear.cgColor
            window?.title = About.name
            window?.subtitle = ""
            updateLocation()
            return
        }
        var connectionTitle = favorite.name
        if favorite.readOnly { connectionTitle += String(localized: " · lecture seule") }
        if favorite.production, !nameMentionsProduction(favorite.name) { connectionTitle += " · PROD" }
        connectionLabel.stringValue = connectionTitle
        connectionLabel.textColor = connectionTextColor(favorite.color)
        colorBar.layer?.backgroundColor = (favoriteColor(favorite.color) ?? .clear).cgColor
        window?.title = favorite.name
        window?.subtitle = [
            favorite.production ? "PROD" : nil, favorite.readOnly ? String(localized: "lecture seule") : nil,
        ].compactMap { $0 }.joined(separator: " · ")
        updateLocation()
    }

    @objc func reloadPage(_ sender: Any?) {
        guard proceedDroppingEdits({ [weak self] in self?.reloadPage(sender) }) else { return }
        guard let selection else { return }
        runFind(database: selection.database, collection: selection.collection, record: false)
    }

    @objc func executeQuery(_ sender: Any?) {
        guard proceedDroppingEdits({ [weak self] in self?.executeQuery(sender) }) else { return }
        guard let selection else {
            showStatus(String(localized: "aucune collection"), ok: false)
            return
        }
        resetPage()
        runFind(database: selection.database, collection: selection.collection, record: true)
    }

    @objc func copyRow(_ sender: Any?) {
        if results.copySelectedRow() {
            showStatus(String(localized: "ligne copiée"), ok: true)
        } else {
            showStatus(String(localized: "aucune ligne"), ok: false)
        }
    }

    /// The selected documents, read again from the server, as canonical Extended JSON: every type survives a paste.
    @objc func copyDocuments(_ sender: Any?) {
        guard let rpc, var params = contextParams() else { return }
        let ids = results.selectedDocuments().compactMap { $0["_id"] }
        guard !ids.isEmpty else {
            showStatus(String(localized: "aucun document sélectionné"), ok: false)
            return
        }
        params["ids"] = ids
        let id = activeId
        rpc.request(method: "documents.canonical", params: params) { [weak self] result in
            DispatchQueue.main.async {
                guard let self, self.activeId == id else { return }
                switch result {
                case .success(let value):
                    let object = value as? [String: Any]
                    guard let text = object?["text"] as? String, let count = intValue(object?["count"]), count > 0 else {
                        self.showStatus(String(localized: "documents introuvables : rechargez la page"), ok: false)
                        return
                    }
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                    self.showStatus(countText(count, one: String(localized: "document copié"), many: String(localized: "documents copiés")) + String(localized: " (EJSON canonique)"), ok: true)
                case .failure(let error):
                    self.showStatus(error.localizedDescription, ok: false)
                }
            }
        }
    }

    /// Inserts the documents of the clipboard in the collection on screen, whatever connection they came from.
    @objc func pasteDocuments(_ sender: Any?) {
        guard let rpc, let id = activeId, let window, var params = contextParams(),
              let favorite = sessions.first(where: { $0.id == id }), let selection else { return }
        guard !favorite.readOnly else {
            showStatus(String(localized: "connexion en lecture seule"), ok: false)
            return
        }
        guard let text = NSPasteboard.general.string(forType: .string), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            showStatus(String(localized: "presse-papiers vide"), ok: false)
            return
        }
        params["text"] = text
        params["mode"] = "check"
        rpc.request(method: "documents.paste", params: params) { [weak self] result in
            DispatchQueue.main.async {
                guard let self, self.activeId == id else { return }
                switch result {
                case .success(let value):
                    let object = value as? [String: Any]
                    self.confirmPaste(
                        params, count: intValue(object?["count"]) ?? 0, existing: intValue(object?["existing"]) ?? 0,
                        favorite: favorite, namespace: selection, window: window
                    )
                case .failure(let error):
                    self.showStatus(error.localizedDescription, ok: false)
                }
            }
        }
    }

    private func confirmPaste(
        _ params: [String: Any],
        count: Int,
        existing: Int,
        favorite: Favorite,
        namespace: (database: String, collection: String),
        window: NSWindow
    ) {
        let shown = store.favorites.first { $0.id == favorite.id }.map { saved -> Favorite in
            var look = favorite
            look.name = saved.name
            look.color = saved.color
            look.production = saved.production || favorite.production
            return look
        } ?? favorite
        let sheet = PasteSheet(
            count: count, existing: existing, favorite: shown, database: namespace.database, collection: namespace.collection
        )
        pasteSheet = sheet
        sheet.present(on: window) { [weak self] mode in
            guard let self else { return }
            self.pasteSheet = nil
            guard let mode else { return }
            var params = params
            params["mode"] = mode
            self.sendPaste(params)
        }
    }

    private func sendPaste(_ params: [String: Any]) {
        guard let rpc, let id = activeId else { return }
        showStatus(String(localized: "collage…"), ok: true)
        rpc.request(method: "documents.paste", params: params) { [weak self] result in
            DispatchQueue.main.async {
                guard let self else { return }
                guard self.activeId == id else { return self.reportElsewhere(result, connection: id) }
                switch result {
                case .success(let value):
                    self.afterWrite(params)
                    let object = value as? [String: Any]
                    var parts = [countText(intValue(object?["inserted"]) ?? 0, one: String(localized: "document inséré"), many: String(localized: "documents insérés"))]
                    if let replaced = intValue(object?["replaced"]) {
                        parts.append(countText(replaced, one: String(localized: "remplacé"), many: String(localized: "remplacés")))
                    }
                    if let skipped = intValue(object?["skipped"]), skipped > 0 {
                        parts.append(countText(skipped, one: String(localized: "ignoré"), many: String(localized: "ignorés")))
                    }
                    self.statusAfterReload = parts.joined(separator: ", ")
                    if let selection = self.selection {
                        self.runFind(database: selection.database, collection: selection.collection, record: false)
                    }
                case .failure(let error):
                    if case .overJournalLimit(let count, let limit)? = error as? SwiftEngineError, params["overrideJournalLimit"] == nil {
                        self.confirmOverJournalLimit(count: count, limit: limit, refusal: error.localizedDescription) {
                            var overridden = params
                            overridden["overrideJournalLimit"] = true
                            self.sendPaste(overridden)
                        }
                        return
                    }
                    self.showStatus(error.localizedDescription, ok: false)
                    self.offerReconnect(after: error, on: id)
                }
            }
        }
    }

    /// True when nothing would be lost; otherwise asks, and on « Abandonner » drops the edits and runs `retry`.
    private func proceedDroppingEdits(_ retry: @escaping () -> Void) -> Bool {
        guard results.hasPendingEdits, let ask = results.confirmDiscardEdits else { return true }
        ask { [weak self] proceed in
            guard proceed, let self else { return }
            self.results.discardPendingEdits()
            retry()
        }
        return false
    }

    /// ⌘S: every edited document, one update each, then one reload. On a failure the edits stay on screen.
    @objc func saveRow(_ sender: Any?) {
        let updates = results.pendingUpdates()
        guard !updates.isEmpty, let rpc, let id = activeId, let base = contextParams() else {
            showStatus(String(localized: "aucune modification"), ok: true)
            return
        }
        results.keepNavigationOnNextShow()
        let started = Date()
        func next(_ index: Int) {
            guard index < updates.count else {
                results.discardPendingEdits()
                afterWrite(base)
                statusAfterReload = countText(updates.count, one: String(localized: "document enregistré"), many: String(localized: "documents enregistrés"))
                if let selection { runFind(database: selection.database, collection: selection.collection, record: false) }
                return
            }
            var params = base
            params["id"] = updates[index].id
            if !updates[index].set.isEmpty { params["set"] = updates[index].set }
            if !updates[index].unset.isEmpty { params["unset"] = updates[index].unset }
            params["keepNumericTypes"] = true
            rpc.request(method: "documents.update", params: params) { [weak self] result in
                DispatchQueue.main.async {
                    guard let self else { return }
                    guard self.activeId == id else { return self.reportElsewhere(result, connection: id) }
                    if case .failure(let error) = result {
                        self.showStatus(error.localizedDescription, ok: false, elapsed: Date().timeIntervalSince(started))
                        self.offerReconnect(after: error, on: id)
                        return
                    }
                    next(index + 1)
                }
            }
        }
        next(0)
    }

    private func write(_ update: DocumentUpdate) {
        guard var params = contextParams() else { return }
        results.keepNavigationOnNextShow()
        params["id"] = update.id
        if !update.set.isEmpty { params["set"] = update.set }
        if !update.unset.isEmpty { params["unset"] = update.unset }
        // A NumberLong edited to 6 stays a NumberLong, a 3.0 edited to 4 stays a double.
        params["keepNumericTypes"] = true
        mutate("documents.update", params)
    }

    /// The whole query, indented on several lines: filter, and projection, sort and limit when set
    /// (as a `find(…)` chain). Applying it writes the fields back and runs the query.
    @objc func editQueryText(_ sender: Any?) {
        guard let window else { return }
        let body: String
        do {
            var query = try queryFields.query()
            if query.limit == 50 { query.limit = nil }
            body = MongoQueryText.format(query, style: .shell)
        } catch {
            // Not readable as it stands: the four fields as written, so that Apply does not empty any of them.
            func part(_ text: String) -> String {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? "{}" : trimmed
            }
            var text = "db.\(selection?.collection ?? "collection").find(\(part(filterField.stringValue))"
            let projection = projectionField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            text += projection.isEmpty ? ")" : ", \(projection))"
            let sort = sortField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if !sort.isEmpty { text += ".sort(\(sort))" }
            if currentLimit() != 50 { text += ".limit(\(currentLimit()))" }
            body = text
        }
        jsonSheet.show(
            on: window, title: String(localized: "Requête"), body: body, commitTitle: String(localized: "Appliquer et exécuter"),
            accepts: { text in
                do {
                    _ = try MongoQueryText.parse(text)
                    return nil
                } catch MongoQueryText.Error.syntax(let message) {
                    return String(localized: "requête illisible : \(message)")
                } catch {
                    return error.localizedDescription
                }
            }
        ) { [weak self] text in
            guard let self, let query = try? MongoQueryText.parse(text) else { return }
            self.queryFields.write(query)
            // .limit(…) removed in the editor: back to the default page, not the old limit.
            if query.limit == nil { self.limitField.stringValue = "50" }
            self.queryBuilder.load(text: self.filterField.stringValue)
            self.forgetCount()
            self.executeQuery(nil)
        }
    }

    @objc private func togglePipeline(_ sender: Any?) {
        let shown = pipelineRow?.isHidden == false
        UserDefaults.standard.set(!shown, forKey: Self.pipelineShownKey)
        if shown { pipelineField.stringValue = pipelineField.stringValue.trimmingCharacters(in: .whitespaces) }
        updatePipelineRow(forceHidden: shown)
        if !shown { window?.makeFirstResponder(pipelineField) }
    }

    /// The pipeline line shows when asked for, and always while a pipeline is written in it.
    private func updatePipelineRow(forceHidden: Bool = false) {
        let written = !pipelineField.stringValue.trimmingCharacters(in: .whitespaces).isEmpty
        let shown = written || (!forceHidden && UserDefaults.standard.bool(forKey: Self.pipelineShownKey))
        pipelineRow?.isHidden = !shown
        pipelineToggle.state = shown ? .on : .off
        pipelineToggle.contentTintColor = shown ? .controlAccentColor : nil
    }

    @objc private func viewModeChanged(_ sender: NSSegmentedControl) {
        setViewMode(sender.selectedSegment)
    }

    @objc func showTableView(_ sender: Any?) {
        setViewMode(0)
    }

    @objc func showTreeView(_ sender: Any?) {
        setViewMode(1)
    }

    @objc func showMapView(_ sender: Any?) {
        guard mapAvailable else { return }
        setViewMode(2)
    }

    /// 0 the table, 1 the tree, 2 the map; kept per tab.
    private func setViewMode(_ mode: Int) {
        guard tabs.indices.contains(tabIndex) else { return }
        tabs[tabIndex].tree = mode == 1
        tabs[tabIndex].map = mode == 2
        syncViewMode()
    }

    private var viewMode: Int {
        guard tabs.indices.contains(tabIndex) else { return 0 }
        return tabs[tabIndex].map ? 2 : (tabs[tabIndex].tree ? 1 : 0)
    }

    /// Whether the documents on screen hold a geometry the map can place: else the map is not offered.
    private var mapAvailable = false

    private func updateMapAvailability() {
        mapAvailable = !GeoReader.fields(in: results.snapshot()).isEmpty
        let count = mapAvailable ? 3 : 2
        guard viewModeControl.segmentCount != count else { return }
        viewModeControl.segmentCount = count
        if mapAvailable {
            viewModeControl.setLabel(String(localized: "Carte"), forSegment: 2)
            viewModeControl.setImage(NSImage(systemSymbolName: "map", accessibilityDescription: nil), forSegment: 2)
            viewModeControl.setImageScaling(.scaleProportionallyDown, forSegment: 2)
        }
    }

    private func syncViewMode() {
        updateMapAvailability()
        // No geometry in these documents: back to the table, the tab remembering nothing of the map.
        if !mapAvailable, tabs.indices.contains(tabIndex), tabs[tabIndex].map {
            tabs[tabIndex].map = false
        }
        let mode = viewMode
        viewModeControl.selectedSegment = mode
        results.showsTree = mode == 1
        mapView.isHidden = mode != 2
        // Hidden under the map: otherwise a drag on the map reached the table and started dragging a cell.
        results.isHidden = mode == 2
        refreshMap()
    }

    /// The map follows the documents on screen while it is shown; it goes away when they have no geometry.
    private func refreshMap() {
        let wasAvailable = mapAvailable
        updateMapAvailability()
        if wasAvailable != mapAvailable || (!mapAvailable && !mapView.isHidden) {
            syncViewMode()
            return
        }
        guard !mapView.isHidden else { return }
        mapView.show(documents: results.snapshot())
    }

    @objc func newResultTab(_ sender: Any?) {
        guard proceedDroppingEdits({ [weak self] in self?.newResultTab(sender) }) else { return }
        storeFields()
        var tab = ResultTab(title: String(localized: "Requête \(nextQueryNumber())"))
        tab.connectionId = activeId
        tab.database = selection?.database
        tab.collection = selection?.collection
        tabs.append(tab)
        tabIndex = tabs.count - 1
        showCurrentTab()
        if let database = tab.database, let collection = tab.collection {
            runFind(database: database, collection: collection, record: false)
        }
    }

    /// While a connection opens: its name, a moving bar, the time spent and Annuler. Through SSH, a host that does
    /// not answer after a few seconds is often a VPN left off: the panel says so.
    private func showConnecting(_ favorite: Favorite) {
        connecting?.removeFromSuperview()
        guard let content = window?.contentView else { return }
        let panel = ConnectingPanel(favorite: favorite) { [weak self] in
            guard let self else { return }
            self.cancelledConnects.insert(favorite.id)
            self.hideConnecting(favorite.id)
            self.disconnect(favorite.id)
        }
        panel.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(panel)
        NSLayoutConstraint.activate([
            panel.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            panel.centerYAnchor.constraint(equalTo: content.centerYAnchor),
            panel.widthAnchor.constraint(equalToConstant: 420),
        ])
        connecting = panel
    }

    private func hideConnecting(_ id: String) {
        guard let panel = connecting, panel.favoriteId == id else { return }
        panel.stop()
        panel.removeFromSuperview()
        connecting = nil
    }

    /// Window › Afficher les opérations: the copies panel, even once hidden.
    @objc func showOperations(_ sender: Any?) {
        sidebar.operations.reveal()
    }

    @objc func focusSidebarFilter(_ sender: Any?) {
        sidebar.focusFilter(sender)
    }

    @objc func closeCurrentTab(_ sender: Any?) {
        closeTab(tabIndex)
    }

    /// Moves to a tab of `connection` before the sidebar loads something, so that one connection's tab is
    /// never turned into another's. A collection click (`browsing`) stays in the current tab only if it is
    /// that connection's and unpinned; a connection click is happy with any tab of that connection.
    /// Otherwise the first matching tab is shown, or a new one is opened.
    private func moveToTab(of connection: String, browsing: Bool, title: String? = nil) {
        guard tabs.indices.contains(tabIndex), sessions.contains(where: { $0.id == connection }) else { return }
        let fits = { (tab: ResultTab) in tab.connectionId == connection && (!browsing || !tab.pinned) }
        let current = tabs[tabIndex]
        if current.connectionId == nil || fits(current) { return }
        if let index = tabs.firstIndex(where: fits) {
            selectTab(index)
            return
        }
        storeFields()
        var tab = ResultTab(title: title ?? String(localized: "Requête \(nextQueryNumber())"))
        tab.connectionId = connection
        tabs.append(tab)
        tabIndex = tabs.count - 1
        showCurrentTab()
    }

    /// Shows a tab of `connection`, which the caller has made active: its first tab, else the current tab
    /// while it belongs to no connection, else a new one. The tabs of the other connections stay as they are.
    private func showTab(of connection: String) {
        if let index = tabs.firstIndex(where: { $0.connectionId == connection }) {
            tabIndex = index
        } else if tabs.indices.contains(tabIndex), tabs[tabIndex].connectionId == nil {
            tabs[tabIndex].connectionId = connection
        } else {
            var tab = ResultTab(title: String(localized: "Requête \(nextQueryNumber())"))
            tab.connectionId = connection
            tabs.append(tab)
            tabIndex = tabs.count - 1
        }
        selectionLabel.stringValue = ""
        showCurrentTab()
    }

    /// The tabs of a closed connection go with it; the window keeps at least one empty tab.
    private func dropTabs(of connection: String) {
        guard tabs.contains(where: { $0.connectionId == connection }) else { return }
        let currentRemoved = tabs.indices.contains(tabIndex) && tabs[tabIndex].connectionId == connection
        let kept = tabs.enumerated().filter { $0.element.connectionId != connection }
        if kept.isEmpty {
            tabs = [ResultTab()]
            tabIndex = 0
        } else if currentRemoved {
            tabs = kept.map(\.element)
            tabIndex = tabs.firstIndex { $0.connectionId == activeId } ?? 0
        } else {
            let current = tabIndex
            tabs = kept.map(\.element)
            tabIndex = kept.firstIndex { $0.offset == current } ?? 0
            reloadTabs()
            return
        }
        showCurrentTab()
    }

    /// « Requête N » with N never shown by another open tab.
    private func nextQueryNumber() -> Int {
        let used = Set(tabs.compactMap { tab -> Int? in
            let prefix = String(localized: "Requête ")
            guard tab.title.hasPrefix(prefix) else { return nil }
            return Int(tab.title.dropFirst(prefix.count))
        })
        var number = 1
        while used.contains(number) { number += 1 }
        return number
    }

    private func openCollectionTab(connection: String, database: String, collection: String) {
        guard sessions.contains(where: { $0.id == connection }) else { return }
        storeFields()
        // Already pinned in another tab: that tab comes forward instead of a second one.
        if let existing = tabs.firstIndex(where: {
            $0.pinned && $0.connectionId == connection && $0.database == database && $0.collection == collection
        }), existing != tabIndex {
            selectTab(existing)
            return
        }
        // The collection already shows in the current, unpinned tab: pinning it is enough.
        if tabs.indices.contains(tabIndex), !tabs[tabIndex].pinned, activeId == connection,
           tabs[tabIndex].database == database, tabs[tabIndex].collection == collection {
            tabs[tabIndex].pinned = true
            tabs[tabIndex].title = collection
            // Not showCurrentTab(): the single click's find is still running and must not be dropped.
            reloadTabs()
            return
        }
        if activeId != connection {
            activeId = connection
            findToken += 1
            applyChrome()
            reloadSidebar()
            if databasesByConnection[connection] == nil { listDatabases(connection) }
        }
        var tab = ResultTab(title: collection)
        tab.connectionId = connection
        tab.database = database
        tab.collection = collection
        tab.pinned = true
        if let preset = defaultQueries.query(connection: connection, database: database, collection: collection) {
            tab.filter = preset.filter
            tab.projection = preset.projection
            tab.sort = preset.sort
            statusAfterReload = String(localized: "requête par défaut de la collection")
        }
        tabs.append(tab)
        tabIndex = tabs.count - 1
        showCurrentTab()
        runFind(database: database, collection: collection, record: false)
    }

    @objc func selectNextTab(_ sender: Any?) {
        guard tabs.count > 1 else { return }
        let index = (tabIndex + 1) % tabs.count
        guard proceedDroppingEdits({ [weak self] in self?.selectTab(index) }) else { return }
        selectTab(index)
    }

    @objc func selectPreviousTab(_ sender: Any?) {
        guard tabs.count > 1 else { return }
        let index = (tabIndex - 1 + tabs.count) % tabs.count
        guard proceedDroppingEdits({ [weak self] in self?.selectTab(index) }) else { return }
        selectTab(index)
    }

    private func selectTab(_ index: Int) {
        guard tabs.indices.contains(index), index != tabIndex else { return }
        storeFields()
        tabIndex = index
        showCurrentTab()
    }

    private func closeTab(_ index: Int) {
        guard tabs.indices.contains(index) else { return }
        storeFields()
        guard tabs.count > 1 else { return }
        tabs.remove(at: index)
        if tabIndex > index || tabIndex == tabs.count {
            tabIndex -= 1
        }
        showCurrentTab()
    }

    private func listDatabases(_ id: String) {
        guard let rpc, sessions.contains(where: { $0.id == id }) else { return }
        rpc.request(method: "databases.list", params: ["connection": id]) { [weak self] result in
            DispatchQueue.main.async {
                guard let self, self.sessions.contains(where: { $0.id == id }) else { return }
                switch result {
                case .success(let value):
                    let listed = stringList(value)
                    let pending = (self.pendingDatabases[id] ?? []).subtracting(listed)
                    self.pendingDatabases[id] = pending.isEmpty ? nil : pending
                    let names = listed + pending.sorted()
                    self.databasesByConnection[id] = names
                    self.reloadSidebar()
                    if self.activeId == id {
                        self.showStatus(countText(names.count, one: String(localized: "base"), many: String(localized: "bases")), ok: true)
                    }
                case .failure(let error):
                    if self.activeId == id {
                        self.showStatus(error.localizedDescription, ok: false)
                    }
                }
            }
        }
    }

    private func loadCollections(connection id: String, database: String, done: @escaping ([String]?) -> Void) {
        guard let rpc, sessions.contains(where: { $0.id == id }) else {
            done(nil)
            return
        }
        rpc.request(method: "collections.list", params: ["connection": id, "database": database]) { [weak self] result in
            DispatchQueue.main.async {
                guard let self, self.sessions.contains(where: { $0.id == id }) else {
                    done(nil)
                    return
                }
                switch result {
                case .success(let value):
                    done(stringList(value))
                case .failure(let error):
                    if self.activeId == id {
                        self.showStatus(error.localizedDescription, ok: false)
                    }
                    done(nil)
                }
            }
        }
    }

    private func browseCollection(database: String, collection: String, pageSize: Int? = nil) {
        guard let pageSize else {
            // Heavy documents (podcasts, images…): fewer of them per page, so the first page comes quickly.
            // The collection is the current one at once; only its reading waits for the figures.
            selection = (database, collection)
            // The previous collection's rows go away: nothing on screen may be edited against the new one.
            results.show(documents: [], fields: [])
            updatePager(shown: 0, paging: false)
            browseToken += 1
            let token = browseToken
            let connection = activeId
            adaptivePageSize(database: database, collection: collection) { [weak self] size, average in
                guard let self, self.browseToken == token, self.activeId == connection,
                      self.selection?.database == database, self.selection?.collection == collection else { return }
                if size < 50, let average {
                    let weight = ByteCountFormatter.string(fromByteCount: Int64(average), countStyle: .file)
                    self.statusAfterReload = String(localized: "pages de \(size) documents : \(weight) par document en moyenne · faites défiler pour la suite")
                }
                self.browseCollection(database: database, collection: collection, pageSize: size)
            }
            return
        }
        browseToken += 1
        let preset = activeId.flatMap { defaultQueries.query(connection: $0, database: database, collection: collection) }
        setFilter(preset?.filter ?? "{}")
        projectionField.stringValue = preset?.projection ?? ""
        sortField.stringValue = preset?.sort ?? ""
        limitField.stringValue = String(pageSize)
        pipelineField.stringValue = ""
        syncAggregationEditor()
        resetPage()
        if preset != nil, statusAfterReload == nil {
            statusAfterReload = String(localized: "requête par défaut de la collection")
        }
        runFind(database: database, collection: collection, record: false)
    }

    /// A page of about 2 MB: between 5 and 50 documents, from the collection's average document size.
    private func adaptivePageSize(database: String, collection: String, done: @escaping (Int, Double?) -> Void) {
        func size(_ average: Double?) -> Int {
            guard let average, average > 0 else { return 50 }
            return max(5, min(50, Int(2_000_000 / average)))
        }
        guard let id = activeId else { return done(50, nil) }
        if let average = sidebar.averageDocumentSize(connection: id, database: database, collection: collection) {
            return done(size(average), average)
        }
        guard let rpc else { return done(50, nil) }
        rpc.request(method: "collections.stats", params: ["connection": id, "database": database, "collections": [collection]]) { result in
            let figures = ((try? result.get()) as? [String: Any])?["stats"] as? [String: [String: Double]]
            let entry = figures?[collection]
            let average = entry.flatMap { entry -> Double? in
                guard let count = entry["count"], count > 0, let bytes = entry["size"] else { return nil }
                return bytes / count
            }
            DispatchQueue.main.async { done(size(average), average) }
        }
    }

    /// The table was pulled past its end: the next documents of the same query, added below those on screen.
    private func loadMore() {
        guard pagingEnabled, !loadingMore, nextPageButton.isEnabled, let rpc, let id = activeId, let selection,
              let filter = parseFilter() else { return }
        let projection = optionalJSON(projectionField.stringValue, label: String(localized: "projection"))
        let sort = optionalJSON(sortField.stringValue, label: String(localized: "tri"))
        guard projection.ok, sort.ok else { return }
        let limit = currentLimit()
        let loaded = results.snapshot().count
        let start = pageStart ?? (page - 1) * limit
        var params = baseParams(database: selection.database, collection: selection.collection)
        params["limit"] = limit
        params["skip"] = start + loaded
        params["filter"] = filter
        if let value = projection.value { params["projection"] = value }
        if let value = sort.value { params["sort"] = value }
        loadingMore = true
        results.setLoadingMore(true)
        let token = findToken
        let started = Date()
        showStatus(String(localized: "chargement de la suite…"), ok: true)
        rpc.request(method: "documents.find", params: params) { [weak self] result in
            DispatchQueue.main.async {
                guard let self else { return }
                self.loadingMore = false
                self.results.setLoadingMore(false)
                guard self.findToken == token, self.activeId == id else { return }
                switch result {
                case .success(let value):
                    let documents = documentList(value)
                    self.results.append(documents: documents, fields: fieldList(value))
                    let all = self.results.snapshot()
                    self.rememberTab(documents: all, fields: self.results.fields, title: selection.collection)
                    self.refreshMap()
                    self.updatePager(shown: all.count, paging: true, lastBatch: documents.count)
                    self.showStatus(
                        countText(documents.count, one: String(localized: "document de plus"), many: String(localized: "documents de plus")),
                        ok: true, elapsed: Date().timeIntervalSince(started)
                    )
                case .failure(let error):
                    self.showStatus(error.localizedDescription, ok: false)
                }
            }
        }
    }

    private func runFind(database: String, collection: String, record: Bool) {
        guard let filter = parseFilter() else { return }
        guard validLimit() else { return }
        lastRunFilter = (filter, "\(database).\(collection)")
        let projection = optionalJSON(projectionField.stringValue, label: String(localized: "projection"))
        let sort = optionalJSON(sortField.stringValue, label: String(localized: "tri"))
        guard projection.ok, sort.ok else { return }
        let limit = currentLimit()
        var params = baseParams(database: database, collection: collection)
        params["limit"] = limit
        params["skip"] = pageStart ?? (page - 1) * limit
        params["filter"] = filter
        if let value = projection.value { params["projection"] = value }
        if let value = sort.value { params["sort"] = value }
        if record { remember(kind: "find", database: database, collection: collection) }
        runQuery(method: "documents.find", params: params, database: database, collection: collection, paging: true)
    }

    @objc func runAggregate(_ sender: Any?) {
        guard let selection else {
            showStatus(String(localized: "aucune collection"), ok: false)
            return
        }
        guard let pipeline = parsePipelineField() else { return }
        guardPipelineWrite(pipeline, database: selection.database) { [weak self] in
            guard let self else { return }
            var params = self.baseParams(database: selection.database, collection: selection.collection)
            params["pipeline"] = pipeline
            params["limit"] = self.currentLimit()
            self.remember(kind: "aggregate", database: selection.database, collection: selection.collection)
            self.runQuery(method: "aggregate.run", params: params, database: selection.database, collection: selection.collection, paging: false)
        }
    }

    /// The collection a `$out` or `$merge` stage writes into, as « db.collection » or « collection ».
    static func pipelineWriteTarget(_ stages: [Any]) -> String? {
        func value(_ stage: Any, _ key: String) -> Any? {
            if let object = stage as? OrderedObject { return object[key] }
            return (stage as? [String: Any])?[key]
        }
        func name(_ target: Any?) -> String? {
            if let text = target as? String { return text }
            let db = target.flatMap { value($0, "db") } as? String
            let coll = target.flatMap { value($0, "coll") } as? String
            guard let coll else { return nil }
            return db.map { "\($0).\(coll)" } ?? coll
        }
        for stage in stages {
            if let out = value(stage, "$out") { return name(out) ?? "?" }
            if let merge = value(stage, "$merge") { return name(value(merge, "into") ?? merge) ?? "?" }
        }
        return nil
    }

    /// An aggregation ending in `$out` or `$merge` writes a collection: refused on a read-only connection, the typed
    /// database name in production, a plain question elsewhere.
    private func guardPipelineWrite(_ stages: [Any], database: String, then run: @escaping () -> Void) {
        guard let target = Self.pipelineWriteTarget(stages) else { return run() }
        guard let session = sessions.first(where: { $0.id == activeId }) else { return }
        guard !session.readOnly else {
            return showStatus(String(localized: "connexion en lecture seule : $out et $merge sont refusés"), ok: false)
        }
        let title = String(localized: "Cette agrégation écrit dans « \(target) »")
        let detail = String(localized: "$out remplace la collection cible, $merge y fusionne des documents. Cette écriture n’est pas journalisée.")
        if session.production {
            confirmProductionTyping(
                title + " (PRODUCTION « \(session.name) »)", lines: [detail], database: database,
                action: String(localized: "Écrire"), done: run
            )
        } else {
            confirmDestructive(title + " ?", detail: detail, action: String(localized: "Écrire"), done: run)
        }
    }

    /// The aggregation editor follows the collection and the pipeline on screen, unless it holds an unrun edit.
    private func syncAggregationEditor() {
        guard let editor = aggregationEditor, let selection else { return }
        editor.namespaceTitle = "\(selection.database).\(selection.collection)"
        if !editor.isDirty { editor.setPipelineText(pipelineField.stringValue) }
    }

    @objc func showAggregationEditor(_ sender: Any?) {
        guard let selection else {
            showStatus(String(localized: "aucune collection"), ok: false)
            return
        }
        let namespace = "\(selection.database).\(selection.collection)"
        if let editor = aggregationEditor {
            editor.namespaceTitle = namespace
            if !editor.isDirty { editor.setPipelineText(pipelineField.stringValue) }
            editor.showWindow(nil)
            return
        }
        let editor = AggregationEditorController(namespace: namespace, pipeline: pipelineField.stringValue)
        editor.onRun = { [weak self] text in
            guard let self else { return }
            if let selection = self.selection { self.aggregationEditor?.setNamespace("\(selection.database).\(selection.collection)") }
            // The main field holds one line; the editor keeps the layout.
            self.pipelineField.stringValue = text.split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .joined(separator: " ")
            self.updatePipelineRow()
            self.runAggregate(nil)
        }
        aggregationEditor = editor
        editor.window?.center()
        editor.showWindow(nil)
    }

    private func runAggregate(database: String, collection: String, record: Bool) {
        guard let pipeline = parsePipelineField() else { return }
        guardPipelineWrite(pipeline, database: database) { [weak self] in
            guard let self else { return }
            var params = self.baseParams(database: database, collection: collection)
            params["pipeline"] = pipeline
            params["limit"] = self.currentLimit()
            if record { self.remember(kind: "aggregate", database: database, collection: collection) }
            self.runQuery(method: "aggregate.run", params: params, database: database, collection: collection, paging: false)
        }
    }

    private func runQuery(method: String, params: [String: Any], database: String, collection: String, paging: Bool) {
        guard let rpc, let id = activeId else { return }
        // A query still running for what was on screen: nobody will read its answer, the server stops it.
        abandonRunningQuery()
        findToken += 1
        let token = findToken
        let requestId = UUID().uuidString
        runningRequestId = requestId
        var params = params
        params["requestId"] = requestId
        // A query that lasts offers its cancellation.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            // Only while this query still runs: a fast one has already answered and cleared runningRequestId.
            guard let self, self.findToken == token, self.runningRequestId == requestId else { return }
            self.hideUndoHint()
            self.cancelButton.isHidden = false
            self.statusBeforeCancel.isActive = true
        }
        selection = (database, collection)
        reloadButton.isEnabled = true
        reloadHistory()
        let started = Date()
        showStatus(String(localized: "lecture…"), ok: true)
        results.showLoading(String(localized: "Lecture…"))
        rpc.request(method: method, params: params) { [weak self] result in
            DispatchQueue.main.async {
                guard let self, self.findToken == token, self.activeId == id else { return }
                self.hideCancel()
                switch result {
                case .success(let value):
                    let documents = documentList(value)
                    let fields = fieldList(value)
                    self.results.rootTitle = collection
                    self.results.show(
                        documents: documents, fields: fields,
                        layout: method == "documents.find" ? Self.layoutKey(id, database, collection) : nil
                    )
                    self.rememberTab(documents: documents, fields: fields, title: collection)
                    self.refreshMap()
                    self.updatePager(shown: documents.count, paging: paging)
                    var shownText = countText(documents.count, one: String(localized: "document"), many: String(localized: "documents"))
                    // An aggregation stops at the Limit field without paging: say when there may be more.
                    if method == "aggregate.run", let limit = params["limit"] as? Int, documents.count >= limit {
                        shownText = String(localized: "\(grouped(documents.count)) premiers documents (Limite) : augmentez la limite pour voir la suite")
                    }
                    if method == "aggregate.run" {
                        self.aggregationEditor?.showResult(shownText, ok: true)
                    }
                    let written = self.statusAfterReload
                    self.statusAfterReload = nil
                    self.showStatus(
                        written ?? shownText,
                        ok: true,
                        elapsed: Date().timeIntervalSince(started)
                    )
                case .failure(let error):
                    self.results.clearLoading()
                    self.statusAfterReload = nil
                    let cancelled: Bool
                    if case .cancelled? = error as? SwiftEngineError { cancelled = true } else { cancelled = false }
                    self.showStatus(error.localizedDescription, ok: cancelled, elapsed: Date().timeIntervalSince(started))
                    if method == "aggregate.run" { self.aggregationEditor?.showResult(error.localizedDescription, ok: cancelled) }
                    self.offerReconnect(after: error, on: id)
                }
            }
        }
    }

    /// The running query's answer will be ignored (another tab, another query): stopped on the server too, silently.
    private func abandonRunningQuery() {
        guard let rpc, let requestId = runningRequestId else { return }
        hideCancel()
        results.clearLoading()
        rpc.request(method: "queries.cancel", params: ["requestId": requestId]) { _ in }
    }

    private func hideUndoHint() {
        undoHintTimer?.invalidate()
        undoHintButton.isHidden = true
    }

    private func hideCancel() {
        runningRequestId = nil
        cancelButton.isHidden = true
        statusBeforeCancel.isActive = false
    }

    /// Ends the running find or aggregation, here at once and on the server.
    @objc func cancelRunningQuery(_ sender: Any?) {
        guard let rpc, let requestId = runningRequestId else { return }
        let token = findToken
        hideCancel()
        results.clearLoading()
        rpc.request(method: "queries.cancel", params: ["requestId": requestId]) { [weak self] result in
            DispatchQueue.main.async {
                guard let self, self.findToken == token else { return }
                if case .success(let value) = result, (value as? [String: Any])?["serverKilled"] as? Bool == false {
                    self.showStatus(String(localized: "requête annulée · arrêt côté serveur impossible"), ok: false)
                } else if case .failure(let error) = result {
                    self.showStatus(error.localizedDescription, ok: false)
                }
            }
        }
    }

    /// Escape cancels the running query.
    override func cancelOperation(_ sender: Any?) {
        if runningRequestId == nil {
            super.cancelOperation(sender)
        } else {
            cancelRunningQuery(sender)
        }
    }

    @objc func deleteRow(_ sender: Any?) {
        guard !results.isSteppedInto else {
            showStatus(String(localized: "remontez au niveau des documents pour supprimer"), ok: false)
            return
        }
        let selected = results.selectedDocuments().compactMap { $0["_id"] }
        if selected.count > 1 {
            // Several documents: one deleteMany on their _id, with the confirmations of a bulk delete.
            guard sessions.first(where: { $0.id == activeId })?.readOnly == false else {
                showStatus(String(localized: "connexion en lecture seule"), ok: false)
                return
            }
            presentBulk(
                update: false, filter: ["_id": ["$in": selected]], filterText: "", count: selected.count, text: "", problem: nil,
                selected: true
            )
            return
        }
        guard let document = results.selectedDocument(), let id = document["_id"] else {
            showStatus(String(localized: "aucune ligne"), ok: false)
            return
        }
        guard let session = sessions.first(where: { $0.id == activeId }), !session.readOnly else {
            showStatus(String(localized: "connexion en lecture seule"), ok: false)
            return
        }
        var lines = [compactJSON(["_id": id])]
        if let selection { lines.insert("\(session.name) › \(selection.database).\(selection.collection)", at: 0) }
        if session.production { lines.insert(String(localized: "Connexion de PRODUCTION."), at: 0) }
        lines.append(String(localized: "Le document est enregistré dans le journal avant d’être supprimé."))
        confirmDestructive(
            String(localized: "Supprimer ce document ?"), detail: lines.joined(separator: "\n"), action: String(localized: "Supprimer")
        ) { [weak self] in
            guard let self, var params = self.contextParams() else { return }
            params["id"] = id
            self.mutate("documents.delete", params)
        }
    }

    /// Opens a copy of the selected document without its `_id`, inserted as a new one.
    /// The text of a document in shell syntax, as the editor shows it: field order and types kept
    /// (NumberLong, 3.0, ISODate, ObjectId…), so that saving it unchanged writes back the same document.
    private func withShellText(of id: Any, omitId: Bool = false, _ done: @escaping (String) -> Void) {
        guard let rpc, var params = contextParams() else { return }
        params["id"] = id
        if omitId { params["omitId"] = true }
        rpc.request(method: "documents.shellText", params: params) { [weak self] result in
            DispatchQueue.main.async {
                switch result {
                case .success(let value):
                    done((value as? [String: Any])?["text"] as? String ?? "{\n}")
                case .failure(let error):
                    self?.showStatus(error.localizedDescription, ok: false)
                }
            }
        }
    }

    /// Where an editor writes: shown at the top of the sheet with the connection's color and PROD badge.
    private func editorContext() -> (favorite: Favorite, database: String, collection: String)? {
        guard let favorite = sessions.first(where: { $0.id == activeId }), let selection else { return nil }
        return (favorite, selection.database, selection.collection)
    }

    /// The editor accepts shell syntax (ObjectId(…), ISODate(…), NumberLong(…), unquoted keys) as well as JSON.
    private static func shellDocumentError(_ text: String) -> String? {
        do {
            _ = try ShellSyntax.parseOrdered(text)
            return nil
        } catch ShellSyntax.Error.syntax(let message, let position) {
            let place = lineColumn(text, position)
            return String(localized: "document illisible : \(message) (ligne \(place.line), colonne \(place.column))")
        } catch {
            return error.localizedDescription
        }
    }

    /// Opens a copy of the selected document without its `_id`, inserted as a new one.
    @objc func duplicateDocument(_ sender: Any?) {
        guard let window, contextParams() != nil else { return }
        guard !results.isSteppedInto, let id = results.selectedDocument()?["_id"] else {
            showStatus(String(localized: "aucune ligne"), ok: false)
            return
        }
        withShellText(of: id, omitId: true) { [weak self] body in
            guard let self else { return }
            self.jsonSheet.show(
                on: window, title: String(localized: "Dupliquer le document"), body: body, commitTitle: String(localized: "Insérer"),
                accepts: { Self.shellDocumentError($0) }, context: self.editorContext()
            ) { [weak self] text in
                guard let self, var params = self.contextParams() else { return }
                params["text"] = text
                self.mutate("documents.insert", params)
            }
        }
    }

    @objc func insertDocument(_ sender: Any?) {
        guard let window, contextParams() != nil else { return }
        jsonSheet.show(
            on: window, title: String(localized: "Nouveau document"), body: "{\n  \n}", commitTitle: String(localized: "Insérer"),
            accepts: { Self.shellDocumentError($0) }, context: editorContext()
        ) { [weak self] text in
            guard let self, var params = self.contextParams() else { return }
            params["text"] = text
            self.mutate("documents.insert", params)
        }
    }

    @objc func editDocument(_ sender: Any?) {
        guard !results.isSteppedInto else {
            showStatus(String(localized: "remontez au niveau des documents pour modifier"), ok: false)
            return
        }
        guard let window,
              let document = results.selectedDocument(),
              let id = document["_id"],
              let database = selection?.database,
              let collection = selection?.collection,
              let connection = activeId else {
            showStatus(String(localized: "aucune ligne"), ok: false)
            return
        }
        // A read-only connection opens the document to read it, without « Mettre à jour ».
        let readOnly = sessions.first { $0.id == connection }?.readOnly ?? true
        withShellText(of: id) { [weak self] body in
            guard let self else { return }
            self.jsonSheet.show(
                on: window,
                title: String(localized: "Document"),
                body: body,
                commitTitle: readOnly ? nil : String(localized: "Mettre à jour"),
                windowed: true,
                accepts: { Self.shellDocumentError($0) },
                context: self.editorContext()
            ) { [weak self] text in
                guard let self else { return }
                var params = self.baseParams(database: database, collection: collection, connection: connection)
                params["id"] = id
                params["text"] = text
                self.mutate("documents.replace", params)
            }
        }
    }

    /// While an explain runs, another click waits for it instead of sending a second one.
    private var explaining = false

    @objc func explainFind(_ sender: Any?) {
        guard !explaining, let rpc, let id = activeId, var params = contextParams() else { return }
        guard let filter = parseFilter() else { return }
        params["filter"] = filter
        params["limit"] = Int(limitField.stringValue) ?? 50
        // The plan of what Run executes: with its sort and projection (a sort can choose another index).
        let sort = optionalJSON(sortField.stringValue, label: String(localized: "tri"))
        let projection = optionalJSON(projectionField.stringValue, label: String(localized: "projection"))
        guard sort.ok, projection.ok else { return }
        if let value = sort.value { params["sort"] = value }
        if let value = projection.value { params["projection"] = value }
        showStatus(String(localized: "explain…"), ok: true)
        let namespace = "\(params["database"] as? String ?? "").\(params["collection"] as? String ?? "")"
        let filterText = filterField.stringValue
        let started = Date()
        explaining = true
        rpc.request(method: "explain.find", params: params) { [weak self] result in
            DispatchQueue.main.async {
                self?.explaining = false
                guard let self, self.activeId == id, let window = self.window else { return }
                switch result {
                case .success(let value):
                    let explain = (value as? [String: Any])?["explain"] as? [String: Any] ?? [:]
                    let summary = ExplainSummary(explain: explain)
                    let headline = ExplainPanelController.headline(summary)
                    self.showStatus(
                        String(localized: "explain · \(headline)"),
                        ok: !summary.collectionScan,
                        elapsed: Date().timeIntervalSince(started)
                    )
                    self.explainPanel?.close()
                    let panel = ExplainPanelController(explain: explain, namespace: namespace, filter: filterText)
                    self.explainPanel = panel
                    panel.window?.center()
                    panel.showWindow(window)
                case .failure(let error):
                    self.showStatus(error.localizedDescription, ok: false, elapsed: Date().timeIntervalSince(started))
                }
            }
        }
    }

    @objc func exportDocuments(_ sender: Any?) {
        guard let rpc, let id = activeId, let window else { return }
        guard let selection else {
            showStatus(String(localized: "aucune collection"), ok: false)
            return
        }
        guard let favorite = sessions.first(where: { $0.id == id }) else { return }
        guard let filter = parseFilter() else { return }
        let projection = optionalJSON(projectionField.stringValue, label: String(localized: "projection"))
        let sort = optionalJSON(sortField.stringValue, label: String(localized: "tri"))
        guard projection.ok, sort.ok else { return }
        var source = ExportSource(
            favorite: favorite, database: selection.database, collections: [selection.collection], wholeDatabase: false
        )
        source.filter = filter
        source.filterText = filterField.stringValue
        source.projection = projection.value
        source.sort = sort.value
        source.selectedIds = results.isSteppedInto ? [] : results.selectedDocuments().compactMap { $0["_id"] }
        source.preferSelection = (sender as? NSMenuItem)?.tag == Self.exportSelectionTag
        startExport(source, rpc: rpc, window: window)
    }

    /// Where the results table keeps a collection's column layout.
    static func layoutKey(_ connection: String, _ database: String, _ collection: String) -> String {
        [connection, database, collection].joined(separator: "\u{1e}")
    }

    /// The tag of « Exporter la sélection… »: the export opens on the selected documents.
    static let exportSelectionTag = 7301

    private func startExport(_ source: ExportSource, rpc: AppEngine, window: NSWindow) {
        guard exporter == nil else {
            showStatus(String(localized: "un export est déjà en cours"), ok: false)
            return
        }
        var source = source
        source.targets = sessions.map { session in store.favorites.first { $0.id == session.id } ?? session }
            .map { favorite in
                var favorite = favorite
                favorite.readOnly = sessions.first { $0.id == favorite.id }?.readOnly ?? favorite.readOnly
                return favorite
            }
        source.knownDatabases = databasesByConnection
        let exporter = ExportController(rpc: rpc, source: source, parent: window)
        exporter.onCopied = { [weak self] connection, database in
            guard let self else { return }
            if self.databasesByConnection[connection]?.contains(database) == false {
                self.databasesByConnection[connection] = nil
                self.reloadSidebar()
                self.listDatabases(connection)
            } else {
                self.sidebar.reloadDatabase(connection: connection, database: database)
            }
        }
        self.exporter = exporter
        exporter.start { [weak self] message, ok in
            self?.exporter = nil
            if let message { self?.showStatus(message, ok: ok) }
        }
    }

    /// Export from the sidebar: a whole collection, or the collections of a database (listed first if needed).
    private func exportFromSidebar(connection id: String, database: String, collection: String?) {
        guard let rpc, let window, let favorite = sessions.first(where: { $0.id == id }) else { return }
        if let collection {
            startExport(ExportSource(favorite: favorite, database: database, collections: [collection], wholeDatabase: false), rpc: rpc, window: window)
            return
        }
        loadCollections(connection: id, database: database) { [weak self] names in
            guard let self, let names else { return }
            guard !names.isEmpty else {
                self.showStatus(String(localized: "aucune collection à exporter"), ok: false)
                return
            }
            self.startExport(ExportSource(favorite: favorite, database: database, collections: names, wholeDatabase: true), rpc: rpc, window: window)
        }
    }

    @objc func analyzeSchema(_ sender: Any?) {
        guard let rpc, let id = activeId, let favorite = sessions.first(where: { $0.id == id }) else { return }
        guard let selection else {
            showStatus(String(localized: "aucune collection"), ok: false)
            return
        }
        showSchemaPanel(rpc: rpc, favorite: favorite, database: selection.database, collection: selection.collection)
    }

    private func showSchemaPanel(rpc: AppEngine, favorite: Favorite, database: String, collection: String) {
        schemaPanel?.close()
        let panel = SchemaPanelController(rpc: rpc, favorite: favorite, database: database, collection: collection)
        schemaPanel = panel
        panel.showWindow(nil)
    }

    @objc func showIndexes(_ sender: Any?) {
        guard let rpc, let id = activeId, let favorite = sessions.first(where: { $0.id == id }) else { return }
        guard let selection else {
            showStatus(String(localized: "aucune collection"), ok: false)
            return
        }
        showIndexPanel(rpc: rpc, favorite: favorite, database: selection.database, collection: selection.collection)
    }

    /// One index panel at a time; a change made in it shows at once in the sidebar's tree.
    private func showIndexPanel(rpc: AppEngine, favorite: Favorite, database: String, collection: String) {
        indexPanel?.close()
        let panel = IndexPanelController(rpc: rpc, favorite: favorite, database: database, collection: collection)
        panel.onChange = { [weak self] in
            self?.sidebar.reloadIndexes(connection: favorite.id, database: database, collection: collection)
        }
        indexPanel = panel
        panel.showWindow(nil)
    }

    private func editValue(id: Any, path: String, value current: Any?) {
        guard let window else { return }
        jsonSheet.show(
            on: window, title: path, body: prettyJSON(current ?? NSNull()), commitTitle: String(localized: "Enregistrer"),
            accepts: { parseJSONValue($0) == nil ? String(localized: "JSON invalide") : nil }, context: editorContext()
        ) { [weak self] text in
            guard let self else { return }
            guard let value = parseJSONValue(text) else {
                self.showStatus(String(localized: "JSON invalide"), ok: false)
                return
            }
            guard var params = self.contextParams() else { return }
            params["id"] = id
            params["set"] = [path: value]
            params["keepNumericTypes"] = true
            self.results.keepNavigationOnNextShow()
            self.mutate("documents.update", params)
        }
    }

    private func mutate(_ method: String, _ params: [String: Any]) {
        guard let rpc, let id = activeId else { return }
        let started = Date()
        rpc.request(method: method, params: params) { [weak self] result in
            DispatchQueue.main.async {
                guard let self else { return }
                guard self.activeId == id else { return self.reportElsewhere(result, connection: id) }
                switch result {
                case .success:
                    self.afterWrite(params)
                    // Other cells edited and not saved yet survive this reload.
                    self.results.keepPendingEditsOnNextShow()
                    if let selection = self.selection {
                        self.runFind(database: selection.database, collection: selection.collection, record: false)
                    }
                case .failure(let error):
                    self.results.refresh()
                    self.showStatus(error.localizedDescription, ok: false, elapsed: Date().timeIntervalSince(started))
                    self.offerReconnect(after: error, on: id)
                }
            }
        }
    }

    /// After a write: the total count and the sidebar figures of that collection are stale; and the way to undo it
    /// is offered right there for 20 s.
    private func afterWrite(_ params: [String: Any]) {
        forgetCount()
        undoHintButton.isHidden = false
        undoHintTimer?.invalidate()
        undoHintTimer = Timer.scheduledTimer(withTimeInterval: 20, repeats: false) { [weak self] _ in
            self?.undoHintButton.isHidden = true
        }
        guard let connection = params["connection"] as? String, let database = params["database"] as? String,
              let collection = params["collection"] as? String else { return }
        loadStats(connection: connection, database: database, collections: [collection])
    }

    /// The outcome of a write that ended after the user moved to another connection: still said, with its connection.
    private func reportElsewhere(_ result: Result<Any, Error>, connection id: String) {
        let name = sessions.first { $0.id == id }?.name ?? id
        switch result {
        case .success:
            showStatus(String(localized: "écriture terminée sur « \(name) »"), ok: true)
        case .failure(let error):
            showStatus(String(localized: "écriture sur « \(name) » en échec : \(error.localizedDescription)"), ok: false)
        }
    }

    /// « Modifier la sélection… » : the bulk update sheet, on the selected documents instead of the filter.
    @objc func editSelection(_ sender: Any?) {
        let ids = results.isSteppedInto ? [] : results.selectedDocuments().compactMap { $0["_id"] }
        guard !ids.isEmpty else {
            showStatus(String(localized: "aucune ligne"), ok: false)
            return
        }
        guard sessions.first(where: { $0.id == activeId })?.readOnly == false else {
            showStatus(String(localized: "connexion en lecture seule"), ok: false)
            return
        }
        presentBulk(
            update: true, filter: ["_id": ["$in": ids]], filterText: "", count: ids.count, text: "{ $set: {  } }", problem: nil, selected: true
        )
    }

    /// A cell edited with several documents selected: the value for all of them (one journaled updateMany),
    /// or for the edited document only.
    private func offerSelectionWrite(_ update: DocumentUpdate, ids: [Any]) {
        guard let window else { return }
        let alert = NSAlert()
        let change = update.set.map { "\($0.key) = \(compactJSON($0.value))" }.sorted().joined(separator: ", ")
        let selectedText = countText(ids.count, one: String(localized: "document sélectionné"), many: String(localized: "documents sélectionnés"))
        alert.messageText = String(localized: "Appliquer à tous les \(selectedText) ?")
        alert.informativeText = String(localized: "\(change)\nLes documents sont enregistrés dans le journal avant l’écriture : l’opération s’annule depuis l’historique des écritures.")
        alert.addButton(withTitle: String(localized: "Appliquer aux \(ids.count) documents")).keyEquivalent = ""
        // Return writes the edited document only: applying to all is a deliberate click.
        alert.addButton(withTitle: String(localized: "Seulement ce document")).keyEquivalent = "\r"
        alert.addButton(withTitle: String(localized: "Annuler"))
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self else { return }
            switch response {
            case .alertFirstButtonReturn:
                let filter: [String: Any] = ["_id": ["$in": ids]]
                if self.sessions.first(where: { $0.id == self.activeId })?.production == true {
                    // Production: the bulk sheet and its database name.
                    DispatchQueue.main.async {
                        self.presentBulk(
                            update: true, filter: filter, filterText: "", count: ids.count,
                            text: "{ $set: \(compactJSON(update.set)) }", problem: nil, selected: true
                        )
                    }
                } else if var params = self.contextParams() {
                    params["filter"] = filter
                    params["update"] = ["$set": update.set]
                    self.sendBulk(update: true, params)
                }
            case .alertSecondButtonReturn:
                self.write(update)
            default:
                self.results.refresh()
            }
        }
    }

    @objc func bulkUpdate(_ sender: Any?) {
        startBulk(update: true)
    }

    @objc func bulkDelete(_ sender: Any?) {
        startBulk(update: false)
    }

    @objc func showWriteHistory(_ sender: Any?) {
        guard let rpc, let id = activeId, let favorite = sessions.first(where: { $0.id == id }) else { return }
        writeHistory?.close()
        let history = WriteHistoryController(rpc: rpc, favorite: favorite, collection: selection)
        history.onRestored = { [weak self] error in
            guard let self, self.activeId == id else { return }
            if let error {
                self.showStatus(error.localizedDescription, ok: false)
                self.offerReconnect(after: error, on: id)
            } else if let selection = self.selection {
                self.runFind(database: selection.database, collection: selection.collection, record: false)
            }
        }
        writeHistory = history
        history.showWindow(nil)
    }

    /// Counts the documents the filter of the tab matches, then asks before writing to all of them.
    private func startBulk(update: Bool) {
        guard selection != nil else {
            showStatus(String(localized: "aucune collection"), ok: false)
            return
        }
        if sessions.first(where: { $0.id == activeId })?.readOnly == true {
            showStatus(String(localized: "connexion en lecture seule"), ok: false)
            return
        }
        guard let filter = parseFilter() else { return }
        let filterText = filterField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        countMatching { [weak self] count in
            guard let self else { return }
            guard count > 0 else {
                self.showStatus(String(localized: "aucun document ne correspond au filtre"), ok: false)
                return
            }
            self.presentBulk(update: update, filter: filter, filterText: filterText, count: count, text: "{ $set: {  } }", problem: nil)
        }
    }

    /// The only place where a bulk write is confirmed, and the only one that sends it.
    /// `selected`: the write targets the selected documents (their `_id`), not the tab's filter.
    private func presentBulk(
        update: Bool, filter: [String: Any], filterText: String, count: Int, text: String, problem: String?, selected: Bool = false
    ) {
        guard let window, let selection else { return }
        let database = selection.database
        let production = sessions.first(where: { $0.id == activeId })?.production == true
        let alert = NSAlert()
        alert.messageText = update ? String(localized: "Mettre à jour en masse") : String(localized: "Supprimer en masse")
        let shownFilter = filterText.isEmpty ? "{}" : filterText
        let matchCount = countText(count, one: String(localized: "document correspond"), many: String(localized: "documents correspondent"))
        var lines = [
            "\(database).\(selection.collection)",
            String(localized: "Filtre : \(shownFilter)"),
            String(localized: "\(matchCount) au filtre."),
        ]
        if selected {
            alert.messageText = update ? String(localized: "Mettre à jour la sélection") : String(localized: "Supprimer la sélection")
            lines = [
                "\(database).\(selection.collection)",
                countText(count, one: String(localized: "document sélectionné"), many: String(localized: "documents sélectionnés")) + ".",
                update
                    ? String(localized: "Les documents sont enregistrés dans le journal avant d’être modifiés.")
                    : String(localized: "Les documents sont enregistrés dans le journal avant d’être supprimés."),
            ]
        }
        if filter.isEmpty {
            lines.append(String(localized: "Le filtre est vide : l’opération s’applique à toute la collection."))
            alert.alertStyle = .critical
        }
        if production {
            lines.append(String(localized: "Production : tapez « \(database) » pour confirmer."))
        }
        alert.informativeText = lines.joined(separator: "\n")
        let actionVerb = update ? String(localized: "Mettre à jour") : String(localized: "Supprimer")
        let actionCount = countText(count, one: String(localized: "document"), many: String(localized: "documents"))
        alert.addButton(withTitle: String(localized: "\(actionVerb) \(actionCount)"))
        if !update { alert.buttons[0].hasDestructiveAction = true }
        alert.addButton(withTitle: String(localized: "Annuler"))
        if filter.isEmpty, !production {
            // The whole collection: Return answers Cancel.
            alert.buttons[0].keyEquivalent = ""
            alert.buttons[1].keyEquivalent = "\r"
        }

        var editor: NSTextView?
        var productionField: NSTextField?
        let productionBlock: CGFloat = production ? 52 : 0
        if update {
            let height: CGFloat = (problem == nil ? 120 : 146) + productionBlock
            let view = NSTextView(frame: NSRect(x: 0, y: 0, width: 440, height: 120))
            view.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
            view.isRichText = false
            view.isAutomaticQuoteSubstitutionEnabled = false
            view.isAutomaticDashSubstitutionEnabled = false
            view.string = text
            let scroll = NSScrollView(frame: NSRect(x: 0, y: productionBlock + (height - productionBlock - 120), width: 440, height: 120))
            scroll.hasVerticalScroller = true
            scroll.borderType = .bezelBorder
            scroll.documentView = view
            let accessory = NSView(frame: NSRect(x: 0, y: 0, width: 440, height: height))
            accessory.addSubview(scroll)
            if let problem {
                let label = NSTextField(labelWithString: problem)
                label.textColor = .systemRed
                label.font = .systemFont(ofSize: 12, weight: .regular)
                label.frame = NSRect(x: 0, y: productionBlock, width: 440, height: 18)
                accessory.addSubview(label)
            }
            if production {
                productionField = addProductionConfirmField(to: accessory, database: database, y: 0)
            }
            alert.accessoryView = accessory
            alert.window.initialFirstResponder = view
            editor = view
        } else if production {
            let accessory = NSView(frame: NSRect(x: 0, y: 0, width: 440, height: productionBlock))
            productionField = addProductionConfirmField(to: accessory, database: database, y: 0)
            alert.accessoryView = accessory
            alert.window.initialFirstResponder = productionField
        }
        if production {
            bulkProductionGate = BulkProductionGate(expected: database, confirmButton: alert.buttons[0])
            productionField?.delegate = bulkProductionGate
        }
        alert.beginSheetModal(for: window) { [weak self] response in
            defer { self?.bulkProductionGate = nil }
            guard response == .alertFirstButtonReturn, let self, var params = self.contextParams() else { return }
            if production, productionField?.stringValue != database { return }
            params["filter"] = filter
            if let editor {
                let edited = editor.string
                let issue: String?
                switch self.parseQueryObject(edited) {
                case .success(let object):
                    if !object.isEmpty, object.keys.allSatisfy({ $0.hasPrefix("$") }) {
                        params["update"] = object
                        issue = nil
                    } else {
                        issue = String(localized: "L’update doit contenir des opérateurs ($set, $unset, $inc…).")
                    }
                case .failure(let error):
                    issue = String(localized: "Update invalide : \(error.message)")
                }
                if let issue {
                    DispatchQueue.main.async {
                        self.presentBulk(
                            update: update, filter: filter, filterText: filterText, count: count, text: edited, problem: issue, selected: selected
                        )
                    }
                    return
                }
            }
            self.sendBulk(update: update, params)
        }
    }

    private func addProductionConfirmField(to accessory: NSView, database: String, y: CGFloat) -> NSTextField {
        let label = NSTextField(labelWithString: String(localized: "Base de données (\(database)) :"))
        label.font = .systemFont(ofSize: 12, weight: .regular)
        label.frame = NSRect(x: 0, y: y + 28, width: 440, height: 16)
        let field = NSTextField(frame: NSRect(x: 0, y: y, width: 440, height: 24))
        field.placeholderString = database
        accessory.addSubview(label)
        accessory.addSubview(field)
        return field
    }

    private func sendBulk(update: Bool, _ params: [String: Any]) {
        guard let rpc, let id = activeId else { return }
        let started = Date()
        showStatus(String(localized: "écriture…"), ok: true)
        rpc.request(method: update ? "documents.updateMany" : "documents.deleteMany", params: params) { [weak self] result in
            DispatchQueue.main.async {
                guard let self else { return }
                guard self.activeId == id else { return self.reportElsewhere(result, connection: id) }
                switch result {
                case .success(let value):
                    self.afterWrite(params)
                    let object = value as? [String: Any]
                    if update {
                        let modified = intValue(object?["modifiedCount"]) ?? 0
                        let matched = intValue(object?["matchedCount"]) ?? 0
                        let modifiedText = countText(modified, one: String(localized: "document modifié"), many: String(localized: "documents modifiés"))
                        let matchedText = countText(matched, one: String(localized: "trouvé"), many: String(localized: "trouvés"))
                        self.statusAfterReload = "\(modifiedText) (\(matchedText))"
                    } else {
                        let deleted = intValue(object?["deletedCount"]) ?? 0
                        self.statusAfterReload = countText(deleted, one: String(localized: "document supprimé"), many: String(localized: "documents supprimés"))
                    }
                    self.resetPage()
                    if let selection = self.selection {
                        self.runFind(database: selection.database, collection: selection.collection, record: false)
                    }
                case .failure(let error):
                    if case .overJournalLimit(let count, let limit)? = error as? SwiftEngineError, params["overrideJournalLimit"] == nil {
                        self.confirmOverJournalLimit(count: count, limit: limit, refusal: error.localizedDescription) {
                            var overridden = params
                            overridden["overrideJournalLimit"] = true
                            self.sendBulk(update: update, overridden)
                        }
                        return
                    }
                    self.showStatus(error.localizedDescription, ok: false, elapsed: Date().timeIntervalSince(started))
                    self.offerReconnect(after: error, on: id)
                }
            }
        }
    }

    /// A refused login is easy to miss in the status line: it gets a dialog, with a way to the connection's sheet.
    private func showCredentialRefusal(_ message: String, favorite: Favorite) {
        guard let window, window.attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "Connexion à « \(favorite.name) » refusée")
        alert.informativeText = message == ErrorMessages.missingPassword
            ? message
            : message + "\n\n" + String(localized: "Vérifiez l’utilisateur, le mot de passe et la base d’authentification (ou la clé SSH) dans la fiche de la connexion.")
        alert.addButton(withTitle: String(localized: "Modifier la connexion"))
        alert.addButton(withTitle: String(localized: "Fermer"))
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn, let self, let window = self.window else { return }
            self.connectionSheet?.present(on: window, select: favorite.id)
        }
    }

    /// Past the cap of the journal the engine refuses to write; only this warning lets the request go again.
    private func confirmOverJournalLimit(count: Int, limit: Int, refusal: String, done: @escaping () -> Void) {
        guard let window else { return }
        showStatus(refusal, ok: false)
        let alert = NSAlert()
        alert.alertStyle = .warning
        let exceedCount = countText(count, one: String(localized: "document dépasse"), many: String(localized: "documents dépassent"))
        alert.messageText = String(localized: "\(exceedCount) le plafond du journal (\(limit))")
        alert.informativeText = String(localized: "Avant l’écriture, l’image de chaque document sera quand même enregistrée dans le journal : cela peut être long et occuper de l’espace disque.")
        alert.addButton(withTitle: String(localized: "Écrire quand même"))
        alert.addButton(withTitle: String(localized: "Annuler"))
        alert.beginSheetModal(for: window) { response in
            if response == .alertFirstButtonReturn { done() }
        }
    }

    // MARK: - Sidebar actions

    private func sideAction(_ action: SideAction, _ node: SideNode) {
        let id = node.connectionId
        let database = node.database ?? node.name
        switch action {
        case .refreshDatabases:
            databasesByConnection[id] = nil
            reloadSidebar()
            listDatabases(id)
        case .editConnection:
            guard let window else { return }
            connectionSheet?.present(on: window, select: id)
        case .exposeToAgents:
            editAgentExposure(id)
        case .exposeDatabase(let expose):
            agentExposeDatabase(id: id, database: database, expose: expose)
        case .exposeCollection(let expose):
            agentExposeCollection(id: id, database: database, collection: node.name, expose: expose)
        case .reconnect:
            reconnect(id)
        case .disconnect:
            moveToTab(of: id, browsing: false)
            focus(id)
            closeSession(nil)
        case .createDatabase:
            askName(
                String(localized: "Nouvelle base sur « \(node.name) »"), initial: "", action: String(localized: "Créer")
            ) { [weak self] name in
                self?.createDatabase(name, connection: id)
            }
        case .createCollection:
            askName(
                String(localized: "Nouvelle collection dans « \(database) »"), initial: "", action: String(localized: "Créer")
            ) { [weak self] name in
                self?.adminWrite("collections.create", ["connection": id, "database": database, "collection": name],
                                 done: String(localized: "collection « \(name) » créée")) {
                    self?.sidebar.reloadDatabase(connection: id, database: database)
                }
            }
        case .dropDatabase:
            guard AppSettings.allowDestructive else {
                showStatus(String(localized: "opération destructive désactivée dans les Réglages"), ok: false)
                return
            }
            confirmByTyping(
                String(localized: "Supprimer la base « \(database) » ?"),
                detail: String(localized: "Toutes ses collections et leurs index sont supprimés. Cette suppression n’est pas journalisée et ne peut pas être annulée."),
                expected: database, connection: id
            ) { [weak self] in
                self?.adminWrite("databases.drop", ["connection": id, "database": database],
                                 done: String(localized: "base « \(database) » supprimée")) {
                    guard let self else { return }
                    self.pendingDatabases[id]?.remove(database)
                    if self.activeId == id, self.selection?.database == database { self.clearResults() }
                    self.databasesByConnection[id] = nil
                    self.listDatabases(id)
                }
            }
        case .open:
            moveToTab(of: id, browsing: true, title: node.name)
            focus(id)
            browseCollection(database: database, collection: node.name)
        case .openInTab:
            openCollectionTab(connection: id, database: database, collection: node.name)
        case .analyzeSchema:
            guard let rpc, let favorite = sessions.first(where: { $0.id == id }) else { return }
            showSchemaPanel(rpc: rpc, favorite: favorite, database: database, collection: node.name)
        case .exportCollection:
            exportFromSidebar(connection: id, database: database, collection: node.name)
        case .exportDatabase:
            exportFromSidebar(connection: id, database: node.name, collection: nil)
        case .showIndexes:
            guard let rpc, let favorite = sessions.first(where: { $0.id == id }) else { return }
            showIndexPanel(rpc: rpc, favorite: favorite, database: database, collection: node.name)
        case .renameCollection:
            askName(
                String(localized: "Renommer « \(node.name) »"), initial: node.name, action: String(localized: "Renommer")
            ) { [weak self] name in
                guard let self, name != node.name else { return }
                let rename: () -> Void = { [weak self] in
                    self?.adminWrite(
                    "collections.rename", ["connection": id, "database": database, "collection": node.name, "name": name],
                    done: String(localized: "collection renommée en « \(name) »")
                ) {
                    guard let self else { return }
                    if self.activeId == id, self.selection?.database == database, self.selection?.collection == node.name {
                        self.browseCollection(database: database, collection: name)
                    }
                    self.sidebar.reloadDatabase(connection: id, database: database)
                }
                }
                guard let session = self.sessions.first(where: { $0.id == id }), session.production else { return rename() }
                // Every application reading the old name breaks: production asks for the database name.
                self.confirmProductionTyping(
                    String(localized: "Renommer « \(node.name) » en « \(name) » sur la PRODUCTION « \(session.name) » ?"),
                    lines: [String(localized: "Les applications qui lisent « \(node.name) » ne la trouveront plus.")],
                    database: database, action: String(localized: "Renommer"), done: rename
                )
            }
        case .openConsole:
            guard let favorite = sessions.first(where: { $0.id == id }) else { return }
            let initial = node.kind == .collection ? "db.\(Self.consoleName(node.name)).find({})" : nil
            showConsole(favorite: favorite, database: database, initial: initial)
        case .importCollection, .importDatabase:
            guard let favorite = sessions.first(where: { $0.id == id }) else { return }
            let collection: String? = action == .importCollection ? node.name : nil
            startImport(ImportTarget(favorite: favorite, database: collection == nil ? node.name : database, collection: collection))
        case .collectionStats:
            showCollectionStats(connection: id, database: database, collection: node.name)
        case .openWithPageSize:
            askName(
                String(localized: "Ouvrir « \(node.name) » avec une taille de page"), initial: String(currentLimit()),
                action: String(localized: "Ouvrir")
            ) { [weak self] text in
                guard let self else { return }
                guard let size = Int(text.trimmingCharacters(in: .whitespaces)), size >= 1 else {
                    self.showStatus(String(localized: "taille de page : un nombre de documents"), ok: false)
                    return
                }
                self.moveToTab(of: id, browsing: true, title: node.name)
                self.focus(id)
                self.browseCollection(database: database, collection: node.name, pageSize: size)
            }
        case .openAggregation:
            moveToTab(of: id, browsing: true, title: node.name)
            focus(id)
            browseCollection(database: database, collection: node.name, pageSize: 50)
            showAggregationEditor(nil)
        case .duplicateCollection:
            askName(
                String(localized: "Dupliquer « \(node.name) » dans « \(database) »"), initial: "\(node.name)_copie",
                action: String(localized: "Dupliquer")
            ) { [weak self] name in
                guard let self, name != node.name, let session = self.sessions.first(where: { $0.id == id }) else { return }
                self.loadCollections(connection: id, database: database) { [weak self] existing in
                    guard let self else { return }
                    guard let existing else {
                        return self.showStatus(String(localized: "impossible de lister les collections de « \(database) »"), ok: false)
                    }
                    guard !existing.contains(name) else {
                        return self.showStatus(String(localized: "« \(name) » existe déjà dans « \(database) » : choisissez un autre nom"), ok: false)
                    }
                    // The same copy as a paste: documents and indexes, with progress and Cancel in the Operations panel.
                    let start: () -> Void = {
                        self.transfers?.enqueue(TransferOperation(
                            sourceConnection: id, sourceDatabase: database, sourceName: session.name,
                            targetConnection: id, targetDatabase: database, targetName: session.name,
                            targetProduction: session.production,
                            plan: [TransferPlanItem(source: node.name, mode: .rename(name), indexes: true, collided: false)]
                        ))
                    }
                    guard session.production else { return start() }
                    self.confirmProductionTyping(
                        String(localized: "Dupliquer « \(node.name) » en « \(name) » sur la PRODUCTION « \(session.name) » ?"),
                        lines: [String(localized: "Une nouvelle collection est créée, avec les index de la source.")],
                        database: database, action: String(localized: "Dupliquer"), done: start
                    )
                }
            }
        case .emptyCollection:
            guard AppSettings.allowDestructive else {
                showStatus(String(localized: "opération destructive désactivée dans les Réglages"), ok: false)
                return
            }
            // The bulk delete of the whole collection: count, journal, and the production confirmation.
            moveToTab(of: id, browsing: true, title: node.name)
            focus(id)
            // At once (no adaptive page size): the bulk delete below must target this collection.
            browseCollection(database: database, collection: node.name, pageSize: 50)
            startBulk(update: false)
        case .refreshCollection:
            sidebar.reloadDatabase(connection: id, database: database)
            if activeId == id, selection?.database == database, selection?.collection == node.name {
                runFind(database: database, collection: node.name, record: false)
            }
        case .refreshAll:
            for session in sessions {
                databasesByConnection[session.id] = nil
            }
            reloadSidebar()
            sessions.forEach { listDatabases($0.id) }
        case .disconnectOthers:
            let others = sessions.filter { $0.id != id }.map(\.id)
            confirmDisconnect(others) { [weak self] in others.forEach { self?.disconnect($0) } }
        case .disconnectAll:
            let all = sessions.map(\.id)
            confirmDisconnect(all) { [weak self] in all.forEach { self?.disconnect($0) } }
        case .setColor(let hex):
            guard var favorite = store.favorites.first(where: { $0.id == id }) else { return }
            favorite.color = hex
            do {
                try store.upsert(favorite, makeLast: false)
            } catch {
                showStatus(error.localizedDescription, ok: false)
            }
            reloadSidebar()
        case .dropCollection:
            guard AppSettings.allowDestructive else {
                showStatus(String(localized: "opération destructive désactivée dans les Réglages"), ok: false)
                return
            }
            confirmByTyping(
                String(localized: "Supprimer la collection « \(node.name) » ?"),
                detail: String(localized: "Ses documents et ses index sont supprimés. Cette suppression n’est pas journalisée et ne peut pas être annulée."),
                expected: node.name, connection: id
            ) { [weak self] in
                self?.adminWrite(
                    "collections.drop", ["connection": id, "database": database, "collection": node.name],
                    done: String(localized: "collection « \(node.name) » supprimée")
                ) {
                    guard let self else { return }
                    if self.activeId == id, self.selection?.database == database, self.selection?.collection == node.name {
                        self.clearResults()
                    }
                    self.sidebar.reloadDatabase(connection: id, database: database)
                }
            }
        }
    }

    private var importer: ImportController?
    private var consoles: [ConsoleController] = []

    /// A collection name as the console writes it: `db.name`, or `db["odd-name"]`.
    private static func consoleName(_ name: String) -> String {
        let plain = name.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "$" } && !(name.first?.isNumber ?? true)
        return plain ? name : "[" + compactJSON(name) + "]"
    }

    /// The console on the open connection: the database on screen, prefilled with a find on its collection.
    @objc func openConsole(_ sender: Any?) {
        guard let id = activeId, let favorite = sessions.first(where: { $0.id == id }) else {
            showStatus(String(localized: "aucune connexion"), ok: false)
            return
        }
        let database = selection?.database ?? databasesByConnection[id]?.first ?? "test"
        let initial = selection.map { "db.\(Self.consoleName($0.collection)).find({})" }
        showConsole(favorite: favorite, database: database, initial: initial)
    }

    private func showConsole(favorite: Favorite, database: String, initial: String?) {
        guard let rpc else { return }
        let console = ConsoleController(rpc: rpc, favorite: favorite, database: database, initial: initial)
        console.onClose = { [weak self, weak console] in self?.consoles.removeAll { $0 === console } }
        console.onWrote = { [weak self] database, collection in
            guard let self else { return }
            self.sidebar.reloadDatabase(connection: favorite.id, database: database)
            if self.activeId == favorite.id, self.selection?.database == database, self.selection?.collection == collection {
                self.runFind(database: database, collection: collection, record: false)
            }
        }
        console.onOpenInTableSkipping = { [weak self] database, collection, query, skip in
            guard let self else { return }
            self.window?.makeKeyAndOrderFront(nil)
            self.focus(favorite.id)
            // A tab of its own: the query of the tab on screen is not replaced.
            self.storeFields()
            var tab = ResultTab(title: collection)
            tab.connectionId = favorite.id
            tab.database = database
            tab.collection = collection
            tab.pinned = true
            self.tabs.append(tab)
            self.tabIndex = self.tabs.count - 1
            self.showCurrentTab()
            self.selection = (database, collection)
            self.queryFields.write(query)
            if query.limit == nil { self.limitField.stringValue = "50" }
            self.queryBuilder.load(text: self.filterField.stringValue)
            self.resetPage()
            // The console's .skip(n): the table starts there.
            if skip > 0 { self.pageStart = skip }
            self.runFind(database: database, collection: collection, record: true)
        }
        consoles.append(console)
        console.window?.center()
        console.showWindow(nil)
    }

    private func startImport(_ target: ImportTarget) {
        guard let rpc, let window else { return }
        guard importer == nil else {
            showStatus(String(localized: "un import est déjà en cours"), ok: false)
            return
        }
        guard !target.favorite.readOnly else {
            showStatus(String(localized: "connexion en lecture seule"), ok: false)
            return
        }
        let importer = ImportController(rpc: rpc, target: target, parent: window)
        importer.onImported = { [weak self] connection, database, collection in
            guard let self else { return }
            self.sidebar.reloadDatabase(connection: connection, database: database)
            if self.activeId == connection, self.selection?.database == database, self.selection?.collection == collection {
                self.runFind(database: database, collection: collection, record: false)
            }
        }
        self.importer = importer
        importer.start { [weak self] message, ok in
            self?.importer = nil
            if let message { self?.showStatus(message, ok: ok) }
        }
    }

    /// « Statistiques de la collection… » : the figures of `collStats`, read only.
    private func showCollectionStats(connection id: String, database: String, collection: String) {
        guard let rpc else { return }
        rpc.request(method: "collections.stats", params: ["connection": id, "database": database, "collections": [collection]]) { [weak self] result in
            DispatchQueue.main.async {
                guard let self, let window = self.window else { return }
                switch result {
                case .success(let value):
                    let figures = ((value as? [String: Any])?["stats"] as? [String: [String: Double]])?[collection] ?? [:]
                    let alert = NSAlert()
                    alert.messageText = String(localized: "Statistiques de « \(database).\(collection) »")
                    alert.informativeText = SidebarView.statsText(name: collection, figures)
                        .split(separator: "\n").dropFirst().joined(separator: "\n")
                    alert.addButton(withTitle: String(localized: "OK"))
                    alert.beginSheetModal(for: window)
                case .failure(let error):
                    self.showStatus(error.localizedDescription, ok: false)
                }
            }
        }
    }

    private func reconnect(_ id: String) {
        guard let rpc else { return }
        showStatus(String(localized: "reconnexion…"), ok: true)
        rpc.request(method: "connections.reconnect", params: ["connection": id]) { [weak self] result in
            DispatchQueue.main.async {
                guard let self else { return }
                switch result {
                case .success:
                    self.databasesByConnection[id] = nil
                    self.reloadSidebar()
                    self.listDatabases(id)
                    let name = self.sessions.first { $0.id == id }?.name ?? id
                    self.showStatus(String(localized: "« \(name) » reconnectée"), ok: true)
                case .failure(let error):
                    self.showStatus(error.localizedDescription, ok: false)
                }
            }
        }
    }

    private func loadStats(connection id: String, database: String, collections: [String]) {
        guard let rpc, !collections.isEmpty else { return }
        rpc.request(method: "collections.stats", params: ["connection": id, "database": database, "collections": collections]) { [weak self] result in
            guard case .success(let value) = result,
                  let stats = (value as? [String: Any])?["stats"] as? [String: [String: Double]] else { return }
            DispatchQueue.main.async {
                self?.sidebar.setStats(connection: id, database: database, stats: stats)
            }
        }
    }

    /// A write on a database or a collection itself: its result is shown in the status, then `then` runs.
    private func adminWrite(_ method: String, _ params: [String: Any], done message: String, then: @escaping () -> Void) {
        guard let rpc else { return }
        rpc.request(method: method, params: params) { [weak self] result in
            DispatchQueue.main.async {
                guard let self else { return }
                switch result {
                case .success:
                    self.showStatus(message, ok: true)
                    then()
                case .failure(let error):
                    self.showStatus(error.localizedDescription, ok: false)
                }
            }
        }
    }

    // MARK: - Paste collections

    /// ⌘V in the sidebar: the copied collections into `database`, asking for each name already taken, then the
    /// typed database name when the target is production; the copy runs in the Operations panel.
    private func pasteCollections(into connection: String, database: String) {
        guard let clip = CollectionClipboard.read() else { return NSSound.beep() }
        guard let source = sessions.first(where: { $0.id == clip.connection }) else {
            showStatus(String(localized: "la connexion des collections copiées n’est plus ouverte"), ok: false)
            return
        }
        guard let target = sessions.first(where: { $0.id == connection }) else { return }
        guard !target.readOnly else {
            showStatus(String(localized: "« \(target.name) » est en lecture seule"), ok: false)
            return
        }
        showStatus(String(localized: "lecture des collections de « \(database) »…"), ok: true)
        loadCollections(connection: connection, database: database) { [weak self] existing in
            guard let self else { return }
            guard let existing else {
                self.showStatus(String(localized: "impossible de lister les collections de « \(database) »"), ok: false)
                return
            }
            let sameDatabase = clip.connection == connection && clip.database == database
            self.planPaste(clip, source: source, target: target, database: database, existing: Set(existing), sameDatabase: sameDatabase) { plan in
                guard let plan, plan.contains(where: { $0.mode != .skip }) else {
                    self.showStatus(String(localized: "rien à coller"), ok: true)
                    return
                }
                let start = {
                    let operation = TransferOperation(
                        sourceConnection: source.id, sourceDatabase: clip.database, sourceName: source.name,
                        targetConnection: target.id, targetDatabase: database, targetName: target.name,
                        targetProduction: target.production, plan: plan
                    )
                    self.transfers?.enqueue(operation)
                }
                if target.production {
                    self.confirmProductionPaste(plan, target: target, database: database, done: start)
                } else {
                    start()
                }
            }
        }
    }

    /// One plan item per copied collection; a sheet for each name already in the target, unless an earlier answer
    /// was applied to the following ones.
    private func planPaste(
        _ clip: CollectionClipboard, source: Favorite, target: Favorite, database: String, existing: Set<String>,
        sameDatabase: Bool, done: @escaping ([TransferPlanItem]?) -> Void
    ) {
        var plan: [TransferPlanItem] = []
        var taken = existing
        var remembered: CollisionSheet.Answer?
        let collisions = clip.collections.filter { existing.contains($0) }
        var asked = 0

        func freshName(_ name: String) -> String {
            var candidate = "\(name)_copie"
            var counter = 2
            while taken.contains(candidate) {
                candidate = "\(name)_copie\(counter)"
                counter += 1
            }
            return candidate
        }
        func apply(_ answer: CollisionSheet.Answer, to name: String) -> TransferPlanItem {
            var mode = answer.mode
            if case .rename = mode, remembered != nil, asked > 0 { mode = .rename(freshName(name)) }
            // Appending or replacing a collection with itself is not a copy: another name instead.
            if sameDatabase, mode != .skip, !isRename(mode) { mode = .rename(freshName(name)) }
            if case .rename(let newName) = mode { taken.insert(newName) }
            return TransferPlanItem(source: name, mode: mode, indexes: answer.indexes, collided: true)
        }
        func isRename(_ mode: TransferPlanItem.Mode) -> Bool {
            if case .rename = mode { return true }
            return false
        }
        func step(_ index: Int) {
            guard index < clip.collections.count else { return done(plan) }
            let name = clip.collections[index]
            guard existing.contains(name) else {
                taken.insert(name)
                plan.append(TransferPlanItem(source: name, mode: .append(replaceDocuments: false), indexes: true, collided: false))
                return step(index + 1)
            }
            if let remembered {
                plan.append(apply(remembered, to: name))
                return step(index + 1)
            }
            guard let window else { return done(nil) }
            let sheet = CollisionSheet(
                source: name, from: source, sourceDatabase: clip.database, to: target, targetDatabase: database,
                sameCollection: sameDatabase,
                remaining: collisions.count - asked - 1, suggestedName: freshName(name), taken: taken
            )
            sheet.begin(on: window) { answer in
                guard let answer else { return done(nil) }
                plan.append(apply(answer, to: name))
                asked += 1
                if answer.applyToAll { remembered = answer }
                DispatchQueue.main.async { step(index + 1) }
            }
        }
        step(0)
    }

    /// Writing into production: what will be written, then the database name typed, as for any bulk write there.
    private func confirmProductionPaste(_ plan: [TransferPlanItem], target: Favorite, database: String, done: @escaping () -> Void) {
        let copied = plan.filter { $0.mode != .skip }
        let alert = NSAlert()
        alert.messageText = copied.count == 1
            ? String(localized: "Copier 1 collection vers la PRODUCTION « \(target.name) » ?")
            : String(localized: "Copier \(copied.count) collections vers la PRODUCTION « \(target.name) » ?")
        var lines = copied.prefix(12).map { "• \($0.source) → \(database).\($0.target) : \($0.modeText)" }
        if copied.count > 12 { lines.append(String(localized: "• et \(copied.count - 12) autres")) }
        if copied.contains(where: { $0.mode == .append(replaceDocuments: true) }) {
            lines.append("")
            lines.append(String(localized: "Les documents remplacés sont d’abord copiés dans le journal, restaurables depuis l’historique."))
        }
        let dropped = copied.filter { $0.mode == .replaceCollection }.count
        if dropped > 0 {
            lines.append("")
            lines.append(dropped == 1
                ? String(localized: "1 collection de production sera supprimée puis recopiée, sans journal.")
                : String(localized: "\(dropped) collections de production seront supprimées puis recopiées, sans journal."))
        }
        confirmProductionTyping(alert.messageText, lines: lines, database: database, action: String(localized: "Copier en production"), done: done)
    }

    /// Any write into production: what will be written, then the database name typed before the button wakes up.
    private func confirmProductionTyping(
        _ title: String, lines: [String], database: String, action: String, done: @escaping () -> Void
    ) {
        guard let window else { return }
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = title
        alert.informativeText = (lines + ["", String(localized: "Production : tapez « \(database) » pour confirmer.")]).joined(separator: "\n")
        let field = NSTextField(string: "")
        field.placeholderString = database
        field.setAccessibilityLabel(String(localized: "Nom de la base"))
        field.frame = NSRect(x: 0, y: 0, width: 280, height: 22)
        alert.accessoryView = field
        let button = alert.addButton(withTitle: action)
        button.hasDestructiveAction = true
        button.isEnabled = false
        alert.addButton(withTitle: String(localized: "Annuler"))
        alert.window.initialFirstResponder = field
        let observer = NotificationCenter.default.addObserver(
            forName: NSControl.textDidChangeNotification, object: field, queue: .main
        ) { _ in
            button.isEnabled = field.stringValue == database
        }
        alert.beginSheetModal(for: window) { response in
            NotificationCenter.default.removeObserver(observer)
            if response == .alertFirstButtonReturn, field.stringValue == database { done() }
        }
    }

    /// Shows an empty database under the connection, at once: MongoDB creates it with its first collection
    /// (« Nouvelle collection… », a paste, an import). Until then it lives only in Lucarne, for the session.
    private func createDatabase(_ name: String, connection id: String) {
        if let problem = Self.databaseNameProblem(name) {
            showStatus(problem, ok: false)
            return
        }
        let listed = databasesByConnection[id] ?? []
        if let existing = listed.first(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) {
            showStatus(String(localized: "la base « \(existing) » existe déjà"), ok: false)
            sidebar.reveal(connection: id, database: existing)
            return
        }
        pendingDatabases[id, default: []].insert(name)
        guard databasesByConnection[id] != nil else {
            // Still being listed: the list adds it when it comes.
            listDatabases(id)
            return
        }
        databasesByConnection[id] = listed + [name]
        reloadSidebar()
        sidebar.reveal(connection: id, database: name)
        showStatus(
            String(localized: "base « \(name) » prête : MongoDB l’enregistre avec sa première collection"), ok: true
        )
    }

    /// What MongoDB refuses in a database name, said before it refuses it.
    static func databaseNameProblem(_ name: String) -> String? {
        let forbidden = CharacterSet(charactersIn: "/\\. \"$*<>:|?")
        if name.unicodeScalars.contains(where: forbidden.contains) {
            return String(localized: "nom de base invalide : ni espace ni / \\ . \" $ * < > : | ?")
        }
        if name.utf8.count > 63 {
            return String(localized: "nom de base trop long (63 octets au plus)")
        }
        return nil
    }

    private func askName(_ title: String, initial: String, action: String, done: @escaping (String) -> Void) {
        guard let window else { return }
        let alert = NSAlert()
        alert.messageText = title
        let field = NSTextField(string: initial)
        field.frame = NSRect(x: 0, y: 0, width: 280, height: 22)
        alert.accessoryView = field
        alert.addButton(withTitle: action)
        alert.addButton(withTitle: String(localized: "Annuler"))
        alert.window.initialFirstResponder = field
        alert.beginSheetModal(for: window) { response in
            let name = field.stringValue.trimmingCharacters(in: .whitespaces)
            if response == .alertFirstButtonReturn, !name.isEmpty { done(name) }
        }
    }

    /// For what cannot be undone: the button stays off until the name is typed, as on GitHub.
    private func confirmByTyping(
        _ title: String, detail: String, expected: String, connection: String, done: @escaping () -> Void
    ) {
        guard let window else { return }
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = title
        var text = detail
        if sessions.first(where: { $0.id == connection })?.production == true {
            text = String(localized: "Connexion de PRODUCTION.") + " " + text
        }
        alert.informativeText = text + "\n\n" + String(localized: "Tapez « \(expected) » pour confirmer.")
        let field = NSTextField(string: "")
        field.placeholderString = expected
        field.frame = NSRect(x: 0, y: 0, width: 280, height: 22)
        alert.accessoryView = field
        let button = alert.addButton(withTitle: String(localized: "Supprimer"))
        button.hasDestructiveAction = true
        button.isEnabled = false
        alert.addButton(withTitle: String(localized: "Annuler"))
        alert.window.initialFirstResponder = field
        let observer = NotificationCenter.default.addObserver(
            forName: NSControl.textDidChangeNotification, object: field, queue: .main
        ) { _ in
            button.isEnabled = field.stringValue == expected
        }
        alert.beginSheetModal(for: window) { response in
            NotificationCenter.default.removeObserver(observer)
            if response == .alertFirstButtonReturn, field.stringValue == expected { done() }
        }
    }

    /// A destructive question: the button is red and Return answers Cancel, so a stray Return deletes nothing.
    private func confirmDestructive(_ message: String, detail: String, action: String, done: @escaping () -> Void) {
        guard let window else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = message
        alert.informativeText = detail
        let button = alert.addButton(withTitle: action)
        button.hasDestructiveAction = true
        button.keyEquivalent = ""
        let cancel = alert.addButton(withTitle: String(localized: "Annuler"))
        cancel.keyEquivalent = "\r"
        alert.beginSheetModal(for: window) { response in
            if response == .alertFirstButtonReturn { done() }
        }
    }

    private func confirm(_ message: String, action: String, done: @escaping () -> Void) {
        guard let window else { return }
        let alert = NSAlert()
        alert.messageText = message
        alert.addButton(withTitle: action)
        alert.addButton(withTitle: String(localized: "Annuler"))
        alert.beginSheetModal(for: window) { response in
            if response == .alertFirstButtonReturn { done() }
        }
    }

    private func contextParams() -> [String: Any]? {
        guard let id = activeId, let selection else { return nil }
        return baseParams(database: selection.database, collection: selection.collection, connection: id)
    }

    private func baseParams(database: String, collection: String, connection: String? = nil) -> [String: Any] {
        [
            "connection": connection ?? activeId ?? "",
            "database": database,
            "collection": collection,
        ]
    }

    /// Projection and sort, whose key order matters: shell syntax (a superset of JSON), keys kept in order.
    private func optionalJSON(_ text: String, label: String) -> (ok: Bool, value: OrderedObject?) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return (true, nil) }
        // The field the text came from, to outline it.
        let field = [projectionField, sortField].first { $0.stringValue == text }
        do {
            return (true, try ShellSyntax.parseOrdered(trimmed))
        } catch ShellSyntax.Error.syntax(let message, let position) {
            let place = Self.lineColumn(trimmed, position)
            let text = String(localized: "\(label) invalide : \(message) (ligne \(place.line), colonne \(place.column))")
            if let field { markFieldError(field, text) } else { showStatus(text, ok: false) }
        } catch {
            let text = String(localized: "\(label) invalide : \(error.localizedDescription)")
            if let field { markFieldError(field, text) } else { showStatus(text, ok: false) }
        }
        return (false, nil)
    }

    /// A character offset as line and column, both from 1, as an editor shows them.
    static func lineColumn(_ text: String, _ offset: Int) -> (line: Int, column: Int) {
        var line = 1, column = 1
        for (index, character) in text.enumerated() {
            if index >= offset { break }
            if character.isNewline { line += 1; column = 1 } else { column += 1 }
        }
        return (line, column)
    }

    private func parsePipelineField() -> [Any]? {
        switch parsePipeline(pipelineField.stringValue) {
        case .success(let stages):
            return stages
        case .failure(let error):
            markFieldError(pipelineField, String(localized: "pipeline invalide : \(error.message)"))
            aggregationEditor?.showResult(error.message, ok: false)
            return nil
        }
    }

    /// Filter, projection and sort: strict JSON first, then shell syntax (a bare ObjectId becomes `{_id: …}`).
    private func parseQueryObject(_ text: String) -> Result<[String: Any], QuerySyntaxError> {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let isBareHex = trimmed.count == 24 && trimmed.allSatisfy(\.isHexDigit)
        do {
            if isBareHex { return .success(try ShellSyntax.parse("ObjectId(\"\(trimmed)\")")) }
            // Ordered parsing: a sub-document compared by equality ({mid: {z: 1, a: 2}}) keeps its key order,
            // which MongoDB compares; a dictionary would sort the keys and match nothing.
            let ordered = try ShellSyntax.parseOrdered(trimmed.isEmpty ? "{}" : trimmed)
            var object: [String: Any] = [:]
            for (key, value) in ordered.pairs { object[key] = value }
            return .success(object)
        } catch ShellSyntax.Error.syntax(let message, let position) {
            return .failure(QuerySyntaxError(message: String(localized: "\(message) (position \(position))")))
        } catch {
            return .failure(QuerySyntaxError(message: error.localizedDescription))
        }
    }

    private func parseFilter() -> [String: Any]? {
        let text = filterField.stringValue
        switch parseQueryObject(QueryFields.meteorIdFilter(text) ?? text) {
        case .success(let object):
            return object
        case .failure(let error):
            markFieldError(filterField, String(localized: "filtre invalide : \(error.message)"))
            return nil
        }
    }

    private func remember(kind: String, database: String, collection: String) {
        queryLog.remember(SavedQuery(
            kind: kind,
            connection: activeId ?? "",
            database: database,
            collection: collection,
            filter: filterField.stringValue,
            projection: projectionField.stringValue,
            sort: sortField.stringValue,
            limit: limitField.stringValue,
            pipeline: pipelineField.stringValue
        ))
        reloadHistory()
    }

    @objc func saveQueryAs(_ sender: Any?) {
        guard let connection = activeId, let selection else {
            showStatus(String(localized: "aucune collection"), ok: false)
            return
        }
        let alert = NSAlert()
        alert.messageText = String(localized: "Enregistrer la requête")
        alert.informativeText = "\(selection.database).\(selection.collection)"
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        field.placeholderString = String(localized: "Nom")
        field.setAccessibilityLabel(String(localized: "Nom de la requête"))
        alert.accessoryView = field
        let saveButton = alert.addButton(withTitle: String(localized: "Enregistrer"))
        saveButton.isEnabled = false
        alert.addButton(withTitle: String(localized: "Annuler"))
        alert.window.initialFirstResponder = field
        let observer = NotificationCenter.default.addObserver(
            forName: NSControl.textDidChangeNotification, object: field, queue: .main
        ) { _ in
            saveButton.isEnabled = !field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        guard let window else { return }
        alert.beginSheetModal(for: window) { [weak self] response in
            NotificationCenter.default.removeObserver(observer)
            guard response == .alertFirstButtonReturn, let self else { return }
            let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { return }
            let pipeline = self.pipelineField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            let kind = pipeline.isEmpty ? "find" : "aggregate"
            self.queryLog.saveNamed(
                SavedQuery(
                    kind: kind,
                    connection: connection,
                    database: selection.database,
                    collection: selection.collection,
                    filter: self.filterField.stringValue,
                    projection: self.projectionField.stringValue,
                    sort: self.sortField.stringValue,
                    limit: self.limitField.stringValue,
                    pipeline: self.pipelineField.stringValue
                ),
                name: name
            )
            self.reloadHistory()
            self.showStatus(String(localized: "requête « \(name) » enregistrée"), ok: true)
        }
    }

    /// The filter, projection and sort on screen become what the collection opens with, here and in new tabs.
    @objc func setDefaultQuery(_ sender: Any?) {
        historyPopup.selectItem(at: 0)
        guard let connection = activeId, let selection else {
            showStatus(String(localized: "aucune collection"), ok: false)
            return
        }
        guard parseFilter() != nil,
              optionalJSON(projectionField.stringValue, label: String(localized: "projection")).ok,
              optionalJSON(sortField.stringValue, label: String(localized: "tri")).ok else { return }
        let query = DefaultQuery(filter: filterField.stringValue, projection: projectionField.stringValue, sort: sortField.stringValue)
        guard !query.isEmpty else {
            clearDefaultQuery(sender)
            return
        }
        defaultQueries.set(query, connection: connection, database: selection.database, collection: selection.collection)
        reloadHistory()
        showStatus(String(localized: "« \(selection.collection) » s’ouvrira désormais avec cette requête"), ok: true)
    }

    @objc func clearDefaultQuery(_ sender: Any?) {
        historyPopup.selectItem(at: 0)
        guard let connection = activeId, let selection else { return }
        defaultQueries.set(nil, connection: connection, database: selection.database, collection: selection.collection)
        reloadHistory()
        showStatus(String(localized: "« \(selection.collection) » s’ouvrira sans filtre ni tri"), ok: true)
    }

    private var currentDefaultQuery: DefaultQuery? {
        guard let connection = activeId, let selection else { return nil }
        return defaultQueries.query(connection: connection, database: selection.database, collection: selection.collection)
    }

    /// Empties the current tab (its collection or database was dropped); the other tabs stay as they are.
    private func clearResults() {
        selection = nil
        reloadButton.isEnabled = false
        results.show(documents: [])
        if tabs.indices.contains(tabIndex) {
            var blank = ResultTab()
            blank.connectionId = tabs[tabIndex].connectionId
            tabs[tabIndex] = blank
        } else {
            tabs = [ResultTab()]
            tabIndex = 0
        }
        syncViewMode()
        setFilter("{}")
        projectionField.stringValue = ""
        sortField.stringValue = ""
        limitField.stringValue = "50"
        pipelineField.stringValue = ""
        syncAggregationEditor()
        resetPage()
        selectionLabel.stringValue = ""
        updatePager(shown: 0, paging: false)
        reloadTabs()
        reloadHistory()
    }

    private func storeFields() {
        guard tabs.indices.contains(tabIndex) else { return }
        tabs[tabIndex].connectionId = activeId
        tabs[tabIndex].filter = filterField.stringValue
        tabs[tabIndex].projection = projectionField.stringValue
        tabs[tabIndex].sort = sortField.stringValue
        tabs[tabIndex].limit = limitField.stringValue
        tabs[tabIndex].pipeline = pipelineField.stringValue
        tabs[tabIndex].database = selection?.database
        tabs[tabIndex].collection = selection?.collection
        tabs[tabIndex].documents = results.snapshot()
        tabs[tabIndex].fields = results.fields
        tabs[tabIndex].page = page
    }

    private func rememberTab(documents: [[String: Any]], fields: [String], title: String) {
        guard tabs.indices.contains(tabIndex) else { return }
        tabs[tabIndex].documents = documents
        tabs[tabIndex].fields = fields
        tabs[tabIndex].title = title
        tabs[tabIndex].connectionId = activeId
        tabs[tabIndex].database = selection?.database
        tabs[tabIndex].collection = selection?.collection
        tabs[tabIndex].filter = filterField.stringValue
        tabs[tabIndex].projection = projectionField.stringValue
        tabs[tabIndex].sort = sortField.stringValue
        tabs[tabIndex].limit = limitField.stringValue
        tabs[tabIndex].pipeline = pipelineField.stringValue
        tabs[tabIndex].page = page
        reloadTabs()
    }

    private func showCurrentTab() {
        abandonRunningQuery()
        guard tabs.indices.contains(tabIndex) else { return }
        findToken += 1
        let tab = tabs[tabIndex]
        if let connection = tab.connectionId, connection != activeId, sessions.contains(where: { $0.id == connection }) {
            activeId = connection
            applyChrome()
            if databasesByConnection[connection] == nil { listDatabases(connection) }
            reloadSidebar()
        }
        setFilter(tab.filter)
        projectionField.stringValue = tab.projection
        sortField.stringValue = tab.sort
        limitField.stringValue = tab.limit
        pipelineField.stringValue = tab.pipeline
        syncAggregationEditor()
        updatePipelineRow()
        if let database = tab.database, let collection = tab.collection {
            selection = (database, collection)
            reloadButton.isEnabled = true
        } else {
            // An empty tab must not keep the collection of the tab before, maybe of another connection.
            selection = nil
            reloadButton.isEnabled = false
        }
        page = max(1, tab.page)
        forgetCount()
        results.rootTitle = tab.collection ?? tab.title
        syncViewMode()
        results.show(
            documents: tab.documents, fields: tab.fields,
            layout: tab.connectionId.flatMap { id in
                tab.database.flatMap { database in tab.collection.map { Self.layoutKey(id, database, $0) } }
            }
        )
        updatePager(shown: tab.documents.count, paging: tab.database != nil)
        reloadTabs()
        reloadHistory()
    }

    @objc private func historyChosen(_ sender: Any?) {
        guard proceedDroppingEdits({ [weak self] in self?.historyChosen(sender) }) else { return }
        guard !suppressChrome else { return }
        guard let index = historyPopup.selectedItem?.representedObject as? Int, historyMenuQueries.indices.contains(index) else { return }
        let query = historyMenuQueries[index]
        historyPopup.selectItem(at: 0)
        registerFieldsUndo(String(localized: "Requête récente"))
        setFilter(query.filter)
        projectionField.stringValue = query.projection
        sortField.stringValue = query.sort
        limitField.stringValue = query.limit
        pipelineField.stringValue = query.pipeline
        syncAggregationEditor()
        updatePipelineRow()
        // A query of the same collection elsewhere runs here, on the collection open now.
        let database = selection?.database ?? query.database
        let collection = selection?.collection ?? query.collection
        guard !database.isEmpty, !collection.isEmpty else { return }
        resetPage()
        if query.kind == "aggregate" {
            runAggregate(database: database, collection: collection, record: true)
        } else {
            runFind(database: database, collection: collection, record: true)
        }
    }

    /// ⌘Z puts back the four query fields and the pipeline as they were before a recent query replaced them.
    private func registerFieldsUndo(_ name: String) {
        let before = (filterField.stringValue, projectionField.stringValue, sortField.stringValue, limitField.stringValue, pipelineField.stringValue)
        window?.undoManager?.registerUndo(withTarget: self) { target in
            target.setFilter(before.0)
            target.projectionField.stringValue = before.1
            target.sortField.stringValue = before.2
            target.limitField.stringValue = before.3
            target.pipelineField.stringValue = before.4
            target.syncAggregationEditor()
            target.updatePipelineRow()
            target.showStatus(String(localized: "requête précédente rétablie"), ok: true)
        }
        window?.undoManager?.setActionName(name)
    }

    private func reloadHistory() {
        suppressChrome = true
        historyPopup.removeAllItems()
        historyPopup.addItem(withTitle: String(localized: "Récents"))
        historyMenuQueries = []
        if let connection = activeId, let selection {
            let scoped = queryLog.scoped(
                connection: connection,
                database: selection.database,
                collection: selection.collection
            )
            let named = scoped.filter { !($0.name?.isEmpty ?? true) }
            let recent = scoped.filter { $0.name?.isEmpty ?? true }
            let elsewhere = queryLog.sameName(connection: connection, database: selection.database, collection: selection.collection)
            func add(_ query: SavedQuery, title: String, place: String? = nil) {
                historyMenuQueries.append(query)
                let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                if let place {
                    let text = NSMutableAttributedString(string: title, attributes: [.font: NSFont.menuFont(ofSize: 0)])
                    text.append(NSAttributedString(string: "   " + place, attributes: [
                        .font: NSFont.menuFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor,
                    ]))
                    item.attributedTitle = text
                }
                item.representedObject = historyMenuQueries.count - 1
                historyPopup.menu?.addItem(item)
            }
            func detail(_ query: SavedQuery) -> String {
                String((query.kind == "aggregate" ? query.pipeline : query.filter).prefix(80))
            }
            if let preset = defaultQueries.query(connection: connection, database: selection.database, collection: selection.collection) {
                historyPopup.menu?.addItem(.sectionHeader(title: String(localized: "Par défaut")))
                let query = SavedQuery(
                    kind: "find", connection: connection, database: selection.database, collection: selection.collection,
                    filter: preset.filter, projection: preset.projection, sort: preset.sort, limit: limitField.stringValue, pipeline: ""
                )
                add(query, title: Self.defaultQueryTitle(preset))
            }
            if !named.isEmpty { historyPopup.menu?.addItem(.sectionHeader(title: String(localized: "Enregistrées"))) }
            for query in named { add(query, title: query.name ?? "") }
            if !recent.isEmpty { historyPopup.menu?.addItem(.sectionHeader(title: String(localized: "Récentes sur cette collection"))) }
            for query in recent { add(query, title: detail(query)) }
            if !elsewhere.isEmpty {
                historyPopup.menu?.addItem(.sectionHeader(title: String(localized: "« \(selection.collection) » dans d’autres bases")))
            }
            for query in elsewhere.prefix(30) {
                let connectionName = sessions.first { $0.id == query.connection }?.name
                    ?? store.favorites.first { $0.id == query.connection }?.name
                let place = [connectionName, query.database].compactMap { $0 }.joined(separator: " › ")
                add(query, title: query.name.flatMap { $0.isEmpty ? nil : $0 } ?? detail(query), place: place)
            }
            historyPopup.menu?.addItem(.separator())
            let setItem = NSMenuItem(
                title: String(localized: "Définir comme requête par défaut"), action: #selector(setDefaultQuery(_:)), keyEquivalent: ""
            )
            setItem.target = self
            historyPopup.menu?.addItem(setItem)
            if defaultQueries.query(connection: connection, database: selection.database, collection: selection.collection) != nil {
                let clearItem = NSMenuItem(
                    title: String(localized: "Retirer la requête par défaut"), action: #selector(clearDefaultQuery(_:)), keyEquivalent: ""
                )
                clearItem.target = self
                historyPopup.menu?.addItem(clearItem)
            }
        }
        suppressChrome = false
    }

    /// The filter and the sort of a default query, on one line: `{status: "active"} · tri {createdAt: -1}`.
    private static func defaultQueryTitle(_ query: DefaultQuery) -> String {
        var parts: [String] = []
        let filter = query.filter.trimmingCharacters(in: .whitespacesAndNewlines)
        if !filter.isEmpty, filter != "{}" { parts.append(filter) }
        let sort = query.sort.trimmingCharacters(in: .whitespacesAndNewlines)
        if !sort.isEmpty { parts.append(String(localized: "tri \(sort)")) }
        let projection = query.projection.trimmingCharacters(in: .whitespacesAndNewlines)
        if !projection.isEmpty { parts.append(String(localized: "champs \(projection)")) }
        return String(parts.joined(separator: " · ").prefix(80))
    }

    /// Keeps each connection's tabs together, in the order the connections first appear, then draws them
    /// under the connection's name and color, so that two open connections are never mixed up.
    private func reloadTabs() {
        regroupTabs()
        let selected = tabs.indices.contains(tabIndex) ? tabIndex : 0
        var groups: [TabStrip.Group] = []
        var lastConnection: String??
        for (index, tab) in tabs.enumerated() {
            let favorite = sessions.first { $0.id == tab.connectionId }
            if lastConnection != .some(tab.connectionId) {
                lastConnection = .some(tab.connectionId)
                groups.append(TabStrip.Group(
                    name: favorite?.name,
                    color: favorite.map { connectionAccent($0) } ?? .secondaryLabelColor,
                    production: favorite?.production == true,
                    readOnly: favorite?.readOnly == true,
                    items: []
                ))
            }
            let path = [favorite?.name, tab.database, tab.collection].compactMap { $0 }.joined(separator: " › ")
            groups[groups.count - 1].items.append(TabStrip.Item(
                index: index,
                title: tab.collection ?? tab.title,
                subtitle: tab.database ?? "",
                isCollection: tab.collection != nil,
                tooltip: path.isEmpty ? tab.title : path,
                isPreview: tab.collection != nil && !tab.pinned
            ))
        }
        tabBar.show(groups: groups, selected: selected)
        updateLocation()
    }

    private func updateLocation() {
        let favorite = sessions.first { $0.id == activeId }
        locationBar.show(connection: favorite, database: selection?.database, collection: selection?.collection)
    }

    /// A stable sort by the first position of each connection; `tabIndex` follows its tab.
    private func regroupTabs() {
        var rank: [String: Int] = [:]
        for tab in tabs where rank[tab.connectionId ?? ""] == nil {
            rank[tab.connectionId ?? ""] = rank.count
        }
        let order = tabs.indices.sorted { a, b in
            let ra = rank[tabs[a].connectionId ?? ""] ?? 0, rb = rank[tabs[b].connectionId ?? ""] ?? 0
            return ra != rb ? ra < rb : a < b
        }
        guard order != Array(tabs.indices) else { return }
        tabs = order.map { tabs[$0] }
        if let moved = order.firstIndex(of: tabIndex) { tabIndex = moved }
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        guard let field = obj.object as? NSTextField, field === filterField else { return }
        queryBuilder.load(text: field.stringValue)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)):
            if control === pipelineField {
                runAggregate(nil)
                return true
            }
            if control === filterField || control === projectionField || control === sortField || control === limitField {
                executeQuery(nil)
                return true
            }
        case #selector(NSResponder.cancelOperation(_:)) where runningRequestId != nil:
            cancelRunningQuery(nil)
            return true
        default:
            break
        }
        return false
    }

    @objc func toggleQueryBuilder(_ sender: Any?) {
        queryBuilder.toggle(sender)
    }

    private func setFilter(_ text: String) {
        filterField.stringValue = text
        queryBuilder.load(text: text)
    }

    @objc func showFirstPage(_ sender: Any?) {
        guard proceedDroppingEdits({ [weak self] in self?.showFirstPage(sender) }) else { return }
        guard pagingEnabled, page > 1 || pageStart != nil else { return }
        page = 1
        pageStart = nil
        rerunPage()
    }

    @objc func showPreviousPage(_ sender: Any?) {
        guard proceedDroppingEdits({ [weak self] in self?.showPreviousPage(sender) }) else { return }
        guard pagingEnabled, page > 1 else { return }
        page -= 1
        pageStart = nil
        rerunPage()
    }

    @objc func showNextPage(_ sender: Any?) {
        guard proceedDroppingEdits({ [weak self] in self?.showNextPage(sender) }) else { return }
        guard nextPageButton.isEnabled else { return }
        // After the documents on screen, including those added by scrolling.
        let limit = currentLimit()
        let next = (pageStart ?? (page - 1) * limit) + results.snapshot().count
        pageStart = next % limit == 0 ? nil : next
        page = next / limit + 1
        rerunPage()
    }

    @objc func showLastPage(_ sender: Any?) {
        guard proceedDroppingEdits({ [weak self] in self?.showLastPage(sender) }) else { return }
        guard lastPageButton.isEnabled else { return }
        pageStart = nil
        if let knownCount {
            page = lastPageNumber(knownCount)
            rerunPage()
            return
        }
        countMatching { [weak self] count in
            guard let self else { return }
            self.knownCount = count
            self.countButton.title = grouped(count)
            self.page = self.lastPageNumber(count)
            self.rerunPage()
        }
    }

    @objc func jumpToPage(_ sender: Any?) {
        guard proceedDroppingEdits({ [weak self] in self?.jumpToPage(sender) }) else { return }
        guard pagingEnabled, selection != nil else { return }
        // From the menu: the page number is typed in the field, Return goes there.
        if sender is NSMenuItem {
            window?.makeFirstResponder(pageField)
            pageField.currentEditor()?.selectAll(nil)
            return
        }
        var next = max(1, Int(pageField.stringValue) ?? page)
        if let knownCount {
            next = min(next, lastPageNumber(knownCount))
        }
        page = next
        pageStart = nil
        rerunPage()
    }

    @objc func countCollection(_ sender: Any?) {
        countMatching { [weak self] count in
            guard let self else { return }
            self.knownCount = count
            self.countButton.title = grouped(count)
            self.updatePager(shown: self.results.snapshot().count, paging: self.pagingEnabled)
        }
    }

    private func rerunPage() {
        guard let selection else { return }
        runFind(database: selection.database, collection: selection.collection, record: false)
    }

    private func resetPage() {
        page = 1
        pageStart = nil
        forgetCount()
    }

    private func forgetCount() {
        knownCount = nil
        countButton.title = String(localized: "Compter")
    }

    /// The filter of the last find run, and where: what « Compter » counts.
    private var lastRunFilter: (filter: [String: Any], namespace: String)?

    /// The limit field holds a whole number ≥ 1 (empty means 50): otherwise the query does not run, the field says why.
    private func validLimit() -> Bool {
        let text = limitField.stringValue.replacingOccurrences(of: " ", with: "").replacingOccurrences(of: "\u{202f}", with: "")
        if text.isEmpty { return true }
        if let value = Int(text), value >= 1 { return true }
        markFieldError(limitField, String(localized: "limite : un nombre entier d’au moins 1"))
        return false
    }

    /// A query field that cannot be read: outlined in red with the reason in its tooltip, until it is edited.
    private func markFieldError(_ field: NSTextField, _ message: String) {
        showStatus(message, ok: false)
        field.wantsLayer = true
        field.layer?.borderColor = NSColor.systemRed.cgColor
        field.layer?.borderWidth = 1.5
        field.layer?.cornerRadius = 4
        field.toolTip = message
        window?.makeFirstResponder(field)
    }

    private func clearFieldError(_ field: NSTextField) {
        guard field.layer?.borderWidth ?? 0 > 0 else { return }
        field.layer?.borderWidth = 0
        field.toolTip = nil
    }

    func controlTextDidChange(_ obj: Notification) {
        guard let field = obj.object as? NSTextField else { return }
        clearFieldError(field)
    }

    private func currentLimit() -> Int {
        max(1, Int(limitField.stringValue.replacingOccurrences(of: " ", with: "").replacingOccurrences(of: "\u{202f}", with: "")) ?? 50)
    }

    private func lastPageNumber(_ count: Int) -> Int {
        let limit = currentLimit()
        if count <= 0 { return 1 }
        return max(1, (count + limit - 1) / limit)
    }

    private func updatePager(shown: Int, paging: Bool, lastBatch: Int? = nil) {
        pagingEnabled = paging
        let limit = currentLimit()
        let first = pageStart ?? (page - 1) * limit
        let start = shown == 0 ? 0 : (paging ? first + 1 : 1)
        let end = (paging ? first : 0) + shown
        if shown == 0 {
            rangeLabel.stringValue = String(localized: "Aucun document")
        } else if let knownCount, paging {
            let total = grouped(knownCount)
            rangeLabel.stringValue = String(localized: "Documents \(start) à \(end) sur \(total)")
        } else {
            rangeLabel.stringValue = String(localized: "Documents \(start) à \(end)")
        }
        pageField.stringValue = paging ? "\(page)" : "1"
        pageField.isEnabled = paging && selection != nil
        let more = paging && (knownCount.map { end < $0 } ?? ((lastBatch ?? shown) >= limit && limit > 0))
        firstPageButton.isEnabled = paging && page > 1
        previousPageButton.isEnabled = paging && page > 1
        nextPageButton.isEnabled = more
        lastPageButton.isEnabled = more
        countButton.isEnabled = selection != nil
    }

    private func countMatching(done: @escaping (Int) -> Void) {
        guard let rpc, let id = activeId, let selection, var params = contextParams() else { return }
        let database = selection.database
        let collection = selection.collection
        // The documents on screen: the filter last run here, not one typed since and not run yet.
        let filter: [String: Any]
        if let last = lastRunFilter, last.namespace == "\(database).\(collection)" {
            filter = last.filter
        } else {
            guard let typed = parseFilter() else { return }
            filter = typed
        }
        params["filter"] = filter
        // A count on a huge collection is given up by the server after 30 s instead of holding the button.
        params["maxTimeMS"] = 30_000
        let started = Date()
        countButton.isEnabled = false
        showStatus(String(localized: "comptage…"), ok: true)
        rpc.request(method: "documents.count", params: params) { [weak self] result in
            DispatchQueue.main.async {
                guard let self else { return }
                self.countButton.isEnabled = true
                guard self.activeId == id, self.selection?.database == database, self.selection?.collection == collection else { return }
                switch result {
                case .success(let value):
                    let count = intValue((value as? [String: Any])?["count"]) ?? 0
                    self.showStatus(
                        countText(count, one: String(localized: "document"), many: String(localized: "documents")),
                        ok: true,
                        elapsed: Date().timeIntervalSince(started)
                    )
                    done(count)
                case .failure(let error):
                    self.showStatus(error.localizedDescription, ok: false, elapsed: Date().timeIntervalSince(started))
                }
            }
        }
    }

    private func configurePager(_ button: NSButton, _ action: Selector, _ tip: String) {
        button.target = self
        button.action = action
        button.toolTip = tip
        button.setAccessibilityLabel(tip)
    }

    private func toolButton(_ title: String, _ action: Selector) -> NSButton {
        let button = NSButton(title: title, target: self, action: action)
        button.bezelStyle = .rounded
        button.font = .systemFont(ofSize: 12, weight: .regular)
        button.translatesAutoresizingMaskIntoConstraints = false
        return button
    }

    /// Asks before quitting while connections are open or tabs hold a query: tabs are not restored at the
    /// next launch. `done` gets the answer later, never before this returns.
    func confirmQuit(_ done: @escaping (Bool) -> Void) {
        // A connection being edited in the manager: save it, drop it, or stay.
        if let sheet = connectionSheet, sheet.hasUnsavedChanges {
            sheet.confirmDiscard { [weak self] proceed in
                guard proceed, let self else { return done(false) }
                self.confirmQuit(done)
            }
            return
        }
        storeFields()
        let used = tabs.filter { $0.connectionId != nil || $0.collection != nil || !$0.documents.isEmpty }.count
        let copying = transfers?.isBusy == true || importer != nil || exporter != nil
        guard !sessions.isEmpty || used > 0, let window, copying || !UserDefaults.standard.bool(forKey: Self.quitWithoutAsking) else {
            DispatchQueue.main.async { done(true) }
            return
        }
        let alert = NSAlert()
        alert.messageText = String(localized: "Quitter \(About.name) ?")
        var lines: [String] = []
        if !sessions.isEmpty {
            let names = sessions.map(\.name).joined(separator: ", ")
            lines.append(countText(sessions.count, one: String(localized: "connexion ouverte"), many: String(localized: "connexions ouvertes")) + " : " + names + ".")
        }
        if copying {
            lines.append(String(localized: "Une copie, un import ou un export est en cours : il sera interrompu."))
        }
        if used > 0 {
            lines.append(countText(used, one: String(localized: "onglet sera fermé"), many: String(localized: "onglets seront fermés")) + String(localized: ", sans être rouverts au prochain lancement."))
        }
        alert.informativeText = lines.joined(separator: "\n")
        alert.addButton(withTitle: String(localized: "Quitter"))
        alert.addButton(withTitle: String(localized: "Annuler"))
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = String(localized: "Ne plus demander")
        let answer = { (response: NSApplication.ModalResponse) in
            let confirmed = response == .alertFirstButtonReturn
            if confirmed, alert.suppressionButton?.state == .on {
                UserDefaults.standard.set(true, forKey: Self.quitWithoutAsking)
            }
            done(confirmed)
        }
        // Quit can come from outside (the Dock, a script) while the app is behind: bring it forward first.
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        // A sheet already up (connection manager, a paste, a confirmation): the question goes on top of the
        // topmost one, never in a window of its own that could open behind and block the app.
        var host = window
        while let sheet = host.attachedSheet { host = sheet }
        alert.beginSheetModal(for: host, completionHandler: answer)
    }

    private static let quitWithoutAsking = "Lucarne.quitWithoutAsking"

    /// Only the sidebar's width outlives the window: tabs last as long as their connection, and a new
    /// session starts from a blank tab.
    func persistWorkbenchState() {
        if splitView.subviews.count >= 2 {
            let width = splitView.subviews[0].frame.width
            UserDefaults.standard.set(Double(width), forKey: WorkbenchDefaults.sidebarWidth)
        }
        // Tabs saved by earlier versions.
        UserDefaults.standard.removeObject(forKey: WorkbenchDefaults.tabs)
        UserDefaults.standard.removeObject(forKey: WorkbenchDefaults.tabIndex)
    }
}

private enum WorkbenchDefaults {
    static let sidebarWidth = "Workbench.sidebarWidth"
    static let tabs = "Workbench.tabs"
    static let tabIndex = "Workbench.tabIndex"
}

extension MainWindowController: NSMenuItemValidation {
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        // A sheet is up (connections, paste, a confirmation): nothing may act on the window behind it.
        if window?.attachedSheet != nil { return false }
        let writable = selection != nil && sessions.first(where: { $0.id == activeId })?.readOnly == false
        let action = item.action
        // Duplicate and the JSON editor work on one document; on a read-only connection the editor still opens, to read.
        if action == #selector(duplicateDocument(_:)) {
            return writable && results.selectedDocumentCount == 1
        }
        if action == #selector(editDocument(_:)) {
            return selection != nil && results.selectedDocumentCount == 1
        }
        if action == #selector(importIntoCurrent(_:)) {
            return writable
        }
        if action == #selector(insertDocument(_:)) || action == #selector(bulkUpdate(_:))
            || action == #selector(bulkDelete(_:)) || action == #selector(pasteDocuments(_:))
        {
            return writable
        }
        if action == #selector(deleteRow(_:)) || action == #selector(editSelection(_:)) {
            return writable && results.selectedDocumentCount >= 1
        }
        if action == #selector(saveRow(_:)) {
            return writable
        }
        if action == #selector(executeQuery(_:)) || action == #selector(runAggregate(_:)) || action == #selector(explainFind(_:))
            || action == #selector(showIndexes(_:)) || action == #selector(exportDocuments(_:)) || action == #selector(reloadPage(_:))
            || action == #selector(countCollection(_:)) || action == #selector(saveQueryAs(_:)) || action == #selector(jumpToPage(_:))
            || action == #selector(showAggregationEditor(_:))
        {
            return selection != nil && activeId != nil
        }
        if action == #selector(setDefaultQuery(_:)) {
            return selection != nil && activeId != nil
        }
        if action == #selector(clearDefaultQuery(_:)) {
            return currentDefaultQuery != nil
        }
        if action == #selector(closeSession(_:)) || action == #selector(reconnectSession(_:)) {
            return activeId != nil
        }
        if action == #selector(closeCurrentTab(_:)) {
            return tabs.count > 1
        }
        if item.action == #selector(toggleQueryBuilder(_:)) {
            item.state = queryBuilder.isCollapsed ? .off : .on
        }
        if item.action == #selector(showWriteHistory(_:)) {
            return activeId != nil
        }
        if item.action == #selector(showTableView(_:)) { item.state = viewMode == 0 ? .on : .off }
        if item.action == #selector(showTreeView(_:)) { item.state = viewMode == 1 ? .on : .off }
        if item.action == #selector(showMapView(_:)) {
            item.state = viewMode == 2 ? .on : .off
            return mapAvailable
        }
        return true
    }
}

extension MainWindowController: NSToolbarDelegate {
    private static let connectItem = NSToolbarItem.Identifier("connect")
    private static let disconnectItem = NSToolbarItem.Identifier("disconnect")
    private static let mcpItem = NSToolbarItem.Identifier("mcp")

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.flexibleSpace, Self.mcpItem, Self.disconnectItem, Self.connectItem]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbar(
        _ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier, willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        let item = NSToolbarItem(itemIdentifier: identifier)
        switch identifier {
        case Self.connectItem:
            item.view = connectionButton
            item.label = connectionButton.title
        case Self.disconnectItem:
            item.view = closeSessionButton
            item.label = closeSessionButton.title
        case Self.mcpItem:
            item.view = mcpControl
            item.label = String(localized: "Serveur MCP")
            item.toolTip = MCPController.shared.summary
        default:
            return nil
        }
        return item
    }
}

// MARK: - Agents (MCP)

extension MainWindowController: AgentWindowHost {
    var agentFavorites: [Favorite] { store.favorites }

    func agentFolderName(_ favorite: Favorite) -> String? {
        favorite.folderId.flatMap { id in store.folders.first { $0.id == id }?.name }
    }

    /// Open, not still connecting.
    func agentIsOpen(_ id: String) -> Bool {
        sessions.contains { $0.id == id } && databasesByConnection[id] != nil
    }

    func agentStateChanged() {
        mcpControl.update()
        sidebar.refreshAgentLook()
    }

    /// One question at a time, on the main window, never taking the focus: a sheet already there goes first.
    private func askWhenFree(_ question: @escaping () -> Void) {
        guard let window, window.attachedSheet == nil else {
            agentQuestions.append(question)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.nextAgentQuestion() }
            return
        }
        question()
    }

    func agentBringForward() {
        window?.makeKeyAndOrderFront(nil)
    }

    /// Shows an agent's question, with a notification when Lucarne is in the background.
    private func presentAgentQuestion(_ alert: NSAlert, on window: NSWindow, done: @escaping (NSApplication.ModalResponse) -> Void) {
        AgentNotifier.shared.questionShown(title: alert.messageText, body: alert.informativeText)
        alert.beginSheetModal(for: window) { response in
            AgentNotifier.shared.questionAnswered()
            done(response)
        }
    }

    private func nextAgentQuestion() {
        guard !agentQuestions.isEmpty else { return }
        guard let window, window.attachedSheet == nil else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.nextAgentQuestion() }
            return
        }
        askWhenFree(agentQuestions.removeFirst())
    }

    func agentAskWrite(client: String, favorite: Favorite, reason: String?, enable: Bool, done: @escaping (Bool) -> Void) {
        askWhenFree { [weak self] in
            guard let self, let window = self.window else { return done(false) }
            let alert = NSAlert()
            alert.messageText = String(localized: "« \(client) » veut maintenant écrire dans « \(favorite.name) »")
            alert.informativeText = String(localized: "Jusqu’à la fin de sa session : insertions et mises à jour des collections cochées, journalisées et annulables depuis l’historique des écritures. Chaque suppression vous sera demandée. La lecture reste autorisée si vous refusez.")
            alert.addButton(withTitle: String(localized: "Autoriser l’écriture"))
            let refuse = alert.addButton(withTitle: String(localized: "Refuser"))
            refuse.keyEquivalent = "\u{1b}"
            alert.buttons.first?.keyEquivalent = ""
            var views: [NSView] = []
            if let reason {
                let label = NSTextField(wrappingLabelWithString: String(localized: "Selon l’agent : « \(reason) »"))
                label.font = .systemFont(ofSize: 11)
                label.textColor = .secondaryLabelColor
                views.append(label)
            }
            var always: NSButton?
            if enable {
                let box = NSButton(
                    checkboxWithTitle: String(localized: "Passer « \(favorite.name) » en lecture et écriture pour les agents"), target: nil, action: nil
                )
                box.state = .off
                views.append(box)
                always = box
            }
            if !views.isEmpty {
                let stack = NSStackView(views: views)
                stack.orientation = .vertical
                stack.alignment = .leading
                stack.spacing = 8
                for view in views { view.widthAnchor.constraint(lessThanOrEqualToConstant: 320).isActive = true }
                stack.frame.size = NSSize(width: 320, height: stack.fittingSize.height)
                alert.accessoryView = stack
            }
            self.presentAgentQuestion(alert, on: window) { response in
                let approved = response == .alertFirstButtonReturn
                if approved, always?.state == .on {
                    var exposure = AgentExposureStore.shared.exposure(favorite.id) ?? AgentExposure()
                    exposure.write = true
                    AgentExposureStore.shared.set(favorite.id, exposure)
                }
                done(approved)
                self.nextAgentQuestion()
            }
        }
    }

    func agentConfirmWrite(client: String, favorite: Favorite, request: AgentWriteRequest, done: @escaping (Bool) -> Void) {
        askWhenFree { [weak self] in
            guard let self, let window = self.window else { return done(false) }
            let alert = NSAlert()
            let namespace = "\(request.database).\(request.collection)"
            let documents = countText(request.count, one: String(localized: "document"), many: String(localized: "documents"))
            let action: String
            switch request.kind {
            case .delete:
                alert.alertStyle = .critical
                alert.messageText = String(localized: "« \(client) » veut supprimer \(documents) de \(namespace)")
                action = String(localized: "Supprimer")
            case .update:
                alert.alertStyle = .warning
                alert.messageText = String(localized: "« \(client) » veut modifier \(documents) de \(namespace)")
                action = String(localized: "Modifier")
            case .insert:
                alert.alertStyle = .warning
                alert.messageText = String(localized: "« \(client) » veut insérer \(documents) dans \(namespace)")
                action = String(localized: "Insérer")
            }
            alert.informativeText = String(localized: "Sur « \(favorite.name) ».") + "\n\n" + request.detail + "\n\n"
                + String(localized: "Journalisé : vous pourrez l’annuler depuis l’historique des écritures.")
            alert.addButton(withTitle: action)
            let refuse = alert.addButton(withTitle: String(localized: "Refuser"))
            refuse.keyEquivalent = "\u{1b}"
            alert.buttons.first?.keyEquivalent = ""
            self.presentAgentQuestion(alert, on: window) { response in
                done(response == .alertFirstButtonReturn)
                self.nextAgentQuestion()
            }
        }
    }

    func agentAskOpen(client: String, favorite: Favorite, done: @escaping (AgentOpenResult) -> Void) {
        askWhenFree { [weak self] in
            guard let self, let window = self.window else { return done(.refused) }
            let alert = NSAlert()
            alert.alertStyle = favorite.production ? .warning : .informational
            alert.messageText = String(localized: "« \(client) » demande d’ouvrir « \(favorite.name) »")
            alert.informativeText = (favorite.production ? String(localized: "Connexion de PRODUCTION.") + "\n\n" : "")
                + String(localized: "L’agent verra ses bases et ses collections, et vous demandera l’accès à celles qu’il veut lire, sauf celles toujours autorisées.")
            alert.addButton(withTitle: String(localized: "Ouvrir"))
            let refuse = alert.addButton(withTitle: String(localized: "Refuser"))
            refuse.keyEquivalent = "\u{1b}"
            alert.buttons.first?.keyEquivalent = ""
            self.presentAgentQuestion(alert, on: window) { response in
                guard response == .alertFirstButtonReturn else {
                    done(.refused)
                    self.nextAgentQuestion()
                    return
                }
                if self.agentIsOpen(favorite.id) {
                    done(.opened)
                    return
                }
                self.agentOpenWaiters[favorite.id] = done
                let password = favorite.user.isEmpty ? "" : self.store.secret(favorite.id, kind: .password) ?? ""
                self.connect(favorite, secrets: ConnectSecrets(password: password, passphrase: ""))
            }
        }
    }

    /// The outcome of a connection an agent asked for.
    fileprivate func finishAgentOpen(_ id: String, _ result: AgentOpenResult) {
        agentOpenWaiters.removeValue(forKey: id)?(result)
        if result != .opened { nextAgentQuestion() }
    }

    /// Lists every database and collection of the connection, then shows the boxes. The connection must be open.
    var agentCurrentDatabase: (id: String, database: String)? {
        guard let activeId, let selection, agentIsOpen(activeId) else { return nil }
        return (activeId, selection.database)
    }

    func agentExposeDatabase(id: String, database: String, expose: Bool) {
        guard let window, let favorite = store.favorites.first(where: { $0.id == id }) else { return }
        var exposure = AgentExposureStore.shared.exposure(id) ?? AgentExposure()
        guard expose else {
            exposure.collections[database] = nil
            AgentExposureStore.shared.set(id, exposure)
            showStatus(String(localized: "« \(database) » n’est plus exposée aux agents"), ok: true)
            return
        }
        loadCollections(connection: id, database: database) { [weak self] names in
            DispatchQueue.main.async {
                guard let self else { return }
                let collections = (names ?? []).filter { !$0.hasPrefix("system.") }.sorted()
                guard !collections.isEmpty else {
                    self.showStatus(String(localized: "« \(database) » n’a aucune collection à exposer"), ok: false)
                    return
                }
                let apply = {
                    var exposure = AgentExposureStore.shared.exposure(id) ?? AgentExposure()
                    exposure.collections[database] = collections
                    exposure.known[database] = collections
                    AgentExposureStore.shared.set(id, exposure)
                    self.showStatus(String(localized: "\(collections.count) collections de « \(database) » exposées aux agents"), ok: true)
                    self.remindAgentServerOff(true)
                }
                guard favorite.production else { return apply() }
                let alert = NSAlert()
                alert.messageText = String(localized: "Laisser les agents lire toute la base « \(database) » ?")
                alert.informativeText = String(localized: "« \(favorite.name) » est une connexion de PRODUCTION. Les agents liront ses \(collections.count) collections, en lecture seule. Évitez les données personnelles si votre modèle n’est pas couvert pour ces données.")
                alert.addButton(withTitle: String(localized: "Exposer la base"))
                alert.addButton(withTitle: String(localized: "Annuler"))
                alert.beginSheetModal(for: window) { response in
                    if response == .alertFirstButtonReturn { apply() }
                }
            }
        }
    }

    func agentExposeCollection(id: String, database: String, collection: String, expose: Bool) {
        var exposure = AgentExposureStore.shared.exposure(id) ?? AgentExposure()
        var names = exposure.collections[database] ?? []
        names.removeAll { $0 == collection }
        if expose { names.append(collection) }
        exposure.collections[database] = names.isEmpty ? nil : names.sorted()
        if expose, !(exposure.known[database] ?? []).contains(collection) {
            exposure.known[database, default: []].append(collection)
        }
        AgentExposureStore.shared.set(id, exposure)
        showStatus(expose ? String(localized: "« \(collection) » exposée aux agents") : String(localized: "« \(collection) » n’est plus exposée aux agents"), ok: true)
        remindAgentServerOff(expose)
    }

    /// Exposing does nothing for agents while the server is off: says so, with the shortcut.
    private func remindAgentServerOff(_ exposed: Bool) {
        guard exposed, !MCPController.shared.isOn, let window else { return }
        let alert = NSAlert()
        alert.messageText = String(localized: "Le serveur MCP est éteint")
        alert.informativeText = String(localized: "Les agents ne pourront lire ce que vous avez exposé qu’une fois le serveur allumé (⌥⌘M, ou le bouton MCP de la barre d’outils).")
        alert.addButton(withTitle: String(localized: "Allumer"))
        alert.addButton(withTitle: String(localized: "Plus tard"))
        alert.beginSheetModal(for: window) { response in
            if response == .alertFirstButtonReturn { MCPController.shared.setEnabled(true) }
        }
    }

    func editAgentExposure(_ id: String) {
        guard let window, let favorite = store.favorites.first(where: { $0.id == id }) else { return }
        window.makeKeyAndOrderFront(nil)
        guard rpc != nil, agentIsOpen(id) else {
            let alert = NSAlert()
            alert.messageText = String(localized: "Ouvrez « \(favorite.name) » pour choisir ses collections")
            alert.informativeText = String(localized: "La liste des bases et des collections vient du serveur.")
            alert.addButton(withTitle: String(localized: "Connecter"))
            alert.addButton(withTitle: String(localized: "Annuler"))
            alert.beginSheetModal(for: window) { [weak self] response in
                guard let self, response == .alertFirstButtonReturn else { return }
                self.agentOpenWaiters[id] = { [weak self] result in
                    if result == .opened { DispatchQueue.main.async { self?.editAgentExposure(id) } }
                }
                let password = favorite.user.isEmpty ? "" : self.store.secret(id, kind: .password) ?? ""
                self.connect(favorite, secrets: ConnectSecrets(password: password, passphrase: ""))
            }
            return
        }
        loadExposureListing(id) { listing in
            guard let listing else { return }
            AgentExposureSheet.present(favorite: favorite, listing: listing, on: window)
        }
    }

    /// Every database with its collections, as the server lists them now, without the system ones; nil on failure,
    /// shown in the status bar. Main thread.
    private func loadExposureListing(_ id: String, done: @escaping ([String: [String]]?) -> Void) {
        guard let rpc else { return done(nil) }
        showStatus(String(localized: "liste des collections…"), ok: true)
        rpc.request(method: "databases.list", params: ["connection": id]) { [weak self] result in
            DispatchQueue.main.async {
                guard let self else { return done(nil) }
                guard case .success(let value) = result else {
                    if case .failure(let error) = result { self.showStatus(error.localizedDescription, ok: false) }
                    return done(nil)
                }
                let databases = stringList(value).filter { !["admin", "local", "config"].contains($0) }
                var listing: [String: [String]] = [:]
                let group = DispatchGroup()
                for database in databases {
                    group.enter()
                    self.loadCollections(connection: id, database: database) { names in
                        listing[database] = (names ?? []).filter { !$0.hasPrefix("system.") }
                        group.leave()
                    }
                }
                group.notify(queue: .main) {
                    self.showStatus(String(localized: "moteur prêt"), ok: true)
                    done(listing.filter { !$0.value.isEmpty })
                }
            }
        }
    }

    func agentAskAccess(client: String, favorite: Favorite, request: AgentAccessRequest, done: @escaping (AgentAccessAnswer) -> Void) {
        askWhenFree { [weak self] in
            guard let self, self.window != nil, self.agentIsOpen(favorite.id) else {
                done(.failed(String(localized: "« \(favorite.name) » est fermée dans Lucarne.")))
                self?.nextAgentQuestion()
                return
            }
            self.loadCollections(connection: favorite.id, database: request.database) { names in
                let existing = Set(names ?? [])
                let present = request.collections.filter { existing.contains($0) }
                let missing = request.collections.filter { !existing.contains($0) }
                guard !present.isEmpty else {
                    done(.failed(String(localized: "Aucune de ces collections n’existe dans « \(request.database) » : \(missing.joined(separator: ", ")).")))
                    self.nextAgentQuestion()
                    return
                }
                // Another sheet may have come while the list loaded: wait for it again.
                self.askWhenFree { self.showAccessQuestion(client: client, favorite: favorite, request: request, present: present, missing: missing, done: done) }
            }
        }
    }

    /// The access question: a box per collection, checked unless the connection is PRODUCTION, and « Autoriser tout
    /// le temps », never checked by default and absent on PRODUCTION. Return answers Refuser.
    private func showAccessQuestion(
        client: String, favorite: Favorite, request: AgentAccessRequest, present: [String], missing: [String],
        done: @escaping (AgentAccessAnswer) -> Void
    ) {
        guard let window else { return done(.refused) }
        let alert = NSAlert()
        alert.alertStyle = favorite.production ? .warning : .informational
        alert.messageText = String(localized: "« \(client) » demande à lire des collections de « \(favorite.name) »")
        var lines: [String] = []
        if favorite.production { lines.append(String(localized: "Connexion de PRODUCTION.")) }
        lines.append(String(localized: "Base « \(request.database) ». Cochez les collections que l’agent peut lire, en lecture seule, jusqu’à la fin de sa session."))
        if !missing.isEmpty {
            lines.append(String(localized: "Absentes du serveur : \(missing.joined(separator: ", "))."))
        }
        alert.informativeText = lines.joined(separator: "\n\n")

        let validate = alert.addButton(withTitle: String(localized: "Valider"))
        validate.keyEquivalent = ""
        let refuse = alert.addButton(withTitle: String(localized: "Refuser"))
        refuse.keyEquivalent = "\r"
        let choice = AccessChoice(validate: validate)
        let boxes = present.map { name in
            let box = NSButton(checkboxWithTitle: "\(request.database).\(name)", target: choice, action: #selector(AccessChoice.changed(_:)))
            box.state = favorite.production ? .off : .on
            return box
        }
        choice.boxes = boxes
        let width: CGFloat = 320
        var views: [NSView] = []
        // « Tout cocher », PRODUCTION included: there, checking every box shows a warning in red.
        if boxes.count > 1 {
            let all = NSButton(
                checkboxWithTitle: String(localized: "Tout cocher (\(boxes.count) collections)"),
                target: choice, action: #selector(AccessChoice.toggleAll(_:))
            )
            all.allowsMixedState = true
            all.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
            choice.all = all
            views.append(all)
        }
        // A long list scrolls instead of growing the sheet past the screen.
        let list = NSStackView(views: boxes)
        list.orientation = .vertical
        list.alignment = .leading
        list.spacing = 6
        if boxes.count > 12 {
            list.edgeInsets = NSEdgeInsets(top: 4, left: 4, bottom: 4, right: 4)
            list.frame = NSRect(origin: .zero, size: list.fittingSize)
            let flipped = FlippedView(frame: list.frame)
            flipped.addSubview(list)
            let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: width, height: 280))
            scroll.documentView = flipped
            scroll.hasVerticalScroller = true
            scroll.hasHorizontalScroller = list.frame.width > width
            scroll.autohidesScrollers = true
            scroll.borderType = .bezelBorder
            scroll.translatesAutoresizingMaskIntoConstraints = false
            scroll.widthAnchor.constraint(equalToConstant: scroll.frame.width).isActive = true
            scroll.heightAnchor.constraint(equalToConstant: 280).isActive = true
            views.append(scroll)
        } else {
            views.append(contentsOf: boxes)
        }
        if favorite.production, boxes.count > 1 {
            let warning = NSTextField(wrappingLabelWithString: String(localized: "⚠️ Vous ouvrez à l’agent toutes les collections demandées d’une base de PRODUCTION. Elles peuvent contenir des données personnelles ou sensibles : l’agent les lira et les transmettra à son modèle. Ne validez que si vous en êtes certain."))
            warning.font = .systemFont(ofSize: 12, weight: .semibold)
            warning.textColor = .systemRed
            warning.preferredMaxLayoutWidth = width
            choice.warning = warning
            views.append(warning)
        }
        choice.changed(nil)
        if let reason = request.reason {
            let label = NSTextField(wrappingLabelWithString: String(localized: "Selon l’agent : « \(reason) »"))
            label.font = .systemFont(ofSize: 11)
            label.textColor = .secondaryLabelColor
            views.append(label)
        }
        var always: NSButton?
        if !favorite.production {
            let box = NSButton(checkboxWithTitle: String(localized: "Autoriser tout le temps, pour tous les agents"), target: nil, action: nil)
            box.state = .off
            always = box
            views.append(box)
        }
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        if let all = choice.all { stack.setCustomSpacing(10, after: all) }
        if let last = views.first(where: { $0 is NSScrollView }) ?? boxes.last { stack.setCustomSpacing(12, after: last) }
        // Wrapping labels as wide as the alert's own text: wider, the alert grows and shifts the whole block left.
        for case let label as NSTextField in views {
            label.preferredMaxLayoutWidth = width
            label.widthAnchor.constraint(equalToConstant: width).isActive = true
        }
        let size = stack.fittingSize
        stack.frame = NSRect(x: 0, y: 0, width: max(width, size.width), height: size.height)
        // A tall accessory switches the alert to its wide layout, which puts a stack view given directly against
        // the sheet's left edge; inside a plain view it lines up with the text.
        let accessory = NSView(frame: stack.frame)
        accessory.addSubview(stack)
        alert.accessoryView = accessory

        presentAgentQuestion(alert, on: window) { [weak self] response in
            withExtendedLifetime(choice) {}
            defer { self?.nextAgentQuestion() }
            guard response == .alertFirstButtonReturn else { return done(.refused) }
            let allowed = zip(present, boxes).filter { $0.1.state == .on }.map(\.0)
            guard !allowed.isEmpty else { return done(.refused) }
            let forGood = always?.state == .on
            if forGood {
                var exposure = AgentExposureStore.shared.exposure(favorite.id) ?? AgentExposure()
                var names = Set(exposure.collections[request.database] ?? [])
                names.formUnion(allowed)
                exposure.collections[request.database] = names.sorted()
                var known = Set(exposure.known[request.database] ?? [])
                known.formUnion(allowed)
                exposure.known[request.database] = known.sorted()
                AgentExposureStore.shared.set(favorite.id, exposure)
            }
            done(.granted(collections: allowed, always: forGood, missing: missing))
        }
    }
}

extension MainWindowController: NSWindowDelegate {
    /// Closing the only window quits the app: the quit asks for confirmation, with the window still there to
    /// carry it, and Cancel keeps both.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        NSApp.terminate(sender)
        return false
    }

    func windowWillClose(_ notification: Notification) {
        persistWorkbenchState()
    }
}

extension MainWindowController: NSSplitViewDelegate {
    func splitViewDidResizeSubviews(_ notification: Notification) {
        persistWorkbenchState()
    }
}

func stringList(_ value: Any) -> [String] {
    (value as? [Any])?.compactMap { $0 as? String } ?? []
}

func intValue(_ value: Any?) -> Int? {
    guard let number = value as? NSNumber else { return nil }
    return Int(number.int64Value)
}

/// The documents' top-level field order, sent by the engine beside the documents.
func fieldList(_ value: Any) -> [String] {
    ((value as? [String: Any])?["fields"] as? [Any])?.compactMap { $0 as? String } ?? []
}

func documentList(_ value: Any) -> [[String: Any]] {
    let object = value as? [String: Any]
    return (object?["documents"] as? [Any])?.compactMap { $0 as? [String: Any] } ?? []
}

func countText(_ count: Int, one: String, many: String) -> String {
    "\(grouped(count)) \(count > 1 ? many : one)"
}

/// A whole number with its thousands set apart by a (non-breaking) space, as written in French: 62 419.
func grouped(_ value: Int) -> String {
    value.formatted(IntegerFormatStyle<Int>(locale: Locale(identifier: "fr_FR")))
}

final class BulkProductionGate: NSObject, NSTextFieldDelegate {
    let expected: String
    private let confirmButtons: [Weak]

    private struct Weak {
        weak var button: NSButton?
    }

    convenience init(expected: String, confirmButton: NSButton) {
        self.init(expected: expected, confirmButtons: [confirmButton])
    }

    /// Every button that writes stays disabled until the exact name is typed.
    init(expected: String, confirmButtons: [NSButton]) {
        self.expected = expected
        self.confirmButtons = confirmButtons.map { Weak(button: $0) }
        super.init()
        confirmButtons.forEach { $0.isEnabled = false }
    }

    func controlTextDidChange(_ obj: Notification) {
        guard let field = obj.object as? NSTextField else { return }
        confirmButtons.forEach { $0.button?.isEnabled = field.stringValue == expected }
    }
}

/// The card shown in the middle of the window while a connection opens.
final class ConnectingPanel: NSVisualEffectView {
    let favoriteId: String
    private let elapsedLabel = NSTextField(labelWithString: "")
    private let hint = NSTextField(wrappingLabelWithString: "")
    private let started = Date()
    private var timer: Timer?
    private let onCancel: () -> Void
    private let viaSSH: Bool

    init(favorite: Favorite, onCancel: @escaping () -> Void) {
        favoriteId = favorite.id
        self.onCancel = onCancel
        viaSSH = favorite.ssh != nil
        super.init(frame: .zero)
        material = .popover
        blendingMode = .withinWindow
        state = .active
        wantsLayer = true
        layer?.cornerRadius = 12
        layer?.borderWidth = 1
        layer?.borderColor = NSColor.separatorColor.cgColor

        let title = NSTextField(labelWithString: String(localized: "Connexion à « \(favorite.name) »…"))
        title.font = .systemFont(ofSize: 14, weight: .semibold)
        title.lineBreakMode = .byTruncatingMiddle
        let route: String
        if let ssh = favorite.ssh {
            route = String(localized: "Tunnel SSH par « \(ssh.host) », puis le serveur MongoDB")
        } else {
            route = String(localized: "Serveur MongoDB")
        }
        let routeLabel = NSTextField(labelWithString: route)
        routeLabel.font = .systemFont(ofSize: 12)
        routeLabel.textColor = .secondaryLabelColor
        routeLabel.lineBreakMode = .byTruncatingMiddle
        let bar = NSProgressIndicator()
        bar.style = .bar
        bar.isIndeterminate = true
        bar.startAnimation(nil)
        bar.setAccessibilityLabel(String(localized: "Connexion en cours"))
        elapsedLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        elapsedLabel.textColor = .secondaryLabelColor
        hint.font = .systemFont(ofSize: 12)
        hint.textColor = .systemOrange
        hint.isHidden = true
        let cancel = NSButton(title: String(localized: "Annuler"), target: nil, action: nil)
        cancel.bezelStyle = .rounded
        cancel.keyEquivalent = "\u{1b}"
        cancel.target = self
        cancel.action = #selector(cancelClicked(_:))
        let bottom = NSStackView(views: [elapsedLabel, NSView(), cancel])
        let stack = NSStackView(views: [title, routeLabel, bar, hint, bottom])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 18, left: 20, bottom: 16, right: 20)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        for view in [bar, hint, bottom, title, routeLabel] {
            view.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -40).isActive = true
        }
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        tick()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.tick() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func tick() {
        let seconds = Int(Date().timeIntervalSince(started))
        elapsedLabel.stringValue = String(localized: "\(seconds) s")
        // An SSH host behind a VPN that is off does not answer at all: after a few seconds, say what to check.
        if seconds >= 6, hint.isHidden {
            hint.stringValue = viaSSH
                ? String(localized: "L’hôte SSH ne répond pas encore. S’il n’est joignable que par un VPN, vérifiez que le VPN est connecté.")
                : String(localized: "Le serveur ne répond pas encore. Vérifiez le réseau, ou le VPN si le serveur en demande un.")
            hint.isHidden = false
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    @objc private func cancelClicked(_ sender: Any?) {
        stop()
        onCancel()
    }
}

/// Keeps « Valider » enabled only while a collection is checked.
/// Lays the list of boxes out from the top inside its scroll view.
private final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

private final class AccessChoice: NSObject {
    let validate: NSButton
    var boxes: [NSButton] = []
    /// « Tout cocher », when there is more than one box.
    var all: NSButton?
    /// PRODUCTION only: visible while every box is checked.
    var warning: NSTextField?

    init(validate: NSButton) {
        self.validate = validate
    }

    @objc func changed(_ sender: Any?) {
        let checked = boxes.filter { $0.state == .on }.count
        validate.isEnabled = checked > 0
        all?.state = checked == 0 ? .off : checked == boxes.count ? .on : .mixed
        // Faded rather than hidden: the alert sized its sheet once, a view appearing later would be cut off.
        warning?.alphaValue = checked < boxes.count ? 0 : 1
    }

    /// A click on a mixed box checks everything, as in Finder.
    @objc func toggleAll(_ sender: NSButton) {
        let check = boxes.contains { $0.state != .on }
        boxes.forEach { $0.state = check ? .on : .off }
        changed(nil)
    }
}
