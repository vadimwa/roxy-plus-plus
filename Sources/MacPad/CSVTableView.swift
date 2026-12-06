import AppKit

// MARK: - Parser

/// A parsed CSV/TSV document. Every field remembers where it sits in the source text,
/// so a cell edit only rewrites that one field (quoting and formatting elsewhere are untouched).
struct CSVDocument {
    struct Row {
        /// Field ranges in the source text (raw, including quotes).
        var fields: [NSRange]
        /// Range of the whole row without its line break.
        var range: NSRange
    }
    var delimiter: unichar = 0x2C
    var rows: [Row] = []
    var values: [[String]] = []
    var columnCount = 0

    /// Guesses the separator from the first lines: comma, semicolon, tab or pipe.
    static func sniffDelimiter(_ text: NSString) -> unichar {
        let candidates: [unichar] = [0x2C, 0x3B, 0x09, 0x7C]  // , ; \t |
        var counts = [unichar: Int]()
        var inQuotes = false
        var lines = 0
        let limit = min(text.length, 20_000)
        var i = 0
        while i < limit && lines < 5 {
            let c = text.character(at: i)
            if c == 0x22 { inQuotes.toggle() }
            else if !inQuotes {
                if c == 0x0A { lines += 1 }
                else if candidates.contains(c) { counts[c, default: 0] += 1 }
            }
            i += 1
        }
        return candidates.max { (counts[$0] ?? 0) < (counts[$1] ?? 0) }.flatMap { (counts[$0] ?? 0) > 0 ? $0 : nil } ?? 0x2C
    }

    static func parse(_ text: NSString, delimiter: unichar) -> CSVDocument {
        var doc = CSVDocument()
        doc.delimiter = delimiter
        let length = text.length
        guard length > 0 else { return doc }
        var buffer = [unichar](repeating: 0, count: length)
        text.getCharacters(&buffer, range: NSRange(location: 0, length: length))

        var i = 0
        var rowStart = 0
        var fields: [NSRange] = []
        var values: [String] = []

        func finishRow(end: Int) {
            doc.rows.append(Row(fields: fields, range: NSRange(location: rowStart, length: end - rowStart)))
            doc.values.append(values)
            doc.columnCount = max(doc.columnCount, fields.count)
            fields = []
            values = []
        }

        while i <= length {
            // Parse one field starting at i.
            let fieldStart = i
            var value: String
            if i < length && buffer[i] == 0x22 {
                var chars: [unichar] = []
                i += 1
                while i < length {
                    if buffer[i] == 0x22 {
                        if i + 1 < length && buffer[i + 1] == 0x22 { chars.append(0x22); i += 2; continue }
                        i += 1
                        break
                    }
                    chars.append(buffer[i])
                    i += 1
                }
                // Anything between the closing quote and the separator is kept as-is.
                while i < length, buffer[i] != delimiter, buffer[i] != 0x0A, buffer[i] != 0x0D {
                    chars.append(buffer[i]); i += 1
                }
                value = String(utf16CodeUnits: chars, count: chars.count)
            } else {
                while i < length, buffer[i] != delimiter, buffer[i] != 0x0A, buffer[i] != 0x0D { i += 1 }
                value = String(utf16CodeUnits: Array(buffer[fieldStart..<i]), count: i - fieldStart)
            }
            fields.append(NSRange(location: fieldStart, length: i - fieldStart))
            values.append(value)

            if i >= length {
                // Skip the empty "row" after a trailing line break.
                if !(fields.count == 1 && fieldStart == length && rowStart == length) { finishRow(end: length) }
                break
            }
            let c = buffer[i]
            if c == delimiter {
                i += 1
            } else {
                let end = i
                if c == 0x0D && i + 1 < length && buffer[i + 1] == 0x0A { i += 2 } else { i += 1 }
                finishRow(end: end)
                rowStart = i
                if i >= length { break }
            }
        }
        return doc
    }

