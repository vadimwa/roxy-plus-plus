import AppKit

/// One item in the database navigator tree. Children load on first expand.
@MainActor
final class DBNode {
    enum Kind {
        case connection, databases, database, schemas, schema, tables, views, functions, indexes
        case table, view, materializedView, foreignTable, function, column, index, message
    }
    let kind: Kind
    var title: String
    var detail = ""
    var tooltip: String?
    var database = ""
    var schema = ""
    var table = ""
    var isPrimaryKey = false
    var isError = false
    var isCurrentDatabase = false
    weak var parent: DBNode?
    /// nil = not loaded yet.
    var children: [DBNode]?
    var isLoading = false

    init(_ kind: Kind, _ title: String, parent: DBNode?) {
        self.kind = kind
        self.title = title
        self.parent = parent
        database = parent?.database ?? ""
        schema = parent?.schema ?? ""
        table = parent?.table ?? ""
    }

    var isExpandable: Bool {
        switch kind {
        case .column, .index, .function, .message: return false
        default: return true
        }
    }

    var isRelation: Bool { [.table, .view, .materializedView, .foreignTable].contains(kind) }

    /// schema.table (quoted when needed).
    var qualifiedName: String { SQLIdent.quote(schema) + "." + SQLIdent.quote(table) }
}

enum SQLIdent {
    private static let reserved: Set<String> = [
        "all", "analyse", "analyze", "and", "any", "array", "as", "asc", "asymmetric", "both", "case", "cast", "check",
        "collate", "column", "constraint", "create", "current_catalog", "current_date", "current_role", "current_time",
        "current_timestamp", "current_user", "default", "deferrable", "desc", "distinct", "do", "else", "end", "except",
        "false", "fetch", "for", "foreign", "from", "grant", "group", "having", "in", "initially", "intersect", "into",
        "lateral", "leading", "limit", "localtime", "localtimestamp", "not", "null", "offset", "on", "only", "or", "order",
        "placing", "primary", "references", "returning", "select", "session_user", "some", "symmetric", "table", "then",
        "to", "trailing", "true", "union", "unique", "user", "using", "variadic", "when", "where", "window", "with",
    ]

    /// Quotes an identifier only when PostgreSQL needs it (capitals, spaces, keywords…).
    static func quote(_ name: String) -> String {
        let simple = name.range(of: "^[a-z_][a-z0-9_$]*$", options: .regularExpression) != nil
        if simple && !reserved.contains(name) { return name }
        return "\"" + name.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    /// A string literal for metadata queries.
    static func literal(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "''") + "'"
    }

    /// 8192 → "8K", 5_872_025 → "5.6M" (like DBeaver).
    static func size(_ bytesText: String?) -> String {
        guard let bytesText, let bytes = Double(bytesText) else { return "" }
        let units = ["B", "K", "M", "G", "T", "P"]
        var value = bytes
        var unit = 0
        while value >= 1024 && unit < units.count - 1 { value /= 1024; unit += 1 }
        if unit == 0 { return "\(Int(value))B" }
        return value < 10 ? String(format: "%.1f%@", value, units[unit]).replacingOccurrences(of: ".0", with: "")
                          : "\(Int(value.rounded()))\(units[unit])"
    }
}

/// DBeaver-style tree on the left of a SQL tab: databases ▸ schemas ▸ tables ▸ columns.
/// Uses its own database sessions (one per database browsed), so browsing works while a query runs.
@MainActor
final class SQLNavigatorView: NSView, NSOutlineViewDataSource, NSOutlineViewDelegate, NSMenuDelegate {
    private let outline = NSOutlineView()
    private let scroll = NSScrollView()
    private var root: DBNode?
    private var sessions: [String: PGConnection] = [:]
    private var opening: [String: Task<PGConnection, Error>] = [:]
    private var autoExpanding = false
    private var hasExpanded = false

