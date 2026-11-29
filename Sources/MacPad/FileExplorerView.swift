import AppKit

/// Sidebar folder tree (left of the editor). Folders load lazily; hidden files are optional.
final class FileExplorerView: NSView, NSOutlineViewDataSource, NSOutlineViewDelegate, NSMenuDelegate {
    enum ContextAction { case open, revealInFinder, copyPath, newTerminalHere, openInTerminal, setAsRoot }

    var onOpenFile: ((URL) -> Void)?
    var onContext: ((URL, ContextAction) -> Void)?
    var onChooseFolder: (() -> Void)?
    var onToggleHidden: (() -> Void)?
    var onHide: (() -> Void)?

    private(set) var root: URL?
    var showHidden = false { didSet { if showHidden != oldValue { refresh() } } }

    private let outline = NSOutlineView()
    private let scroll = NSScrollView()
    private let titleLabel = NSTextField(labelWithString: "No Folder")
    private let hiddenButton = NSButton()
    private var rootNodes: [Node] = []

    final class Node {
        let url: URL
        let isDirectory: Bool
        let isHidden: Bool
        var children: [Node]?   // nil = not loaded yet
        init(url: URL, isDirectory: Bool, isHidden: Bool) {
            self.url = url
            self.isDirectory = isDirectory
            self.isHidden = isHidden
        }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        build()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    // MARK: - Layout

    private func build() {
        titleLabel.font = .systemFont(ofSize: 11, weight: .semibold)
        titleLabel.textColor = .secondaryLabelColor
        titleLabel.lineBreakMode = .byTruncatingMiddle
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let folderButton = iconButton("folder", tip: "Choose Folder…", action: #selector(chooseFolder))
        configureHiddenButton()
        let refreshButton = iconButton("arrow.clockwise", tip: "Refresh", action: #selector(refreshClicked))
        let hideButton = iconButton("sidebar.left", tip: "Hide File Explorer (⌃⌘E)", action: #selector(hideClicked))

        let header = NSStackView(views: [titleLabel, NSView(), folderButton, hiddenButton, refreshButton, hideButton])
        header.orientation = .horizontal
        header.spacing = 4
        header.edgeInsets = NSEdgeInsets(top: 0, left: 10, bottom: 0, right: 6)
        header.views[1].setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("name"))
        column.resizingMask = .autoresizingMask
        outline.addTableColumn(column)
        outline.outlineTableColumn = column
        outline.headerView = nil
        outline.style = .sourceList
        outline.rowSizeStyle = .small
        outline.indentationPerLevel = 12
        outline.autoresizesOutlineColumn = false
        outline.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        outline.dataSource = self
        outline.delegate = self
        outline.target = self
        outline.doubleAction = #selector(doubleClicked)
        let menu = NSMenu()
        menu.delegate = self
        outline.menu = menu

        scroll.documentView = outline
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false

        for v in [header, scroll] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: topAnchor),
            header.leadingAnchor.constraint(equalTo: leadingAnchor),
            header.trailingAnchor.constraint(equalTo: trailingAnchor),
            header.heightAnchor.constraint(equalToConstant: 34),
            scroll.topAnchor.constraint(equalTo: header.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    private func iconButton(_ symbol: String, tip: String, action: Selector) -> NSButton {
        let b = NSButton(image: NSImage(systemSymbolName: symbol, accessibilityDescription: tip) ?? NSImage(),
                         target: self, action: action)
        b.isBordered = false
        b.toolTip = tip
        b.setContentHuggingPriority(.required, for: .horizontal)
        return b
    }

    private func configureHiddenButton() {
        hiddenButton.isBordered = false
        hiddenButton.target = self
        hiddenButton.action = #selector(toggleHiddenClicked)
        hiddenButton.setContentHuggingPriority(.required, for: .horizontal)
        updateHiddenButton()
    }

    private func updateHiddenButton() {
        let symbol = showHidden ? "eye" : "eye.slash"
        hiddenButton.image = NSImage(systemSymbolName: symbol, accessibilityDescription: "Hidden files")
        hiddenButton.toolTip = showHidden ? "Hide Hidden Files (⇧⌘.)" : "Show Hidden Files (⇧⌘.)"
    }

    override func draw(_ dirtyRect: NSRect) {
        Theme.gutterBackground.setFill()
        bounds.fill()
        Theme.separator.setFill()
        NSRect(x: bounds.maxX - 1, y: 0, width: 1, height: bounds.height).fill()
    }

    // MARK: - Data

    func setRoot(_ url: URL?) {
        root = url?.standardizedFileURL
        titleLabel.stringValue = root?.lastPathComponent.uppercased() ?? "NO FOLDER"
        titleLabel.toolTip = root.map { ($0.path as NSString).abbreviatingWithTildeInPath }
        rootNodes = root.map { loadChildren(of: $0) } ?? []
        outline.reloadData()
    }

    /// Reloads from disk, keeping expanded folders and the selection.
    func refresh() {
        updateHiddenButton()
        guard let root else { return }
        var expanded = Set<URL>()
        for row in 0..<outline.numberOfRows {
            if let node = outline.item(atRow: row) as? Node, outline.isItemExpanded(node) { expanded.insert(node.url) }
        }
        let selected = (outline.item(atRow: outline.selectedRow) as? Node)?.url
        rootNodes = loadChildren(of: root)
        outline.reloadData()
        func reexpand(_ nodes: [Node]) {
            for node in nodes where node.isDirectory && expanded.contains(node.url) {
                outline.expandItem(node)
                reexpand(node.children ?? [])
            }
        }
        reexpand(rootNodes)
        if let selected { highlight(selected) }
    }

    /// Selects the row for `url` if it is currently visible in the tree (doesn't expand folders).
    func highlight(_ url: URL?) {
        guard let url else { outline.deselectAll(nil); return }
        let target = url.standardizedFileURL.resolvingSymlinksInPath().path
        for row in 0..<outline.numberOfRows {
            if let node = outline.item(atRow: row) as? Node,
               node.url.resolvingSymlinksInPath().path == target {
                outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
                outline.scrollRowToVisible(row)
                return
            }
        }
        outline.deselectAll(nil)
    }

    private func loadChildren(of url: URL) -> [Node] {
        let keys: [URLResourceKey] = [.isDirectoryKey, .isHiddenKey, .isPackageKey]
        let options: FileManager.DirectoryEnumerationOptions = showHidden ? [] : [.skipsHiddenFiles]
        guard let items = try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: keys, options: options) else {
            return []
        }
        let nodes: [Node] = items.compactMap { item in
            let values = try? item.resourceValues(forKeys: Set(keys))
            let isPackage = values?.isPackage ?? false
            let isDir = (values?.isDirectory ?? false) && !isPackage
            let hidden = (values?.isHidden ?? false) || item.lastPathComponent.hasPrefix(".")
            return Node(url: item, isDirectory: isDir, isHidden: hidden)
        }
        return nodes.sorted { a, b in
            if a.isDirectory != b.isDirectory { return a.isDirectory }
            return a.url.lastPathComponent.localizedStandardCompare(b.url.lastPathComponent) == .orderedAscending
        }
    }

    private func children(of item: Any?) -> [Node] {
        guard let node = item as? Node else { return rootNodes }
        if node.children == nil { node.children = loadChildren(of: node.url) }
        return node.children ?? []
    }

    // MARK: - NSOutlineViewDataSource

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        children(of: item).count
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        children(of: item)[index]
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        (item as? Node)?.isDirectory ?? false
    }

    // MARK: - NSOutlineViewDelegate

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let node = item as? Node else { return nil }
        let id = NSUserInterfaceItemIdentifier("cell")
        let cell = outlineView.makeView(withIdentifier: id, owner: self) as? NSTableCellView ?? makeCell(id)
        cell.textField?.stringValue = node.url.lastPathComponent
        cell.textField?.textColor = node.isHidden ? .secondaryLabelColor : .labelColor
        let icon = NSWorkspace.shared.icon(forFile: node.url.path)
        icon.size = NSSize(width: 16, height: 16)
        cell.imageView?.image = icon
        cell.imageView?.alphaValue = node.isHidden ? 0.55 : 1
        cell.toolTip = (node.url.path as NSString).abbreviatingWithTildeInPath
        return cell
    }