    /// Text to write for a field, quoted when needed.
    func encode(_ value: String, wasQuoted: Bool) -> String {
        let delim = Character(UnicodeScalar(delimiter)!)
        let needsQuotes = wasQuoted || value.contains(delim) || value.contains("\"")
            || value.contains("\n") || value.contains("\r")
        guard needsQuotes else { return value }
        return "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }
}

// MARK: - Table view

/// Spreadsheet-style view of a CSV/TSV document. Edits are written back into the source text
/// through `onEdit` (range + replacement), so they're undoable like any other edit.
final class CSVTableView: NSView, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate {
    private let scrollView = NSScrollView()
    private let table = CSVGridTableView()
    private var doc = CSVDocument()
    private var source: NSString = ""
    /// Display order of data rows (indexes into doc.rows), after sorting.
    private var order: [Int] = []
    private var headerRow = true

    var delimiter: unichar = 0x2C {
        didSet { if oldValue != delimiter { source = "" } }
    }
    /// Replace `range` of the source text with `text`.
    var onEdit: ((NSRange, String) -> Void)?

    var undoManagerProvider: (() -> UndoManager?)? {
        get { table.undoManagerProvider }
        set { table.undoManagerProvider = newValue }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        scrollView.frame = bounds
        scrollView.autoresizingMask = [.width, .height]
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        addSubview(scrollView)

        table.dataSource = self
        table.delegate = self
        table.usesAlternatingRowBackgroundColors = true
        table.gridStyleMask = [.solidVerticalGridLineMask, .solidHorizontalGridLineMask]
        table.columnAutoresizingStyle = .noColumnAutoresizing
        table.allowsColumnReordering = false
        table.allowsMultipleSelection = true
        table.rowSizeStyle = .custom
        table.rowHeight = 20
        table.intercellSpacing = NSSize(width: 0, height: 0)
        table.style = .plain
        scrollView.documentView = table
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    var containsFirstResponder: Bool {
        guard let responder = window?.firstResponder as? NSView else { return false }
        return responder === table || responder.isDescendant(of: self)
            || ((responder as? NSTextView)?.delegate as? NSView)?.isDescendant(of: self) == true
    }

    func focus() { window?.makeFirstResponder(table) }

    /// Finishes a cell edit in progress so it reaches the text (e.g. before saving).
    func commitEditing() {
        if table.editedRow >= 0 { window?.makeFirstResponder(table) }
    }

    /// Re-parses the text. Keeps the scroll position, sorting and column widths when the shape allows.
    func update(text: String) {
        let ns = text as NSString
        if ns.isEqual(to: source as String) && !doc.rows.isEmpty { return }
        // Don't yank an edit in progress.
        if table.editedRow >= 0 { table.abortEditing() }
        source = ns.copy() as! NSString
        doc = CSVDocument.parse(source, delimiter: delimiter)
        rebuildColumns()
        applySort()
        table.reloadData()
    }

    // MARK: Columns

    private var dataStart: Int { headerRow && !doc.rows.isEmpty ? 1 : 0 }

    private func columnTitle(_ index: Int) -> String {
        if headerRow, let first = doc.values.first, index < first.count {
            let t = first[index].trimmingCharacters(in: .whitespaces)
            if !t.isEmpty { return t }
        }
        return CSVTableView.letters(index)
    }

    static func letters(_ index: Int) -> String {
        var n = index + 1
        var s = ""
        while n > 0 {
            let r = (n - 1) % 26
            s = String(UnicodeScalar(65 + r)!) + s
            n = (n - 1) / 26
        }
        return s
    }

    private func rebuildColumns() {
        let wanted = doc.columnCount + 1  // + row number column
        let existing = table.tableColumns
        if existing.count != wanted {
            for c in existing { table.removeTableColumn(c) }
            let num = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("#"))
            num.title = ""
            num.width = 44
            num.minWidth = 30
            num.isEditable = false
            num.headerToolTip = "Row number in the file"
            table.addTableColumn(num)
            for i in 0..<doc.columnCount {
                let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("\(i)"))
                col.minWidth = 30
                col.width = suggestedWidth(i)
                col.sortDescriptorPrototype = NSSortDescriptor(key: "\(i)", ascending: true)
                table.addTableColumn(col)
            }
        }
        let digits = String(max(1, doc.rows.count)).count
        table.tableColumns.first?.width = CGFloat(max(3, digits)) * 8 + 16
        for (i, col) in table.tableColumns.dropFirst().enumerated() {
            col.title = columnTitle(i)
            col.headerToolTip = "Column \(CSVTableView.letters(i))"
        }
    }

