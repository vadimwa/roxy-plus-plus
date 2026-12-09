import AppKit
import Security

/// A saved database connection. Passwords are kept in the macOS Keychain, not in this file.
struct DBConnection: Codable, Equatable {
    var id = UUID()
    var name = "New Connection"
    var kind = "postgresql"
    var host = "localhost"
    var port = 5432
    var database = "postgres"
    var user = "postgres"
    var sslMode: PGConfig.SSLMode = .prefer
    var savePassword = true

    var summary: String { "\(user)@\(host):\(port)/\(database)" }
}

extension Notification.Name {
    static let dbConnectionsChanged = Notification.Name("MacPadDBConnectionsChanged")
}

/// Saved connections (~/Library/Application Support/MacPad/connections.json) + Keychain passwords.
@MainActor
enum DBConnectionStore {
    private static var fileURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("MacPad/connections.json")
    }

    private static var cache: [DBConnection]?
    /// Passwords typed this session for connections that don't save them.
    private static var sessionPasswords: [UUID: String] = [:]

    static var all: [DBConnection] {
        if let cache { return cache }
        let list = (try? Data(contentsOf: fileURL)).flatMap { try? JSONDecoder().decode([DBConnection].self, from: $0) } ?? []
        cache = list
        return list
    }

    static func connection(_ id: UUID?) -> DBConnection? {
        guard let id else { return nil }
        return all.first { $0.id == id }
    }

    static func save(_ list: [DBConnection]) {
        cache = list
        try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(list) { try? data.write(to: fileURL, options: .atomic) }
        NotificationCenter.default.post(name: .dbConnectionsChanged, object: nil)
    }

    static var lastUsedID: UUID? {
        get { UserDefaults.standard.string(forKey: "lastDBConnection").flatMap(UUID.init(uuidString:)) }
        set { UserDefaults.standard.set(newValue?.uuidString, forKey: "lastDBConnection") }
    }

    // MARK: Passwords

    private static let service = "roxy++ database connection"

    static func password(for id: UUID) -> String? {
        if let p = sessionPasswords[id] { return p }
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: service,
                                    kSecAttrAccount as String: id.uuidString,
                                    kSecReturnData as String: true,
                                    kSecMatchLimit as String: kSecMatchLimitOne]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func setPassword(_ password: String?, for id: UUID, remember: Bool) {
        let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                   kSecAttrService as String: service,
                                   kSecAttrAccount as String: id.uuidString]
        SecItemDelete(base as CFDictionary)
        sessionPasswords[id] = nil
        guard let password else { return }
        if remember {
            var add = base
            add[kSecValueData as String] = Data(password.utf8)
            add[kSecAttrLabel as String] = "roxy++ — \(connection(id)?.name ?? "database")"
            SecItemAdd(add as CFDictionary, nil)
        } else {
            sessionPasswords[id] = password
        }
    }

    static func forgetSessionPassword(_ id: UUID) { sessionPasswords[id] = nil }

    static let cancelledMessage = "Cancelled."

    /// Opens a session for a saved connection (optionally another database on the same server),
    /// asking for the password when none is saved or the saved one is rejected.
    static func open(_ info: DBConnection, database: String? = nil) async throws -> PGConnection {
        // No saved password: servers that trust local users need none; otherwise we ask after the first try.
        var password = password(for: info.id)
        if password == nil && !info.savePassword {
            guard let pw = askPassword(for: info) else { throw PGClientError(cancelledMessage) }
            password = pw
        }
        for attempt in 0..<2 {
            var config = config(for: info, password: password ?? "")
            if let database { config.database = database }
            let conn = PGConnection(config: config)
            do {
                try await conn.open()
                return conn
            } catch {
                let message = error.localizedDescription
                if attempt == 0, message.hasPrefix("Login failed") {
                    guard let pw = askPassword(for: info, message: (password ?? "").isEmpty
                        ? "The server needs a password for \(info.summary)."
                        : message + "\n\nTry the password again:") else { throw PGClientError(cancelledMessage) }
                    password = pw
                    continue
                }
                throw error
            }
        }
        throw PGClientError("Login failed.")
    }

    static func config(for c: DBConnection, password: String) -> PGConfig {
        PGConfig(host: c.host, port: c.port, database: c.database, user: c.user, password: password, sslMode: c.sslMode)
    }

    /// Asks for a password (used when it isn't saved, or the saved one was rejected).
    static func askPassword(for c: DBConnection, message: String? = nil) -> String? {
        let alert = NSAlert()
        alert.messageText = "Password for “\(c.name)”"
        alert.informativeText = message ?? "Enter the password for \(c.summary)."
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        let remember = NSButton(checkboxWithTitle: "Save password in Keychain", target: nil, action: nil)
        remember.state = c.savePassword ? .on : .off
        let stack = NSStackView(views: [field, remember])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.frame = NSRect(x: 0, y: 0, width: 260, height: 52)
        alert.accessoryView = stack
        alert.addButton(withTitle: "Connect")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        let pw = field.stringValue
        var list = all
        if let i = list.firstIndex(where: { $0.id == c.id }), list[i].savePassword != (remember.state == .on) {
            list[i].savePassword = remember.state == .on
            save(list)
        }
        setPassword(pw, for: c.id, remember: remember.state == .on)
        return pw
    }
}