    /// Show `sql` in the results panel; `database` is where the object lives.
    var onPreview: ((_ sql: String, _ title: String, _ database: String) -> Void)?
    /// Insert text at the editor's caret.
    var onInsert: ((String) -> Void)?

    var connectionID: UUID? {
        didSet { if oldValue != connectionID { reset() } }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        let headerHeight: CGFloat = 26
        let title = NSTextField(labelWithString: "Navigator")
        title.font = .systemFont(ofSize: 11, weight: .semibold)
        title.textColor = .secondaryLabelColor
        let refresh = NSButton(image: NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: "Refresh")!,
                               target: self, action: #selector(refreshSelected(_:)))
        refresh.isBordered = false
        refresh.toolTip = "Refresh the selected item (or everything)"
        let collapse = NSButton(image: NSImage(systemSymbolName: "arrow.down.right.and.arrow.up.left", accessibilityDescription: "Collapse All")!,
                                target: self, action: #selector(collapseAll(_:)))
        collapse.isBordered = false
        collapse.toolTip = "Collapse all"
        let spacer = NSView()
        spacer.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)
        let header = NSStackView(views: [title, spacer, collapse, refresh])
        header.orientation = .horizontal
        header.spacing = 6
        header.edgeInsets = NSEdgeInsets(top: 0, left: 10, bottom: 0, right: 8)
        header.frame = NSRect(x: 0, y: frame.height - headerHeight, width: frame.width, height: headerHeight)
        header.autoresizingMask = [.width, .minYMargin]
        addSubview(header)

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("node"))
        column.resizingMask = .autoresizingMask
        outline.addTableColumn(column)
        outline.outlineTableColumn = column
        outline.headerView = nil
        outline.dataSource = self
        outline.delegate = self
        outline.rowHeight = 20
        outline.indentationPerLevel = 12
        outline.style = .sourceList
        outline.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        outline.target = self
        outline.doubleAction = #selector(doubleClicked(_:))
        outline.setDraggingSourceOperationMask(.copy, forLocal: false)
        let menu = NSMenu()
        menu.delegate = self
        outline.menu = menu

        scroll.frame = NSRect(x: 0, y: 0, width: frame.width, height: frame.height - headerHeight)
        scroll.autoresizingMask = [.width, .height]
        scroll.documentView = outline
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        addSubview(scroll)
        outline.sizeLastColumnToFit()
        reset()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func draw(_ dirtyRect: NSRect) {
        Theme.gutterBackground.setFill()
        bounds.fill()
    }

    // MARK: Sessions

    func shutdown() {
        for task in opening.values { task.cancel() }
        opening = [:]
        let all = Array(sessions.values)
        sessions = [:]
        Task { for s in all { await s.close() } }
    }

    private func reset() {
        shutdown()
        hasExpanded = false
        autoExpanding = false
        if let info = DBConnectionStore.connection(connectionID) {
            let node = DBNode(.connection, info.name, parent: nil)
            node.detail = "\(info.host):\(info.port)"
            node.tooltip = info.summary
            node.database = info.database
            root = node
        } else {
            let node = DBNode(.message, DBConnectionStore.all.isEmpty ? "Add a connection in Settings (⌘,)" : "Choose a connection above", parent: nil)
            root = node
        }
        outline.reloadData()
    }

    /// The tab ran its first query: open the tree the way DBeaver does.
    func consoleDidConnect() {
        guard !hasExpanded, let root, root.kind == .connection, !isHidden else { return }
        autoExpanding = true
        outline.expandItem(root)
    }

    /// A session to `database` (opened on demand).
    func session(for database: String) async throws -> PGConnection {
        if let s = sessions[database], await s.isOpen { return s }
        if let task = opening[database] { return try await task.value }
        guard let info = DBConnectionStore.connection(connectionID) else { throw PGClientError("No connection chosen.") }
        let task = Task { try await DBConnectionStore.open(info, database: database) }
        opening[database] = task
        defer { opening[database] = nil }
        let s = try await task.value
        sessions[database] = s
        return s
    }

