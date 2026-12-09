import AppKit

/// Wraps a SQL tab's editor: a bar on top (connection + run buttons), results below.
/// Each tab has its own database session, opened on the first run.
@MainActor
final class SQLConsoleView: NSView, NSSplitViewDelegate {
    private weak var editor: EditorView?
    private let bar = NSStackView()
    private let connectionPopup = NSPopUpButton()
    private let runButton = NSButton()
    private let scriptButton = NSButton()
    private let cancelButton = NSButton()
    private let disconnectButton = NSButton()
    private let statusDot = NSTextField(labelWithString: "●")
    private let statusLabel = NSTextField(labelWithString: "")
    private let split = NSSplitView()
    private let outerSplit = NSSplitView()
    private let editorHost = NSView()
    private let navigatorButton = NSButton()
    let results = SQLResultsView(frame: NSRect(x: 0, y: 0, width: 800, height: 300))
    let navigator = SQLNavigatorView(frame: NSRect(x: 0, y: 0, width: 260, height: 500))

    private var connection: PGConnection?
    private var connectedID: UUID?
    private var serverVersion = ""
    private var transactionStatus: UInt8 = 0x49
    private var runTask: Task<Void, Never>?
    private var runStarted: Date?
    private var runTimer: Timer?
    private(set) var isRunning = false

    var connectionID: UUID? {
        didSet {
            guard oldValue != connectionID else { return }
            if connectedID != nil && connectedID != connectionID { disconnect() }
            if let connectionID { DBConnectionStore.lastUsedID = connectionID }
            navigator.connectionID = connectionID
            reloadConnections()
            onConnectionChange?()
        }
    }
    var onConnectionChange: (() -> Void)?