// MARK: - Settings window

/// Settings ▸ Database Connections: list on the left, details on the right.
@MainActor
final class ConnectionsWindowController: NSWindowController, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate {
    static let shared = ConnectionsWindowController()

    private var list: [DBConnection] = []
    private let table = NSTableView()
    private let nameField = NSTextField()
    private let typePopup = NSPopUpButton()
    private let hostField = NSTextField()
    private let portField = NSTextField()
    private let databaseField = NSTextField()
    private let userField = NSTextField()
    private let passwordField = NSSecureTextField()
    private let savePasswordBox = NSButton(checkboxWithTitle: "Save password in Keychain", target: nil, action: nil)
    private let sslPopup = NSPopUpButton()
    private let statusLabel = NSTextField(wrappingLabelWithString: "")
    private let testButton = NSButton(title: "Test Connection", target: nil, action: nil)
    private let removeButton = NSButton()
    private var form: NSView!
    private var passwordEdited = false
    private var testTask: Task<Void, Never>?

    private init() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 440),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = "Settings — Database Connections"
        window.minSize = NSSize(width: 620, height: 380)
        window.isReleasedWhenClosed = false
        super.init(window: window)
        buildUI()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func show(selecting id: UUID? = nil) {
        list = DBConnectionStore.all
        table.reloadData()
        let index = id.flatMap { id in list.firstIndex { $0.id == id } } ?? (list.isEmpty ? nil : 0)
        if let index { table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false) }
        loadSelection()
        if !(window?.isVisible ?? false) { window?.center() }
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        if list.isEmpty { addConnection(nil) }
    }

    // MARK: UI

    private func buildUI() {
        guard let content = window?.contentView else { return }

        // Left: connection list with + / −
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("name"))
        column.title = "Connections"
        table.addTableColumn(column)
        table.headerView = nil
        table.dataSource = self
        table.delegate = self
        table.rowHeight = 36
        table.style = .inset
        let listScroll = NSScrollView()
        listScroll.documentView = table
        listScroll.hasVerticalScroller = true
        listScroll.borderType = .bezelBorder

        let addButton = NSButton(image: NSImage(systemSymbolName: "plus", accessibilityDescription: "Add")!, target: self, action: #selector(addConnection(_:)))
        removeButton.image = NSImage(systemSymbolName: "minus", accessibilityDescription: "Remove")
        removeButton.target = self
        removeButton.action = #selector(removeConnection(_:))
        let duplicateButton = NSButton(title: "Duplicate", target: self, action: #selector(duplicateConnection(_:)))
        for b in [addButton, removeButton, duplicateButton] { b.bezelStyle = .smallSquare; b.controlSize = .small }
        let listButtons = NSStackView(views: [addButton, removeButton, duplicateButton])
        listButtons.spacing = 4

        let left = NSStackView(views: [listScroll, listButtons])
        left.orientation = .vertical
        left.alignment = .leading
        left.spacing = 6
        listScroll.widthAnchor.constraint(equalToConstant: 210).isActive = true

        // Right: details form
        typePopup.addItems(withTitles: ["PostgreSQL"])
        sslPopup.addItems(withTitles: PGConfig.SSLMode.allCases.map { $0.label })
        portField.formatter = {
            let f = NumberFormatter(); f.allowsFloats = false; f.minimum = 1; f.maximum = 65535; f.usesGroupingSeparator = false
            return f
        }()
        for f in [nameField, hostField, portField, databaseField, userField, passwordField] {
            f.delegate = self
            f.target = self
            f.action = #selector(fieldCommitted(_:))
        }
        hostField.placeholderString = "localhost"
        databaseField.placeholderString = "postgres"
        userField.placeholderString = "postgres"
        passwordField.placeholderString = "(not saved)"
        for c in [typePopup, sslPopup] as [NSPopUpButton] { c.target = self; c.action = #selector(fieldCommitted(_:)) }
        savePasswordBox.target = self
        savePasswordBox.action = #selector(fieldCommitted(_:))

        let hostRow = NSStackView(views: [hostField, label("Port:"), portField])
        portField.widthAnchor.constraint(equalToConstant: 70).isActive = true

        let grid = NSGridView(views: [
            [label("Name:"), nameField],
            [label("Type:"), typePopup],
            [label("Host:"), hostRow],
            [label("Database:"), databaseField],
            [label("User:"), userField],
            [label("Password:"), passwordField],
            [NSGridCell.emptyContentView, savePasswordBox],
            [label("SSL:"), sslPopup],
        ])
        grid.rowSpacing = 10
        grid.columnSpacing = 8
        grid.column(at: 0).xPlacement = .trailing
        grid.rowAlignment = .firstBaseline
        for f in [nameField, hostRow, databaseField, userField, passwordField] as [NSView] {
            f.widthAnchor.constraint(greaterThanOrEqualToConstant: 300).isActive = true
        }

        testButton.target = self
        testButton.action = #selector(testConnection(_:))
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.font = .systemFont(ofSize: 12)
        statusLabel.maximumNumberOfLines = 4
        statusLabel.preferredMaxLayoutWidth = 380

        let hint = NSTextField(wrappingLabelWithString: "Open a script with Database ▸ New SQL Script (⌃⌘N), pick this connection in the bar at the top, and press ⌘↩ to run the statement under the cursor.")
        hint.textColor = .tertiaryLabelColor
        hint.font = .systemFont(ofSize: 11)
        hint.preferredMaxLayoutWidth = 400

        grid.setContentHuggingPriority(.required, for: .vertical)
        let filler = NSView()
        filler.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .vertical)
        let right = NSStackView(views: [grid, testButton, statusLabel, filler, hint])
        right.orientation = .vertical
        right.alignment = .leading
        right.spacing = 14
        right.setCustomSpacing(20, after: grid)
        form = right

        let root = NSStackView(views: [left, right])
        root.orientation = .horizontal
        root.alignment = .top
        root.spacing = 20
        root.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
        root.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(root)
        NSLayoutConstraint.activate([
            root.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            root.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            root.topAnchor.constraint(equalTo: content.topAnchor),
            root.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            left.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -20),
        ])
    }

    private func label(_ s: String) -> NSTextField {
        let l = NSTextField(labelWithString: s)
        l.alignment = .right
        return l
    }

    // MARK: Table

    func numberOfRows(in tableView: NSTableView) -> Int { list.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let cell = ConnectionCellView()
        cell.set(title: list[row].name.isEmpty ? "Untitled" : list[row].name, subtitle: list[row].summary)
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        loadSelection()
    }

    private var selectedIndex: Int? {
        let r = table.selectedRow
        return list.indices.contains(r) ? r : nil
    }

    private func loadSelection() {
        testTask?.cancel()
        testButton.isEnabled = true
        statusLabel.stringValue = ""
        passwordEdited = false
        guard let i = selectedIndex else {
            form.isHidden = true
            removeButton.isEnabled = false
            return
        }
        form.isHidden = false
        removeButton.isEnabled = true
        let c = list[i]
        nameField.stringValue = c.name
        hostField.stringValue = c.host
        portField.stringValue = String(c.port)
        databaseField.stringValue = c.database
        userField.stringValue = c.user
        passwordField.stringValue = c.savePassword ? (DBConnectionStore.password(for: c.id) ?? "") : ""
        passwordField.placeholderString = c.savePassword ? "" : "(asked when connecting)"
        savePasswordBox.state = c.savePassword ? .on : .off
        sslPopup.selectItem(at: PGConfig.SSLMode.allCases.firstIndex(of: c.sslMode) ?? 1)
    }

    /// Copies the form into the selected connection and saves.
    private func commitForm() {
        guard let i = selectedIndex else { return }
        var c = list[i]
        c.name = nameField.stringValue.trimmingCharacters(in: .whitespaces)
        c.host = hostField.stringValue.trimmingCharacters(in: .whitespaces).nilIfEmpty ?? "localhost"
        c.port = Int(portField.stringValue) ?? 5432
        c.database = databaseField.stringValue.trimmingCharacters(in: .whitespaces).nilIfEmpty ?? "postgres"
        c.user = userField.stringValue.trimmingCharacters(in: .whitespaces)
        c.sslMode = PGConfig.SSLMode.allCases[max(0, sslPopup.indexOfSelectedItem)]
        let savePassword = savePasswordBox.state == .on
        if savePassword != c.savePassword || passwordEdited {
            c.savePassword = savePassword
            let pw = passwordField.stringValue
            DBConnectionStore.setPassword(pw.isEmpty && !savePassword ? nil : pw, for: c.id, remember: savePassword)
            passwordEdited = false
        }
        passwordField.placeholderString = savePassword ? "" : "(asked when connecting)"
        guard c != list[i] else { return }
        list[i] = c
        DBConnectionStore.save(list)
        table.reloadData(forRowIndexes: IndexSet(integer: i), columnIndexes: IndexSet(integer: 0))
    }

    func controlTextDidChange(_ obj: Notification) {
        if (obj.object as? NSTextField) === passwordField { passwordEdited = true }
    }

    func controlTextDidEndEditing(_ obj: Notification) { commitForm() }

    @objc private func fieldCommitted(_ sender: Any?) { commitForm() }

    // MARK: Actions

    @objc private func addConnection(_ sender: Any?) {
        commitForm()
        var c = DBConnection()
        c.name = "PostgreSQL \(list.count + 1)"
        list.append(c)
        DBConnectionStore.save(list)
        table.reloadData()
        table.selectRowIndexes(IndexSet(integer: list.count - 1), byExtendingSelection: false)
        window?.makeFirstResponder(nameField)
        nameField.selectText(nil)
    }

    @objc private func duplicateConnection(_ sender: Any?) {
        guard let i = selectedIndex else { return }
        commitForm()
        var c = list[i]
        let oldID = c.id
        c.id = UUID()
        c.name += " copy"
        list.insert(c, at: i + 1)
        if c.savePassword, let pw = DBConnectionStore.password(for: oldID) {
            DBConnectionStore.setPassword(pw, for: c.id, remember: true)
        }
        DBConnectionStore.save(list)
        table.reloadData()
        table.selectRowIndexes(IndexSet(integer: i + 1), byExtendingSelection: false)
    }

    @objc private func removeConnection(_ sender: Any?) {
        guard let i = selectedIndex else { return }
        let c = list[i]
        let alert = NSAlert()
        alert.messageText = "Delete “\(c.name)”?"
        alert.informativeText = "Its saved password is removed from the Keychain too. SQL files aren't affected."
        alert.addButton(withTitle: "Delete")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        DBConnectionStore.setPassword(nil, for: c.id, remember: false)
        list.remove(at: i)
        DBConnectionStore.save(list)
        table.reloadData()
        if !list.isEmpty { table.selectRowIndexes(IndexSet(integer: min(i, list.count - 1)), byExtendingSelection: false) }
        loadSelection()
    }

    @objc private func testConnection(_ sender: Any?) {
        commitForm()
        guard let i = selectedIndex else { return }
        let c = list[i]
        var password = passwordField.stringValue
        if password.isEmpty, !c.savePassword {
            guard let pw = DBConnectionStore.askPassword(for: c) else { return }
            password = pw
        }
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.stringValue = "Connecting…"
        testButton.isEnabled = false
        let config = DBConnectionStore.config(for: c, password: password)
        testTask?.cancel()
        testTask = Task { [weak self] in
            let conn = PGConnection(config: config)
            var message: String
            var ok = false
            do {
                try await conn.open()
                let out = try await conn.run("select current_user, (select ssl from pg_stat_ssl where pid = pg_backend_pid())")
                let row = out.results.first?.rows.first
                let ssl = row?[1] == "t" ? "encrypted" : "not encrypted"
                message = "Connected to PostgreSQL \(await conn.serverVersion) as \(row?[0] ?? c.user) (\(ssl))."
                ok = true
            } catch {
                message = error.localizedDescription
            }
            await conn.close()
            guard let self, !Task.isCancelled else { return }
            self.testButton.isEnabled = true
            self.statusLabel.textColor = ok ? .systemGreen : .systemRed
            self.statusLabel.stringValue = (ok ? "✓ " : "✗ ") + message
        }
    }
}

extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

/// A row in the connection list; switches text colors when the row is selected.
private final class ConnectionCellView: NSTableCellView {
    private let title = NSTextField(labelWithString: "")
    private let subtitle = NSTextField(labelWithString: "")
    private let icon = NSImageView(image: NSImage(systemSymbolName: "cylinder.split.1x2", accessibilityDescription: nil)!)

    init() {
        super.init(frame: .zero)
        title.font = .systemFont(ofSize: 13, weight: .medium)
        title.lineBreakMode = .byTruncatingTail
        subtitle.font = .systemFont(ofSize: 11)
        subtitle.lineBreakMode = .byTruncatingMiddle
        let text = NSStackView(views: [title, subtitle])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 0
        let row = NSStackView(views: [icon, text])
        row.spacing = 6
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            row.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        updateColors()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func set(title: String, subtitle: String) {
        self.title.stringValue = title
        self.subtitle.stringValue = subtitle
    }

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet { updateColors() }
    }

    private func updateColors() {
        let selected = backgroundStyle == .emphasized
        title.textColor = selected ? .alternateSelectedControlTextColor : .labelColor
        subtitle.textColor = selected ? NSColor.alternateSelectedControlTextColor.withAlphaComponent(0.75) : .secondaryLabelColor
        icon.contentTintColor = selected ? .alternateSelectedControlTextColor : .controlAccentColor
    }
}