    private func query(_ sql: String, in database: String) async throws -> [[String?]] {
        let conn = try await session(for: database)
        let out = try await conn.run(sql)
        if let e = out.error { throw e }
        return out.results.last?.rows ?? []
    }

    // MARK: Loading

    private func load(_ node: DBNode) {
        guard node.children == nil, !node.isLoading else { return }
        node.isLoading = true
        let placeholder = DBNode(.message, "Loading…", parent: node)
        node.children = [placeholder]
        outline.reloadItem(node, reloadChildren: true)
        Task {
            do {
                let children = try await fetchChildren(node)
                node.children = children.isEmpty ? [DBNode(.message, "(empty)", parent: node)] : children
            } catch {
                let message = error.localizedDescription
                if message == DBConnectionStore.cancelledMessage {
                    node.children = nil
                    node.isLoading = false
                    outline.reloadItem(node, reloadChildren: true)
                    outline.collapseItem(node)
                    autoExpanding = false
                    return
                }
                let err = DBNode(.message, message, parent: node)
                err.isError = true
                err.tooltip = message
                node.children = [err]
                autoExpanding = false
            }
            node.isLoading = false
            outline.reloadItem(node, reloadChildren: true)
            if autoExpanding, let next = node.children?.first(where: { autoExpandTarget($0) }) {
                outline.expandItem(next)
                if next.kind == .tables { autoExpanding = false }
            } else if autoExpanding, node.kind != .connection {
                autoExpanding = false
            }
        }
    }

    /// Which child to open next when following the default path: Databases ▸ current ▸ Schemas ▸ public ▸ Tables.
    private func autoExpandTarget(_ n: DBNode) -> Bool {
        switch n.kind {
        case .databases, .schemas, .tables: return true
        case .database: return n.isCurrentDatabase
        case .schema:
            let siblings = n.parent?.children ?? []
            return n.title == "public" || (!siblings.contains { $0.title == "public" } && siblings.first === n)
        default: return false
        }
    }