    init(frame: NSRect, editor: EditorView, connectionID: UUID?) {
        self.editor = editor
        self.connectionID = connectionID
        super.init(frame: frame)
        buildUI()
        reloadConnections()
        updateStatus()
        navigator.connectionID = connectionID
        navigator.onInsert = { [weak self] text in self?.insertAtCaret(text) }
        navigator.onPreview = { [weak self] sql, title, database in self?.runPreview(sql, title: title, database: database) }
        NotificationCenter.default.addObserver(self, selector: #selector(connectionsChanged),
                                               name: .dbConnectionsChanged, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(navigatorPreferenceChanged),
                                               name: Notification.Name("MacPadSQLNavigatorToggled"), object: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Puts the editor's scroll view into the top half.
    func embed(_ view: NSView) {
        view.removeFromSuperview()
        view.frame = editorHost.bounds
        view.autoresizingMask = [.width, .height]
        editorHost.addSubview(view)
    }

    // MARK: UI

    private func buildUI() {
        func configure(_ b: NSButton, _ symbol: String, _ title: String, _ tip: String, _ action: Selector) {
            b.title = title
            b.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
            b.imagePosition = .imageLeading
            b.bezelStyle = .texturedRounded
            b.controlSize = .small
            b.font = .systemFont(ofSize: 11)
            b.toolTip = tip
            b.target = self
            b.action = action
        }
        configure(runButton, "play.fill", "Run", "Run the statement under the cursor, or the selection (⌘↩)", #selector(runStatement(_:)))
        configure(scriptButton, "forward.fill", "Run Script", "Run every statement, one after another (⇧⌘↩)", #selector(runScript(_:)))
        configure(cancelButton, "stop.fill", "Cancel", "Stop the running query (⌘.)", #selector(cancelQuery(_:)))
        configure(disconnectButton, "bolt.horizontal.circle", "Disconnect", "Close this tab's database session", #selector(disconnectAction(_:)))
        configure(navigatorButton, "sidebar.left", "", "Show or hide the database navigator", #selector(toggleNavigator(_:)))
        navigatorButton.imagePosition = .imageOnly
        navigatorButton.isBordered = false
        runButton.contentTintColor = .systemGreen
        cancelButton.contentTintColor = .systemRed

        connectionPopup.controlSize = .small
        connectionPopup.font = .systemFont(ofSize: 11)
        connectionPopup.target = self
        connectionPopup.action = #selector(connectionPicked(_:))
        connectionPopup.toolTip = "Database connection for this tab"
        connectionPopup.widthAnchor.constraint(greaterThanOrEqualToConstant: 180).isActive = true

        let icon = NSImageView(image: NSImage(systemSymbolName: "cylinder.split.1x2", accessibilityDescription: "Database")!)
        icon.contentTintColor = .secondaryLabelColor
        statusDot.font = .systemFont(ofSize: 10)
        statusLabel.font = .systemFont(ofSize: 11)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let spacer = NSView()
        spacer.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)
        for v in [navigatorButton, icon, connectionPopup, runButton, scriptButton, cancelButton, spacer, statusDot, statusLabel, disconnectButton] as [NSView] {
            bar.addArrangedSubview(v)
        }
        bar.orientation = .horizontal
        bar.alignment = .centerY
        bar.spacing = 8
        bar.edgeInsets = NSEdgeInsets(top: 0, left: 8, bottom: 0, right: 8)
        bar.setCustomSpacing(4, after: statusDot)

        let barHeight: CGFloat = 32
        let barBox = SQLBarBackground(frame: NSRect(x: 0, y: bounds.height - barHeight, width: bounds.width, height: barHeight))
        barBox.autoresizingMask = [.width, .minYMargin]
        bar.frame = barBox.bounds
        bar.autoresizingMask = [.width, .height]
        barBox.addSubview(bar)
        addSubview(barBox)

        let body = NSRect(x: 0, y: 0, width: bounds.width, height: bounds.height - barHeight)
        outerSplit.frame = body
        outerSplit.autoresizingMask = [.width, .height]
        outerSplit.isVertical = true
        outerSplit.dividerStyle = .thin
        outerSplit.delegate = self
        let navWidth: CGFloat = 260
        navigator.frame = NSRect(x: 0, y: 0, width: navWidth, height: body.height)
        split.frame = NSRect(x: navWidth + 1, y: 0, width: max(100, body.width - navWidth - 1), height: body.height)
        split.autoresizingMask = [.width, .height]
        split.isVertical = false
        split.dividerStyle = .thin
        editorHost.frame = NSRect(x: 0, y: 0, width: bounds.width, height: split.bounds.height * 0.6)
        results.frame = NSRect(x: 0, y: 0, width: bounds.width, height: split.bounds.height * 0.4)
        split.addSubview(editorHost)
        split.addSubview(results)
        outerSplit.addSubview(navigator)
        outerSplit.addSubview(split)
        addSubview(outerSplit)
        outerSplit.adjustSubviews()
        outerSplit.setPosition(navWidth, ofDividerAt: 0)
        applyNavigatorVisibility()
        split.adjustSubviews()
        split.setPosition(floor(split.bounds.height * 0.6), ofDividerAt: 0)
        split.setHoldingPriority(NSLayoutConstraint.Priority(260), forSubviewAt: 0)
    }

    // MARK: Navigator

    /// The navigator keeps its width when the window resizes; the editor takes the rest.
    func splitView(_ splitView: NSSplitView, shouldAdjustSizeOfSubview view: NSView) -> Bool {
        splitView !== outerSplit || view !== navigator
    }

    func splitView(_ splitView: NSSplitView, constrainMinCoordinate proposedMinimumPosition: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat {
        splitView === outerSplit ? 150 : proposedMinimumPosition
    }

    func splitView(_ splitView: NSSplitView, constrainMaxCoordinate proposedMaximumPosition: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat {
        splitView === outerSplit ? min(proposedMaximumPosition, splitView.bounds.width - 250) : proposedMaximumPosition
    }

    @objc private func toggleNavigator(_ sender: Any?) {
        Prefs.showSQLNavigator.toggle()
    }

    @objc private func navigatorPreferenceChanged() { applyNavigatorVisibility() }

    private func applyNavigatorVisibility() {
        let show = Prefs.showSQLNavigator
        guard navigator.isHidden == show else {
            navigatorButton.contentTintColor = show ? .controlAccentColor : .secondaryLabelColor
            return
        }
        navigator.isHidden = !show
        outerSplit.adjustSubviews()
        if show {
            outerSplit.setPosition(260, ofDividerAt: 0)
            if connection != nil { navigator.consoleDidConnect() }
        }
        navigatorButton.contentTintColor = show ? .controlAccentColor : .secondaryLabelColor
    }

    private func insertAtCaret(_ text: String) {
        guard let tv = editor?.textView else { return }
        let sel = tv.selectedRange()
        tv.replace(sel, with: text, select: [NSRange(location: sel.location + (text as NSString).length, length: 0)])
        window?.makeFirstResponder(tv)
    }

    /// Runs a query from the navigator (e.g. first 200 rows) without touching the script.
    func runPreview(_ sql: String, title: String, database: String) {
        execute([(range: nil, sql: sql)], database: database)
    }

    private func reloadConnections() {
        connectionPopup.removeAllItems()
        let list = DBConnectionStore.all
        if list.isEmpty {
            connectionPopup.addItem(withTitle: "No connections")
            connectionPopup.lastItem?.isEnabled = false
        } else {
            if connectionID == nil || DBConnectionStore.connection(connectionID) == nil {
                connectionPopup.addItem(withTitle: "Choose a connection…")
                connectionPopup.lastItem?.tag = -1
            }
            for (i, c) in list.enumerated() {
                connectionPopup.addItem(withTitle: c.name)
                let item = connectionPopup.lastItem!
                item.tag = i
                item.toolTip = c.summary
                item.image = NSImage(systemSymbolName: "cylinder.split.1x2", accessibilityDescription: nil)
            }
        }
        connectionPopup.menu?.addItem(.separator())
        connectionPopup.addItem(withTitle: "Manage Connections…")
        connectionPopup.lastItem?.tag = -2
        if let id = connectionID, let i = list.firstIndex(where: { $0.id == id }) {
            connectionPopup.selectItem(withTag: i)
        } else {
            connectionPopup.selectItem(at: 0)
        }
    }

    @objc private func connectionsChanged() {
        // Settings changed: drop the session if its connection was edited or removed.
        if let connectedID, DBConnectionStore.connection(connectedID) != connectedConfig { disconnect() }
        reloadConnections()
        updateStatus()
    }
    private var connectedConfig: DBConnection?

    @objc private func connectionPicked(_ sender: NSPopUpButton) {
        let tag = sender.selectedItem?.tag ?? -1
        if tag == -2 {
            reloadConnections()
            ConnectionsWindowController.shared.show(selecting: connectionID)
            return
        }
        let list = DBConnectionStore.all
        guard list.indices.contains(tag) else { return }
        connectionID = list[tag].id
        updateStatus()
    }

    private func updateStatus() {
        let connected = connection != nil
        runButton.isEnabled = !isRunning
        scriptButton.isEnabled = !isRunning
        cancelButton.isHidden = !isRunning
        disconnectButton.isHidden = !connected || isRunning
        connectionPopup.isEnabled = !isRunning
        if isRunning, let runStarted {
            statusDot.textColor = .systemOrange
            statusLabel.stringValue = String(format: "Running… %.1f s", Date().timeIntervalSince(runStarted))
        } else if connected {
            switch transactionStatus {
            case UInt8(ascii: "T"):
                statusDot.textColor = .systemOrange
                statusLabel.stringValue = "Transaction open — run COMMIT or ROLLBACK"
            case UInt8(ascii: "E"):
                statusDot.textColor = .systemRed
                statusLabel.stringValue = "Transaction failed — run ROLLBACK"
            default:
                statusDot.textColor = .systemGreen
                statusLabel.stringValue = "Connected" + (serverVersion.isEmpty ? "" : " · PostgreSQL \(serverVersion.split(separator: " ").first ?? "")")
            }
        } else {
            statusDot.textColor = .tertiaryLabelColor
            statusLabel.stringValue = DBConnectionStore.connection(connectionID) == nil ? "No connection chosen" : "Not connected"
        }
    }

    // MARK: Running

    @objc func runStatement(_ sender: Any?) {
        guard let tv = editor?.textView else { return }
        let ns = tv.string as NSString
        let sel = tv.selectedRange()
        if sel.length > 0 {
            execute([(range: sel, sql: ns.substring(with: sel))])
        } else if let st = SQLSplitter.statement(at: sel.location, in: ns) {
            tv.showFindIndicator(for: st.range)
            execute([(range: st.range, sql: ns.substring(with: st.range))])
        } else {
            NSSound.beep()
        }
    }

    @objc func runScript(_ sender: Any?) {
        guard let tv = editor?.textView else { return }
        let ns = tv.string as NSString
        let sel = tv.selectedRange()
        let scope = sel.length > 0 ? sel : NSRange(location: 0, length: ns.length)
        let ranges = SQLSplitter.statements(in: ns, range: scope).map { $0.range }
        guard !ranges.isEmpty else { NSSound.beep(); return }
        execute(ranges.map { (range: $0, sql: ns.substring(with: $0)) })
    }

    @objc func cancelQuery(_ sender: Any?) {
        guard isRunning, let connection else { return }
        Task { await connection.cancelRunningQuery() }
    }

    @objc private func disconnectAction(_ sender: Any?) { disconnect() }

    func disconnect() {
        if let connection {
            let running = isRunning
            Task {
                if running { await connection.cancelRunningQuery() }
                await connection.close()
            }
        }
        connection = nil
        connectedID = nil
        connectedConfig = nil
        transactionStatus = 0x49
        navigator.shutdown()
        updateStatus()
    }

    /// Runs statements in order. `range` (where it sits in the editor) is nil for navigator queries;
    /// `database` runs them through the navigator's session for another database.
    private func execute(_ statements: [(range: NSRange?, sql: String)], database: String? = nil) {
        guard !isRunning else { NSSound.beep(); return }
        isRunning = true
        runStarted = Date()
        updateStatus()
        runTimer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateStatus() }
        }
        runTask = Task { [weak self] in
            await self?.perform(statements, database: database)
            guard let self else { return }
            self.runTimer?.invalidate()
            self.runTimer = nil
            self.isRunning = false
            self.updateStatus()
        }
    }

    private func perform(_ statements: [(range: NSRange?, sql: String)], database: String?) async {
        let usesTab = database == nil || database == DBConnectionStore.connection(connectionID)?.database
        let conn: PGConnection
        if usesTab {
            guard let c = await ensureConnected() else { return }
            conn = c
        } else {
            do {
                conn = try await navigator.session(for: database!)
            } catch {
                if error.localizedDescription != DBConnectionStore.cancelledMessage {
                    results.show(grids: [], log: [.init(text: error.localizedDescription, kind: .error)])
                }
                return
            }
        }
        var log: [SQLResultsView.LogLine] = []
        var grids: [SQLResultsView.Grid] = []
        let scriptStart = Date()
        for (index, st) in statements.enumerated() {
            let t0 = Date()
            let label = statements.count > 1 ? "[\(index + 1)] " : ""
            do {
                let out = try await conn.run(st.sql)
                let ms = Date().timeIntervalSince(t0) * 1000
                if usesTab { transactionStatus = await conn.transactionStatus }
                for r in out.results {
                    if r.hasRows {
                        grids.append(.init(title: "Result \(grids.count + 1)", result: r, sql: st.sql, milliseconds: ms))
                    }
                    log.append(.init(text: "\(label)\(r.commandTag)  ·  \(SQLResultsView.format(ms: ms))", kind: .ok))
                }
                for n in out.notices { log.append(.init(text: label + n, kind: .notice)) }
                if let e = out.error {
                    log.append(.init(text: label + (e.errorDescription ?? e.message), kind: .error))
                    if let range = st.range { showError(e, range: range, sql: st.sql) }
                    break
                }
            } catch {
                log.append(.init(text: label + error.localizedDescription, kind: .error))
                log.append(.init(text: "The connection was closed. Run again to reconnect.", kind: .notice))
                await conn.close()
                if usesTab {
                    connection = nil
                    connectedID = nil
                }
                break
            }
            if Task.isCancelled { break }
        }
        if statements.count > 1 {
            log.append(.init(text: "Finished in \(SQLResultsView.format(ms: Date().timeIntervalSince(scriptStart) * 1000))", kind: .notice))
        }
        results.show(grids: grids, log: log)
    }

    /// Selects the spot the server complained about.
    private func showError(_ e: PGServerError, range statementRange: NSRange, sql statementSQL: String) {
        let statement = (range: statementRange, sql: statementSQL)
        guard let tv = editor?.textView else { return }
        let ns = tv.string as NSString
        guard NSMaxRange(statement.range) <= ns.length, ns.substring(with: statement.range) == statement.sql else { return }
        var range = statement.range
        if let pos = e.position, pos >= 1 {
            let sql = statement.sql
            if let idx = sql.index(sql.startIndex, offsetBy: pos - 1, limitedBy: sql.endIndex) {
                let offset = sql.utf16.distance(from: sql.utf16.startIndex, to: idx.samePosition(in: sql.utf16) ?? sql.utf16.startIndex)
                let start = statement.range.location + offset
                var end = start
                while end < NSMaxRange(statement.range),
                      let scalar = UnicodeScalar(ns.character(at: end)),
                      CharacterSet.alphanumerics.contains(scalar) || scalar == "_" { end += 1 }
                range = NSRange(location: start, length: max(1, end - start))
            }
        }
        tv.setSelectedRange(range)
        tv.scrollRangeToVisible(range)
        tv.showFindIndicator(for: range)
    }

    /// Opens this tab's session if needed (asks for a password if none is saved).
    private func ensureConnected() async -> PGConnection? {
        guard let info = DBConnectionStore.connection(connectionID) else {
            let alert = NSAlert()
            alert.messageText = DBConnectionStore.all.isEmpty ? "Add a database connection first" : "Choose a connection for this tab"
            alert.informativeText = DBConnectionStore.all.isEmpty
                ? "Set up a PostgreSQL connection in Settings, then run again."
                : "Pick one from the menu in the bar above the editor."
            alert.addButton(withTitle: DBConnectionStore.all.isEmpty ? "Open Settings" : "OK")
            if alert.runModal() == .alertFirstButtonReturn && DBConnectionStore.all.isEmpty {
                ConnectionsWindowController.shared.show()
            }
            return nil
        }
        if let connection, connectedID == info.id, await connection.isOpen { return connection }
        if let connection { await connection.close() }
        connection = nil
        connectedID = nil

        do {
            let conn = try await DBConnectionStore.open(info)
            connection = conn
            connectedID = info.id
            connectedConfig = info
            serverVersion = await conn.serverVersion
            transactionStatus = await conn.transactionStatus
            navigator.consoleDidConnect()
            return conn
        } catch {
            let message = error.localizedDescription
            if message != DBConnectionStore.cancelledMessage {
                results.show(grids: [], log: [.init(text: message, kind: .error)])
            }
            return nil
        }
    }
}

private final class SQLBarBackground: NSView {
    override func draw(_ dirtyRect: NSRect) {
        Theme.barBackground.setFill()
        bounds.fill()
        Theme.separator.setFill()
        NSRect(x: 0, y: 0, width: bounds.width, height: 1).fill()
    }
}

// MARK: - Results

/// Bottom half of a SQL tab: one grid per result set, plus an Output log.
@MainActor
final class SQLResultsView: NSView, NSTableViewDataSource, NSTableViewDelegate {
    struct Grid {
        let title: String
        let result: PGResult
        let sql: String
        let milliseconds: Double
    }
    struct LogLine {
        enum Kind { case ok, error, notice }
        let text: String
        let kind: Kind
    }

    private let picker = NSSegmentedControl()
    private let pickerPopup = NSPopUpButton()
    private let infoLabel = NSTextField(labelWithString: "")
    private let tableScroll = NSScrollView()
    private let table = SQLGridTableView()
    private let logScroll = NSTextView.scrollableTextView()
    private var logView: NSTextView { logScroll.documentView as! NSTextView }
    private let placeholder = NSTextField(labelWithString: "Run a statement with ⌘↩ — or the whole script with ⇧⌘↩.")

    private var grids: [Grid] = []
    private var log: [LogLine] = []
    private var shown = -1          // index into grids; -1 = output log
    private var order: [Int] = []   // row order after sorting

    override init(frame: NSRect) {
        super.init(frame: frame)
        let headerHeight: CGFloat = 28
        let header = NSStackView()
        header.orientation = .horizontal
        header.alignment = .centerY
        header.spacing = 8
        header.edgeInsets = NSEdgeInsets(top: 0, left: 8, bottom: 0, right: 8)
        picker.controlSize = .small
        picker.font = .systemFont(ofSize: 11)
        picker.segmentStyle = .rounded
        picker.target = self
        picker.action = #selector(pickerChanged(_:))
        pickerPopup.controlSize = .small
        pickerPopup.font = .systemFont(ofSize: 11)
        pickerPopup.target = self
        pickerPopup.action = #selector(pickerChanged(_:))
        pickerPopup.isHidden = true
        infoLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        infoLabel.textColor = .secondaryLabelColor
        infoLabel.lineBreakMode = .byTruncatingTail
        infoLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let spacer = NSView()
        spacer.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)
        header.setViews([picker, pickerPopup, spacer, infoLabel], in: .leading)
        header.frame = NSRect(x: 0, y: frame.height - headerHeight, width: frame.width, height: headerHeight)
        header.autoresizingMask = [.width, .minYMargin]
        addSubview(header)

        let bodyFrame = NSRect(x: 0, y: 0, width: frame.width, height: frame.height - headerHeight)
        tableScroll.frame = bodyFrame
        tableScroll.autoresizingMask = [.width, .height]
        tableScroll.hasVerticalScroller = true
        tableScroll.hasHorizontalScroller = true
        tableScroll.autohidesScrollers = true
        tableScroll.borderType = .noBorder
        table.dataSource = self
        table.delegate = self
        table.usesAlternatingRowBackgroundColors = true
        table.gridStyleMask = [.solidVerticalGridLineMask, .solidHorizontalGridLineMask]
        table.columnAutoresizingStyle = .noColumnAutoresizing
        table.allowsMultipleSelection = true
        table.allowsColumnReordering = true
        table.rowSizeStyle = .custom
        table.rowHeight = 20
        table.intercellSpacing = .zero
        table.style = .plain
        table.copyProvider = { [weak self] headers in self?.copyText(withHeaders: headers) }
        table.cellProvider = { [weak self] row, column in self?.cellValue(row: row, column: column) }
        tableScroll.documentView = table
        addSubview(tableScroll)

        logScroll.frame = bodyFrame
        logScroll.autoresizingMask = [.width, .height]
        logView.isEditable = false
        logView.font = Prefs.editorFont
        logView.textContainerInset = NSSize(width: 6, height: 6)
        addSubview(logScroll)

        placeholder.textColor = .tertiaryLabelColor
        placeholder.alignment = .center
        placeholder.frame = NSRect(x: 0, y: bodyFrame.midY - 10, width: frame.width, height: 20)
        placeholder.autoresizingMask = [.width, .minYMargin, .maxYMargin]
        addSubview(placeholder)

        show(grids: [], log: [])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    static func format(ms: Double) -> String {
        ms < 1000 ? String(format: "%.0f ms", ms) : String(format: "%.2f s", ms / 1000)
    }

    func show(grids: [Grid], log: [LogLine]) {
        self.grids = grids
        self.log = log
        let titles = grids.map { $0.title } + ["Output"]
        let usePopup = titles.count > 6
        picker.isHidden = usePopup || (grids.isEmpty && log.isEmpty)
        pickerPopup.isHidden = !usePopup
        picker.segmentCount = titles.count
        for (i, t) in titles.enumerated() {
            picker.setLabel(t, forSegment: i)
            picker.setWidth(0, forSegment: i)
        }
        pickerPopup.removeAllItems()
        pickerPopup.addItems(withTitles: titles)

        // Show the output when something failed, otherwise the last result set.
        let failed = log.contains { $0.kind == .error }
        select(failed || grids.isEmpty ? -1 : grids.count - 1)
        placeholder.isHidden = !(grids.isEmpty && log.isEmpty)
        if !placeholder.isHidden { tableScroll.isHidden = true; logScroll.isHidden = true; infoLabel.stringValue = "" }
    }

    @objc private func pickerChanged(_ sender: Any?) {
        let i = (sender as? NSPopUpButton)?.indexOfSelectedItem ?? picker.selectedSegment
        select(i >= grids.count ? -1 : i)
    }

    private func select(_ index: Int) {
        shown = index
        let segment = index < 0 ? grids.count : index
        if picker.segmentCount > segment { picker.selectedSegment = segment }
        if pickerPopup.numberOfItems > segment { pickerPopup.selectItem(at: segment) }
        if index < 0 {
            tableScroll.isHidden = true
            logScroll.isHidden = false
            renderLog()
            let errors = log.filter { $0.kind == .error }.count
            infoLabel.stringValue = errors > 0 ? "\(errors) error\(errors == 1 ? "" : "s")" : ""
            infoLabel.textColor = errors > 0 ? .systemRed : .secondaryLabelColor
        } else {
            logScroll.isHidden = true
            tableScroll.isHidden = false
            loadGrid(grids[index])
        }
    }

    private func renderLog() {
        let out = NSMutableAttributedString()
        let font = Prefs.editorFont
        for line in log {
            let color: NSColor = line.kind == .error ? .systemRed : (line.kind == .notice ? .secondaryLabelColor : .labelColor)
            out.append(NSAttributedString(string: line.text + "\n", attributes: [.font: font, .foregroundColor: color]))
        }
        logView.textStorage?.setAttributedString(out)
    }

    // MARK: Grid

    private var current: PGResult? { grids.indices.contains(shown) ? grids[shown].result : nil }

    private func loadGrid(_ grid: Grid) {
        let r = grid.result
        for c in table.tableColumns { table.removeTableColumn(c) }
        table.sortDescriptors = []
        let num = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("#"))
        num.title = ""
        num.width = CGFloat(max(3, String(r.rows.count).count)) * 8 + 16
        num.isEditable = false
        table.addTableColumn(num)
        for (i, col) in r.columns.enumerated() {
            let c = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("\(i)"))
            c.title = col.name
            c.headerToolTip = "\(col.name) — type OID \(col.typeOID)"
            c.minWidth = 40
            c.width = width(column: i, in: r)
            c.sortDescriptorPrototype = NSSortDescriptor(key: "\(i)", ascending: true)
            table.addTableColumn(c)
        }
        order = Array(r.rows.indices)
        table.reloadData()
        table.scrollRowToVisible(0)
        var info = "\(r.totalRows) row\(r.totalRows == 1 ? "" : "s")"
        if r.rows.count < r.totalRows { info += " (showing first \(r.rows.count))" }
        infoLabel.stringValue = info + "  ·  " + SQLResultsView.format(ms: grid.milliseconds)
        infoLabel.textColor = .secondaryLabelColor
    }

    private func width(column: Int, in r: PGResult) -> CGFloat {
        let font = NSFont.systemFont(ofSize: 12)
        var w = (r.columns[column].name as NSString).size(withAttributes: [.font: NSFont.boldSystemFont(ofSize: 12)]).width + 24
        for row in r.rows.prefix(200) {
            let v = (row[column] ?? "NULL").prefix(80)
            w = max(w, (String(v) as NSString).size(withAttributes: [.font: font]).width + 14)
        }
        return min(max(w, 50), 400)
    }

    func numberOfRows(in tableView: NSTableView) -> Int { current == nil ? 0 : order.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let r = current, let tableColumn, order.indices.contains(row) else { return nil }
        let isNumber = tableColumn.identifier.rawValue == "#"
        let id = NSUserInterfaceItemIdentifier(isNumber ? "num" : "cell")
        let field = (tableView.makeView(withIdentifier: id, owner: self) as? NSTextField) ?? {
            let f = NSTextField(labelWithString: "")
            f.identifier = id
            f.lineBreakMode = .byTruncatingTail
            f.cell?.usesSingleLineMode = true
            if isNumber {
                f.alignment = .right
                f.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
                f.textColor = .secondaryLabelColor
            }
            return f
        }()
        if isNumber {
            field.stringValue = "\(order[row] + 1)"
            return field
        }
        let col = Int(tableColumn.identifier.rawValue) ?? 0
        let value = col < r.rows[order[row]].count ? r.rows[order[row]][col] : nil
        if let value {
            field.stringValue = value.replacingOccurrences(of: "\n", with: "⏎")
            field.font = .systemFont(ofSize: 12)
            field.textColor = .labelColor
            field.toolTip = value.count > 40 || value.contains("\n") ? String(value.prefix(2000)) : nil
        } else {
            field.stringValue = "NULL"
            field.font = NSFontManager.shared.convert(.systemFont(ofSize: 11), toHaveTrait: .italicFontMask)
            field.textColor = .tertiaryLabelColor
            field.toolTip = nil
        }
        field.alignment = col < r.columns.count && r.columns[col].isNumeric ? .right : .natural
        return field
    }

    func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
        guard let r = current else { return }
        order = Array(r.rows.indices)
        if let sd = tableView.sortDescriptors.first, let key = sd.key, let col = Int(key) {
            let numeric = col < r.columns.count && r.columns[col].isNumeric
            let rows = r.rows
            order.sort { a, b in
                let x = col < rows[a].count ? rows[a][col] : nil
                let y = col < rows[b].count ? rows[b][col] : nil
                guard let x else { return y != nil ? !sd.ascending : a < b }   // NULLs last when ascending
                guard let y else { return sd.ascending }
                let result: ComparisonResult
                if numeric, let dx = Double(x), let dy = Double(y) {
                    result = dx < dy ? .orderedAscending : (dx > dy ? .orderedDescending : .orderedSame)
                } else {
                    result = x.localizedStandardCompare(y)
                }
                if result == .orderedSame { return a < b }
                return sd.ascending ? result == .orderedAscending : result == .orderedDescending
            }
        }
        tableView.reloadData()
    }

    private func cellValue(row: Int, column: Int) -> String? {
        guard let r = current, order.indices.contains(row), column >= 1,
              let col = Int(table.tableColumns[column].identifier.rawValue) else { return nil }
        let values = r.rows[order[row]]
        return col < values.count ? (values[col] ?? "") : ""
    }

    /// Selected rows as tab-separated text (visible column order).
    private func copyText(withHeaders: Bool) -> String? {
        guard let r = current, !table.selectedRowIndexes.isEmpty else { return nil }
        let cols = table.tableColumns.compactMap { Int($0.identifier.rawValue) }
        func clean(_ s: String) -> String {
            s.replacingOccurrences(of: "\t", with: " ").replacingOccurrences(of: "\r\n", with: " ").replacingOccurrences(of: "\n", with: " ")
        }
        var lines: [String] = []
        if withHeaders { lines.append(cols.map { clean(r.columns[$0].name) }.joined(separator: "\t")) }
        for row in table.selectedRowIndexes where order.indices.contains(row) {
            let values = r.rows[order[row]]
            lines.append(cols.map { $0 < values.count ? clean(values[$0] ?? "") : "" }.joined(separator: "\t"))
        }
        return lines.joined(separator: "\n")
    }
}

/// Result grid table: ⌘C copies the selected rows; right-click offers more copy options.
@MainActor
final class SQLGridTableView: NSTableView {
    var copyProvider: ((Bool) -> String?)?
    var cellProvider: ((Int, Int) -> String?)?

    @objc func copy(_ sender: Any?) {
        guard let text = copyProvider?(false) else { NSSound.beep(); return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    @objc private func copyWithHeaders(_ sender: Any?) {
        guard let text = copyProvider?(true) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    @objc private func copyCell(_ sender: NSMenuItem) {
        guard let pair = sender.representedObject as? [Int], pair.count == 2,
              let text = cellProvider?(pair[0], pair[1]) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let point = convert(event.locationInWindow, from: nil)
        let row = self.row(at: point), column = self.column(at: point)
        guard row >= 0 else { return nil }
        if !selectedRowIndexes.contains(row) { selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false) }
        let menu = NSMenu()
        if column >= 1 {
            let cell = NSMenuItem(title: "Copy Cell Value", action: #selector(copyCell(_:)), keyEquivalent: "")
            cell.representedObject = [row, column]
            cell.target = self
            menu.addItem(cell)
        }
        let rows = NSMenuItem(title: selectedRowIndexes.count > 1 ? "Copy Rows" : "Copy Row", action: #selector(copy(_:)), keyEquivalent: "")
        rows.target = self
        menu.addItem(rows)
        let headers = NSMenuItem(title: "Copy with Column Names", action: #selector(copyWithHeaders(_:)), keyEquivalent: "")
        headers.target = self
        menu.addItem(headers)
        return menu
    }
}