    private func suggestedWidth(_ column: Int) -> CGFloat {
        let font = NSFont.systemFont(ofSize: 12)
        var maxWidth: CGFloat = (columnTitle(column) as NSString).size(withAttributes: [.font: NSFont.boldSystemFont(ofSize: 12)]).width
        for r in 0..<min(doc.values.count, 200) {
            let row = doc.values[r]
            guard column < row.count else { continue }
            let w = (row[column] as NSString).size(withAttributes: [.font: font]).width
            maxWidth = max(maxWidth, w)
        }
        return min(max(maxWidth + 16, 50), 360)
    }

    // MARK: Sorting

    private func applySort() {
        order = Array(dataStart..<doc.rows.count)
        guard let sd = table.sortDescriptors.first, let key = sd.key, let col = Int(key) else { return }
        let values = doc.values
        func cell(_ r: Int) -> String { col < values[r].count ? values[r][col] : "" }
        order.sort { a, b in
            let x = cell(a), y = cell(b)
            let result: ComparisonResult
            if let dx = Double(x.trimmingCharacters(in: .whitespaces)), let dy = Double(y.trimmingCharacters(in: .whitespaces)) {
                result = dx < dy ? .orderedAscending : (dx > dy ? .orderedDescending : .orderedSame)
            } else {
                result = x.localizedStandardCompare(y)
            }
            if result == .orderedSame { return a < b }
            return sd.ascending ? result == .orderedAscending : result == .orderedDescending
        }
    }