    private func makeCell(_ id: NSUserInterfaceItemIdentifier) -> NSTableCellView {
        let cell = NSTableCellView()
        cell.identifier = id
        let image = NSImageView()
        let text = NSTextField(labelWithString: "")
        text.lineBreakMode = .byTruncatingMiddle
        text.font = .systemFont(ofSize: 12)
        for v in [image, text] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(v)
        }
        NSLayoutConstraint.activate([
            image.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
            image.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            image.widthAnchor.constraint(equalToConstant: 16),
            image.heightAnchor.constraint(equalToConstant: 16),
            text.leadingAnchor.constraint(equalTo: image.trailingAnchor, constant: 5),
            text.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -2),
            text.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        cell.imageView = image
        cell.textField = text
        return cell
    }

    // MARK: - Actions

    private func activate(_ node: Node) {
        if node.isDirectory {
            outline.isItemExpanded(node) ? outline.collapseItem(node) : outline.expandItem(node)
        } else {
            onOpenFile?(node.url)
        }
    }

    @objc private func doubleClicked() {
        guard let node = outline.item(atRow: outline.clickedRow) as? Node else { return }
        activate(node)
    }

    override func keyDown(with event: NSEvent) {
        // Return / Enter opens the selected file
        if event.keyCode == 36 || event.keyCode == 76, let node = outline.item(atRow: outline.selectedRow) as? Node {
            activate(node)
        } else {
            super.keyDown(with: event)
        }
    }

    @objc private func chooseFolder() { onChooseFolder?() }
    @objc private func toggleHiddenClicked() { onToggleHidden?() }
    @objc private func refreshClicked() { refresh() }
    @objc private func hideClicked() { onHide?() }

    // MARK: - Context menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let row = outline.clickedRow
        let node = row >= 0 ? outline.item(atRow: row) as? Node : nil
        guard let url = node?.url ?? root else { return }
        let isDir = node?.isDirectory ?? true
        var entries: [(String, ContextAction)] = []
        if !isDir { entries.append(("Open", .open)) }
        entries += [("Reveal in Finder", .revealInFinder), ("Copy Full Path", .copyPath)]
        entries += [("New Terminal Tab Here", .newTerminalHere), ("Open in Terminal", .openInTerminal)]
        if isDir, node != nil { entries.append(("Use as Explorer Folder", .setAsRoot)) }
        for (title, action) in entries {
            if action == .revealInFinder && !isDir || action == .newTerminalHere || action == .setAsRoot {
                menu.addItem(.separator())
            }
            let item = NSMenuItem(title: title, action: #selector(contextItem(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = Box(url: url, action: action)
            menu.addItem(item)
        }
        menu.addItem(.separator())
        let refreshItem = NSMenuItem(title: "Refresh", action: #selector(refreshClicked), keyEquivalent: "")
        refreshItem.target = self
        menu.addItem(refreshItem)
    }

    private final class Box {
        let url: URL
        let action: ContextAction
        init(url: URL, action: ContextAction) { self.url = url; self.action = action }
    }

    @objc private func contextItem(_ sender: NSMenuItem) {
        guard let box = sender.representedObject as? Box else { return }
        onContext?(box.url, box.action)
    }
}