    private func fetchChildren(_ node: DBNode) async throws -> [DBNode] {
        let db = node.database
        switch node.kind {
        case .connection:
            return [DBNode(.databases, "Databases", parent: node)]

        case .databases:
            let rows = try await query("""
                select datname, pg_database_size(oid)::text from pg_database
                where datallowconn and not datistemplate order by datname
                """, in: db)
            return rows.map { r in
                let n = DBNode(.database, r[0] ?? "", parent: node)
                n.database = n.title
                n.detail = SQLIdent.size(r[1])
                n.isCurrentDatabase = n.title == node.database
                return n
            }

        case .database:
            return [DBNode(.schemas, "Schemas", parent: node)]

        case .schemas:
            let rows = try await query("""
                select nspname, obj_description(oid, 'pg_namespace') from pg_namespace
                where nspname !~ '^pg_' and nspname <> 'information_schema'
                order by nspname <> 'public', nspname
                """, in: db)
            return rows.map { r in
                let n = DBNode(.schema, r[0] ?? "", parent: node)
                n.schema = n.title
                n.tooltip = r[1]
                return n
            }

        case .schema:
            return [DBNode(.tables, "Tables", parent: node), DBNode(.views, "Views", parent: node),
                    DBNode(.functions, "Functions", parent: node)]

        case .tables, .views:
            let kinds = node.kind == .tables ? "'r','p','f'" : "'v','m'"
            let rows = try await query("""
                select c.relname, c.relkind::text, pg_total_relation_size(c.oid)::text,
                       greatest(c.reltuples, 0)::bigint::text, obj_description(c.oid, 'pg_class')
                from pg_class c join pg_namespace n on n.oid = c.relnamespace
                where n.nspname = \(SQLIdent.literal(node.schema)) and c.relkind in (\(kinds))
                  and not c.relispartition
                order by c.relname
                """, in: db)
            return rows.map { r in
                let kind: DBNode.Kind
                switch r[1] {
                case "v": kind = .view
                case "m": kind = .materializedView
                case "f": kind = .foreignTable
                default: kind = .table
                }
                let n = DBNode(kind, r[0] ?? "", parent: node)
                n.table = n.title
                n.detail = kind == .view ? "" : SQLIdent.size(r[2])
                var tip = n.qualifiedName
                if kind == .table || kind == .materializedView, let est = r[3], est != "0" { tip += "\n≈ \(est) rows" }
                if let comment = r[4], !comment.isEmpty { tip += "\n" + comment }
                n.tooltip = tip
                return n
            }

        case .functions:
            let rows = try await query("""
                select p.proname, pg_get_function_identity_arguments(p.oid),
                       pg_get_function_result(p.oid)
                from pg_proc p join pg_namespace n on n.oid = p.pronamespace
                where n.nspname = \(SQLIdent.literal(node.schema)) and p.prokind in ('f', 'p')
                order by 1, 2
                """, in: db)
            return rows.map { r in
                let n = DBNode(.function, "\(r[0] ?? "")(\(r[1] ?? ""))", parent: node)
                n.table = r[0] ?? ""
                n.detail = r[2] ?? ""
                n.tooltip = "\(node.schema).\(n.title)" + (r[2].map { " → \($0)" } ?? "")
                return n
            }

        case .table, .view, .materializedView, .foreignTable:
            let rel = "(\(SQLIdent.literal(node.qualifiedName)))::regclass"
            let cols = try await query("""
                select a.attname, format_type(a.atttypid, a.atttypmod), a.attnotnull::text,
                       coalesce((select true from pg_index i where i.indrelid = a.attrelid and i.indisprimary
                                 and a.attnum = any(i.indkey)), false)::text,
                       col_description(a.attrelid, a.attnum)
                from pg_attribute a
                where a.attrelid = \(rel) and a.attnum > 0 and not a.attisdropped
                order by a.attnum
                """, in: db)
            var children = cols.map { r -> DBNode in
                let n = DBNode(.column, r[0] ?? "", parent: node)
                n.detail = r[1] ?? ""
                n.isPrimaryKey = r[3] == "true"
                var tip = "\(n.title) \(n.detail)" + (r[2] == "true" ? " not null" : "") + (n.isPrimaryKey ? "\nprimary key" : "")
                if let comment = r[4], !comment.isEmpty { tip += "\n" + comment }
                n.tooltip = tip
                return n
            }
            if node.kind == .table || node.kind == .materializedView {
                let idx = try await query("""
                    select c.relname, pg_get_indexdef(i.indexrelid), pg_relation_size(i.indexrelid)::text
                    from pg_index i join pg_class c on c.oid = i.indexrelid
                    where i.indrelid = \(rel) order by i.indisprimary desc, c.relname
                    """, in: db)
                if !idx.isEmpty {
                    let folder = DBNode(.indexes, "Indexes", parent: node)
                    folder.children = idx.map { r in
                        let n = DBNode(.index, r[0] ?? "", parent: folder)
                        n.detail = SQLIdent.size(r[2])
                        n.tooltip = r[1]
                        return n
                    }
                    children.append(folder)
                }
            }
            return children

        default:
            return []
        }
    }