    func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
        applySort()
        tableView.reloadData()
    }

    // MARK: Data source / delegate

    func numberOfRows(in tableView: NSTableView) -> Int { order.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let tableColumn, order.indices.contains(row) else { return nil }
        let docRow = order[row]
        let isNumber = tableColumn.identifier.rawValue == "#"
        let id = NSUserInterfaceItemIdentifier(isNumber ? "numCell" : "cell")
        let field: NSTextField
        if let reused = tableView.makeView(withIdentifier: id, owner: self) as? NSTextField {
            field = reused
        } else {
            field = NSTextField()
            field.identifier = id
            field.isBordered = false
            field.drawsBackground = false
            field.lineBreakMode = .byTruncatingTail
            field.cell?.usesSingleLineMode = true
            field.cell?.wraps = false
            field.cell?.isScrollable = true
            if isNumber {
                field.isEditable = false
                field.isSelectable = false
                field.alignment = .right
                field.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
                field.textColor = .secondaryLabelColor
            } else {
                field.isEditable = true
                field.font = .systemFont(ofSize: 12)
                field.delegate = self
            }
        }
        if isNumber {
            field.stringValue = "\(docRow + 1)"
        } else {
            let col = Int(tableColumn.identifier.rawValue) ?? 0
            let values = doc.values[docRow]
            let value = col < values.count ? values[col] : ""
            // Show line breaks inside a cell as ⏎ so rows stay one line high.
            field.stringValue = value.replacingOccurrences(of: "\r\n", with: "⏎").replacingOccurrences(of: "\n", with: "⏎")
            field.toolTip = value.count > 40 || value.contains("\n") ? value : nil
            field.alignment = Double(value.trimmingCharacters(in: .whitespaces)) != nil ? .right : .natural
        }
        return field
    }

    func tableView(_ tableView: NSTableView, shouldEdit tableColumn: NSTableColumn?, row: Int) -> Bool {
        tableColumn?.identifier.rawValue != "#"
    }

    // MARK: Editing

    func controlTextDidEndEditing(_ obj: Notification) {
        guard let field = obj.object as? NSTextField else { return }
        let row = table.row(for: field)
        let column = table.column(for: field)
        guard row >= 0, column > 0, order.indices.contains(row) else { return }
        let docRow = order[row]
        let col = column - 1
        let newValue = field.stringValue.replacingOccurrences(of: "⏎", with: "\n")
        let values = doc.values[docRow]
        let oldValue = col < values.count ? values[col] : ""
        guard newValue != oldValue else { return }
        commit(row: docRow, column: col, value: newValue)
    }

    private func commit(row docRow: Int, column col: Int, value: String) {
        let row = doc.rows[docRow]
        let range: NSRange
        let replacement: String
        if col < row.fields.count {
            range = row.fields[col]
            let wasQuoted = range.length > 0 && source.character(at: range.location) == 0x22
            replacement = doc.encode(value, wasQuoted: wasQuoted)
        } else {
            // Short row: pad it with empty fields up to this column.
            range = NSRange(location: NSMaxRange(row.range), length: 0)
            let delim = String(Character(UnicodeScalar(delimiter)!))
            replacement = String(repeating: delim, count: col - row.fields.count + (row.fields.isEmpty ? 0 : 1)) + doc.encode(value, wasQuoted: false)
        }
        onEdit?(range, replacement)
    }

    /// Called by the editor after the source changed because of our own edit.
    func editApplied(text: String) {
        let selected = table.selectedRowIndexes
        let scroll = scrollView.contentView.bounds.origin
        source = (text as NSString).copy() as! NSString
        doc = CSVDocument.parse(source, delimiter: delimiter)
        rebuildColumns()
        applySort()
        table.reloadData()
        table.selectRowIndexes(selected, byExtendingSelection: false)
        scrollView.contentView.scroll(to: scroll)
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    // MARK: Find

    /// Finds the next cell containing `text`, starting after the selected row.
    func find(_ text: String, backwards: Bool, caseSensitive: Bool, wraps: Bool) -> Bool {
        guard !text.isEmpty, !order.isEmpty else { return false }
        let options: String.CompareOptions = caseSensitive ? [] : [.caseInsensitive]
        let count = order.count
        let startRow = table.selectedRow >= 0 ? table.selectedRow : (backwards ? count : -1)
        let startCol = table.selectedRow >= 0 ? max(0, lastFoundColumn) : (backwards ? Int.max : -1)
        let columns = doc.columnCount
        var r = startRow
        var c = startCol
        for _ in 0...(count * max(1, columns) + columns) {
            if backwards {
                c -= 1
                if c < 0 { r -= 1; c = columns - 1 }
                if r < 0 { if !wraps { return false }; r = count - 1 }
            } else {
                c += 1
                if c >= columns { r += 1; c = 0 }
                if r >= count { if !wraps { return false }; r = 0 }
            }
            guard r >= 0, r < count else { continue }
            let values = doc.values[order[r]]
            if c < values.count, values[c].range(of: text, options: options) != nil {
                lastFoundColumn = c
                table.selectRowIndexes(IndexSet(integer: r), byExtendingSelection: false)
                table.scrollRowToVisible(r)
                table.scrollColumnToVisible(c + 1)
                return true
            }
        }
        return false
    }
    private var lastFoundColumn = -1
}

/// NSTableView that routes Undo/Redo to the document's undo manager and starts editing with Return.
final class CSVGridTableView: NSTableView {
    var undoManagerProvider: (() -> UndoManager?)?

    override var undoManager: UndoManager? { undoManagerProvider?() ?? super.undoManager }

    override func keyDown(with event: NSEvent) {
        // Return / Enter edits the first cell of the selected row.
        if (event.keyCode == 36 || event.keyCode == 76), selectedRow >= 0, numberOfColumns > 1 {
            editColumn(1, row: selectedRow, with: nil, select: true)
            return
        }
        super.keyDown(with: event)
    }
}