    // MARK: Outline data source

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        guard let node = item as? DBNode else { return root == nil ? 0 : 1 }
        return node.children?.count ?? 0
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        guard let node = item as? DBNode else { return root! }
        return node.children![index]
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        (item as? DBNode)?.isExpandable ?? false
    }

    func outlineViewItemWillExpand(_ notification: Notification) {
        guard let node = notification.userInfo?["NSObject"] as? DBNode else { return }
        if node.kind == .connection && !hasExpanded {
            hasExpanded = true
            autoExpanding = true
        }
        load(node)
    }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let node = item as? DBNode else { return nil }
        let cell = (outlineView.makeView(withIdentifier: NavigatorCellView.id, owner: self) as? NavigatorCellView) ?? NavigatorCellView()
        cell.configure(node)
        return cell
    }

    func outlineView(_ outlineView: NSOutlineView, pasteboardWriterForItem item: Any) -> NSPasteboardWriting? {
        guard let node = item as? DBNode, let text = insertText(for: node) else { return nil }
        return text as NSString
    }

    // MARK: Actions

    private func insertText(for node: DBNode) -> String? {
        switch node.kind {
        case .table, .view, .materializedView, .foreignTable: return node.qualifiedName
        case .column: return SQLIdent.quote(node.title)
        case .schema: return SQLIdent.quote(node.schema)
        case .database: return SQLIdent.quote(node.title)
        case .function: return SQLIdent.quote(node.schema) + "." + SQLIdent.quote(node.table)
        case .index: return SQLIdent.quote(node.schema) + "." + SQLIdent.quote(node.title)
        default: return nil
        }
    }

    private var clickedNode: DBNode? {
        let row = outline.clickedRow >= 0 ? outline.clickedRow : outline.selectedRow
        return outline.item(atRow: row) as? DBNode
    }

    @objc private func doubleClicked(_ sender: Any?) {
        guard let node = clickedNode else { return }
        if node.isRelation {
            previewRows(node)
        } else if let text = insertText(for: node), node.kind == .column || node.kind == .function {
            onInsert?(text)
        } else if node.isExpandable {
            if outline.isItemExpanded(node) { outline.collapseItem(node) } else { outline.expandItem(node) }
        }
    }

    private func previewRows(_ node: DBNode) {
        onPreview?("select * from \(node.qualifiedName) limit 200", node.title, node.database)
    }

    @objc private func selectRows(_ sender: NSMenuItem) {
        if let node = sender.representedObject as? DBNode { previewRows(node) }
    }

    @objc private func countRows(_ sender: NSMenuItem) {
        guard let node = sender.representedObject as? DBNode else { return }
        onPreview?("select count(*) from \(node.qualifiedName)", node.title, node.database)
    }

    @objc private func insertName(_ sender: NSMenuItem) {
        if let node = sender.representedObject as? DBNode, let text = insertText(for: node) { onInsert?(text) }
    }

    @objc private func copyName(_ sender: NSMenuItem) {
        guard let node = sender.representedObject as? DBNode else { return }
        let text = insertText(for: node) ?? node.title
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    @objc private func generateSelect(_ sender: NSMenuItem) {
        guard let node = sender.representedObject as? DBNode else { return }
        Task {
            var columns = node.children?.filter { $0.kind == .column }.map { $0.title } ?? []
            if columns.isEmpty {
                columns = (try? await fetchChildren(node))?.filter { $0.kind == .column }.map { $0.title } ?? []
            }
            let list = columns.isEmpty ? "*" : columns.map { SQLIdent.quote($0) }.joined(separator: ", ")
            onInsert?("select \(list)\nfrom \(node.qualifiedName);\n")
        }
    }

    @objc private func refreshNode(_ sender: NSMenuItem) {
        if let node = sender.representedObject as? DBNode { refresh(node) }
    }

    @objc private func refreshSelected(_ sender: Any?) {
        var node = outline.item(atRow: outline.selectedRow) as? DBNode
        while let n = node, !n.isExpandable || n.kind == .message { node = n.parent }
        if let node { refresh(node) } else { reset() }
    }

    @objc private func collapseAll(_ sender: Any?) {
        outline.collapseItem(nil, collapseChildren: true)
    }

    private func refresh(_ node: DBNode) {
        guard node.isExpandable, node.kind != .message else { return }
        let wasExpanded = outline.isItemExpanded(node)
        node.children = nil
        node.isLoading = false
        outline.reloadItem(node, reloadChildren: true)
        if wasExpanded {
            outline.collapseItem(node)
            outline.expandItem(node)
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        guard let node = clickedNode, node.kind != .message else { return }
        func item(_ title: String, _ action: Selector) {
            let i = NSMenuItem(title: title, action: action, keyEquivalent: "")
            i.target = self
            i.representedObject = node
            menu.addItem(i)
        }
        if node.isRelation {
            item("Select First 200 Rows", #selector(selectRows(_:)))
            item("Count Rows", #selector(countRows(_:)))
            item("Generate SELECT", #selector(generateSelect(_:)))
            menu.addItem(.separator())
        }
        if insertText(for: node) != nil {
            item("Insert Name", #selector(insertName(_:)))
        }
        item("Copy Name", #selector(copyName(_:)))
        if node.isExpandable {
            menu.addItem(.separator())
            item("Refresh", #selector(refreshNode(_:)))
        }
    }
}

/// Icon + name + right-aligned detail (size or type).
private final class NavigatorCellView: NSTableCellView {
    static let id = NSUserInterfaceItemIdentifier("navigatorCell")
    private let icon = NSImageView()
    private let title = NSTextField(labelWithString: "")
    private let detail = NSTextField(labelWithString: "")

    init() {
        super.init(frame: .zero)
        identifier = NavigatorCellView.id
        imageView = icon
        textField = title
        title.lineBreakMode = .byTruncatingTail
        title.font = .systemFont(ofSize: 12)
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        detail.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
        detail.textColor = .secondaryLabelColor
        detail.alignment = .right
        detail.lineBreakMode = .byTruncatingHead
        detail.setContentHuggingPriority(.required, for: .horizontal)
        detail.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        for v in [icon, title, detail] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 16),
            icon.heightAnchor.constraint(equalToConstant: 16),
            title.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 5),
            title.centerYAnchor.constraint(equalTo: centerYAnchor),
            detail.leadingAnchor.constraint(greaterThanOrEqualTo: title.trailingAnchor, constant: 6),
            detail.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            detail.centerYAnchor.constraint(equalTo: centerYAnchor),
            detail.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, multiplier: 0.45),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func configure(_ node: DBNode) {
        title.stringValue = node.title
        detail.stringValue = node.detail
        toolTip = node.tooltip
        title.font = node.isCurrentDatabase || node.kind == .connection || (node.kind == .schema && node.title == "public")
            ? .systemFont(ofSize: 12, weight: .semibold) : .systemFont(ofSize: 12)
        title.textColor = node.isError ? .systemRed : (node.kind == .message ? .secondaryLabelColor : .labelColor)
        let (symbol, color): (String, NSColor) = {
            switch node.kind {
            case .connection: return ("server.rack", .systemGray)
            case .databases, .schemas, .tables, .views, .functions, .indexes: return ("folder.fill", .systemOrange)
            case .database: return ("cylinder.fill", .systemBlue)
            case .schema: return ("square.stack.3d.up.fill", .systemTeal)
            case .table, .foreignTable: return ("tablecells", .systemBlue)
            case .view: return ("eye", .systemPurple)
            case .materializedView: return ("tablecells.fill", .systemPurple)
            case .function: return ("function", .systemGreen)
            case .column: return node.isPrimaryKey ? ("key.fill", .systemYellow) : ("circle.fill", .tertiaryLabelColor)
            case .index: return ("number", .systemGray)
            case .message: return node.isError ? ("exclamationmark.triangle.fill", .systemRed) : ("ellipsis", .tertiaryLabelColor)
            }
        }()
        let config = NSImage.SymbolConfiguration(pointSize: node.kind == .column && !node.isPrimaryKey ? 6 : 12, weight: .regular)
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?.withSymbolConfiguration(config)
        icon.contentTintColor = color
    }
}
