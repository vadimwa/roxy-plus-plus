import AppKit

/// Scroll view + text view + line-number gutter for one document.
final class EditorView: NSView, NSTextViewDelegate {
    let scrollView: NSScrollView
    let textView: EditorTextView
    let lineIndex: LineIndex
    private var wraps = false
    private let ruler: LineNumberRuler
    private let undo = UndoManager()
    private var highlightWork: DispatchWorkItem?
    private var previewWork: DispatchWorkItem?
    private var splitView: NSSplitView?
    private var preview: MarkdownPreviewView?
    private var csvTable: CSVTableView?
    private var isApplyingTableEdit = false

    /// SQL tabs: connection bar + results around the editor.
    private(set) var sqlConsole: SQLConsoleView?
    private var pendingSQLConnectionID: UUID?

    /// The database connection a SQL tab runs against (kept even if the language changes back and forth).
    var sqlConnectionID: UUID? {
        get { sqlConsole?.connectionID ?? pendingSQLConnectionID }
        set {
            pendingSQLConnectionID = newValue
            sqlConsole?.connectionID = newValue
        }
    }

    /// CSV / TSV files show a table instead of a Markdown preview.
    var isCSV: Bool { language.id == "csv" || language.id == "tsv" }

    private var isApplyingRenderedEdit = false
    /// YAML front matter is kept out of the rendered view and re-attached on edits.
    private var frontMatter = ""

    enum ViewMode: String {
        case source, split, rendered
    }
    private(set) var viewMode: ViewMode = .source

    var isPreviewVisible: Bool { viewMode == .split }
    var isRendered: Bool { viewMode == .rendered }

    /// Folder used to resolve relative image paths in the Markdown preview.
    var previewBaseURL: URL? {
        didSet {
            guard oldValue != previewBaseURL, let preview else { return }
            preview.baseURL = previewBaseURL
            preview.update(markdown: renderSource(), reload: true)
        }
    }
    private static let fullHighlightLimit = 1_500_000

    var onTextChange: (() -> Void)?
    var onSelectionChange: (() -> Void)?
    var onViewModeChange: (() -> Void)?
    /// A SQL tab picked another connection.
    var onSQLConnectionChange: (() -> Void)?

    var language: Language {
        didSet { applyLanguage() }
    }

    init(text: String, language: Language) {
        self.language = language
        let storage = NSTextStorage()
        let layoutManager = NSLayoutManager()
        storage.addLayoutManager(layoutManager)
        let container = NSTextContainer(containerSize: NSSize(width: CGFloat.greatestFiniteMagnitude,
                                                              height: CGFloat.greatestFiniteMagnitude))
        layoutManager.addTextContainer(container)
        let sv = NSScrollView()
        let index = LineIndex()
        let tv0 = EditorTextView(frame: NSRect(x: 0, y: 0, width: 600, height: 400), textContainer: container)
        scrollView = sv
        lineIndex = index
        textView = tv0
        ruler = LineNumberRuler(textView: tv0, scrollView: sv, lineIndex: index)
        super.init(frame: NSRect(x: 0, y: 0, width: 600, height: 400))

        scrollView.frame = bounds
        scrollView.autoresizingMask = [.width, .height]
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = true
        scrollView.backgroundColor = .textBackgroundColor
        addSubview(scrollView)

        let tv = textView
        tv.isRichText = false
        tv.importsGraphics = false
        tv.allowsUndo = true
        tv.usesFindBar = false
        tv.isIncrementalSearchingEnabled = false
        tv.usesFontPanel = false
        tv.isAutomaticQuoteSubstitutionEnabled = false
        tv.isAutomaticDashSubstitutionEnabled = false
        tv.isAutomaticTextReplacementEnabled = false
        tv.isAutomaticSpellingCorrectionEnabled = false
        tv.isAutomaticLinkDetectionEnabled = false
        tv.isAutomaticDataDetectionEnabled = false
        tv.isAutomaticTextCompletionEnabled = false
        tv.isContinuousSpellCheckingEnabled = false
        tv.isGrammarCheckingEnabled = false
        tv.smartInsertDeleteEnabled = false
        tv.backgroundColor = .textBackgroundColor
        tv.drawsBackground = true
        tv.insertionPointColor = .textColor
        tv.textContainerInset = NSSize(width: 2, height: 4)
        tv.isVerticallyResizable = true
        tv.minSize = NSSize(width: 0, height: 0)
        tv.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        tv.autoresizingMask = [.width]
        tv.delegate = self
        tv.registerForDraggedTypes(tv.registeredDraggedTypes + [.fileURL])
        scrollView.documentView = tv

        scrollView.verticalRulerView = ruler
        scrollView.hasVerticalRuler = true

        let ns = text as NSString
        layoutManager.allowsNonContiguousLayout = ns.length > 300_000
        applyPreferences()
        storage.setAttributedString(NSAttributedString(string: text, attributes: tv.baseAttributes))
        lineIndex.rebuild(ns)
        ruler.updateThickness()
        applyLanguage()
        tv.setSelectedRange(NSRange(location: 0, length: 0))

        scrollView.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(didScroll(_:)),
                                               name: NSView.boundsDidChangeNotification, object: scrollView.contentView)
        scrollView.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(scrollViewResized(_:)),
                                               name: NSView.frameDidChangeNotification, object: scrollView)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    // MARK: - Configuration

    func applyPreferences() {
        let tv = textView
        let font = Prefs.editorFont
        let spaceWidth = (" " as NSString).size(withAttributes: [.font: font]).width
        let paragraph = NSMutableParagraphStyle()
        paragraph.tabStops = []
        paragraph.defaultTabInterval = spaceWidth * CGFloat(Prefs.tabWidth)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor.textColor,
            .paragraphStyle: paragraph,
        ]
        tv.baseAttributes = attrs
        tv.typingAttributes = attrs
        tv.font = font
        if let storage = tv.textStorage, storage.length > 0 {
            storage.beginEditing()
            storage.setAttributes(attrs, range: NSRange(location: 0, length: storage.length))
            storage.endEditing()
        }
        tv.tabWidth = Prefs.tabWidth
        tv.useSpaces = Prefs.useSpaces
        tv.autoIndent = Prefs.autoIndent
        tv.highlightCurrentLine = Prefs.highlightCurrentLine
        tv.layoutManager?.showsInvisibleCharacters = Prefs.showInvisibles
        scrollView.rulersVisible = Prefs.showLineNumbers
        ruler.setEditorFontSize(font.pointSize)
        setWordWrap(Prefs.wordWrap)
        tv.needsDisplay = true
        scheduleHighlight(delay: 0)
    }

    override func resizeSubviews(withOldSize oldSize: NSSize) {
        super.resizeSubviews(withOldSize: oldSize)
        updateMinSize()
    }

    private func updateMinSize() {
        let size = scrollView.contentSize
        textView.minSize = NSSize(width: wraps ? 0 : size.width, height: size.height)
        if !wraps && textView.frame.width < size.width {
            textView.setFrameSize(NSSize(width: size.width, height: textView.frame.height))
        }
    }

    func setWordWrap(_ wrap: Bool) {
        guard let container = textView.textContainer else { return }
        wraps = wrap
        defer { updateMinSize() }
        scrollView.hasHorizontalScroller = !wrap
        textView.isHorizontallyResizable = !wrap
        container.widthTracksTextView = wrap
        if wrap {
            let width = scrollView.contentSize.width
            container.containerSize = NSSize(width: width, height: CGFloat.greatestFiniteMagnitude)
            textView.setFrameSize(NSSize(width: width, height: textView.frame.height))
        } else {
            container.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
            textView.sizeToFit()
        }
    }

    @objc private func scrollViewResized(_ note: Notification) {
        updateMinSize()
    }

    // MARK: - Markdown views (source / split / rendered)

    /// Kept for the "Show Preview" toggle.
    func setPreviewVisible(_ show: Bool) {
        setViewMode(show ? .split : .source)
    }

    func setViewMode(_ mode: ViewMode) {
        guard mode != viewMode, sqlConsole == nil || mode == .source else { return }
        csvTable?.commitEditing()
        if viewMode == .rendered, let preview {
            // Pull in the last edits before leaving the rendered editor.
            preview.flushEdits { [weak self] in self?.applyViewMode(mode) }
        } else {
            applyViewMode(mode)
        }
    }

    private func applyViewMode(_ mode: ViewMode) {
        guard mode != viewMode else { return }
        let hadFocus = window?.firstResponder === textView || (preview?.containsFirstResponder ?? false)
            || (csvTable?.containsFirstResponder ?? false)
        preview?.removeFromSuperview()
        preview = nil
        csvTable?.removeFromSuperview()
        csvTable = nil
        splitView?.removeFromSuperview()
        splitView = nil
        scrollView.removeFromSuperview()
        viewMode = mode

        switch mode {
        case .source:
            scrollView.frame = bounds
            scrollView.autoresizingMask = [.width, .height]
            addSubview(scrollView)
        case .split where isCSV, .rendered where isCSV:
            let t = makeCSVTable()
            if mode == .split {
                let split = NSSplitView(frame: bounds)
                split.isVertical = false
                split.dividerStyle = .thin
                split.autoresizingMask = [.width, .height]
                let top = floor(bounds.height * 0.4)
                scrollView.frame = NSRect(x: 0, y: 0, width: bounds.width, height: top)
                t.frame = NSRect(x: 0, y: top + 1, width: bounds.width, height: bounds.height - top - 1)
                split.addSubview(scrollView)
                split.addSubview(t)
                addSubview(split)
                split.adjustSubviews()
                split.setPosition(top, ofDividerAt: 0)
                splitView = split
            } else {
                t.frame = bounds
                t.autoresizingMask = [.width, .height]
                addSubview(t)
            }
            csvTable = t
            t.update(text: textView.string)
        case .split:
            let half = floor(bounds.width / 2)
            let split = NSSplitView(frame: bounds)
            split.isVertical = true
            split.dividerStyle = .thin
            split.autoresizingMask = [.width, .height]
            let p = MarkdownPreviewView(frame: NSRect(x: half + 1, y: 0, width: bounds.width - half - 1, height: bounds.height),
                                        editable: false)
            p.baseURL = previewBaseURL
            scrollView.frame = NSRect(x: 0, y: 0, width: half, height: bounds.height)
            split.addSubview(scrollView)
            split.addSubview(p)
            addSubview(split)
            split.adjustSubviews()
            split.setPosition(half, ofDividerAt: 0)
            splitView = split
            preview = p
            p.update(markdown: renderSource(), reload: true)
            p.scroll(toFraction: editorScrollFraction())
        case .rendered:
            let p = MarkdownPreviewView(frame: bounds, editable: true)
            p.autoresizingMask = [.width, .height]
            p.baseURL = previewBaseURL
            p.onMarkdownEdited = { [weak self] markdown in self?.applyRenderedEdit(markdown) }
            addSubview(p)
            preview = p
            p.update(markdown: renderSource(), reload: true)
        }
        updateMinSize()
        if mode == .source { updateSQLConsole() }
        if hadFocus { focus() }
        onViewModeChange?()
    }

    private func makeCSVTable() -> CSVTableView {
        let t = CSVTableView(frame: bounds)
        t.delimiter = language.id == "tsv" ? 0x09 : CSVDocument.sniffDelimiter(textView.string as NSString)
        t.undoManagerProvider = { [weak self] in self?.undo }
        t.onEdit = { [weak self, weak t] range, text in
            guard let self else { return }
            self.isApplyingTableEdit = true
            self.textView.replace(range, with: text)
            self.isApplyingTableEdit = false
            t?.editApplied(text: self.textView.string)
        }
        return t
    }

    /// Gives keyboard focus to whichever view is editing this document.
    func focus() {
        if viewMode == .rendered, let csvTable {
            csvTable.focus()
        } else if viewMode == .rendered, let preview {
            preview.focusEditor()
        } else {
            window?.makeFirstResponder(textView)
        }
    }

    /// Delivers pending edits from the rendered editor (call before saving).
    func flushRenderedEdits(_ completion: @escaping () -> Void) {
        csvTable?.commitEditing()
        if viewMode == .rendered, let preview {
            preview.flushEdits(completion)
        } else {
            completion()
        }
    }

    func runRenderedCommand(_ name: String) {
        preview?.runCommand(name)
    }

    var renderedHasFocus: Bool {
        viewMode == .rendered && (preview?.containsFirstResponder ?? false)
    }

    func findInRendered(_ text: String, backwards: Bool, caseSensitive: Bool, wraps: Bool, completion: @escaping (Bool) -> Void) {
        if let csvTable {
            completion(csvTable.find(text, backwards: backwards, caseSensitive: caseSensitive, wraps: wraps))
            return
        }
        guard let preview else { completion(false); return }
        preview.find(text, backwards: backwards, caseSensitive: caseSensitive, wraps: wraps, completion: completion)
    }

    /// Markdown to render, without YAML front matter (remembered so it can be re-attached).
    private func renderSource() -> String {
        let text = textView.string
        frontMatter = ""
        guard text.hasPrefix("---\n") else { return text }
        let ns = text as NSString
        let close = ns.range(of: "\n---\n", options: [], range: NSRange(location: 3, length: ns.length - 3))
        guard close.location != NSNotFound else { return text }
        let end = NSMaxRange(close)
        frontMatter = ns.substring(to: end)
        return ns.substring(from: end)
    }

    private func applyRenderedEdit(_ markdown: String) {
        let full = frontMatter + markdown
        guard full != textView.string else { return }
        isApplyingRenderedEdit = true
        replaceAllText(with: full)
        isApplyingRenderedEdit = false
    }

    private func schedulePreview() {
        guard preview != nil || csvTable != nil, !isApplyingRenderedEdit, !isApplyingTableEdit else { return }
        previewWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            if let table = self.csvTable { table.update(text: self.textView.string); return }
            guard let preview = self.preview else { return }
            preview.update(markdown: self.renderSource())
        }
        previewWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
    }

    private func editorScrollFraction() -> CGFloat {
        let clip = scrollView.contentView
        let docHeight = textView.frame.height
        let range = docHeight - clip.bounds.height
        return range > 0 ? clip.bounds.minY / range : 0
    }

    private func applyLanguage() {
        // A table / preview built for another language no longer fits.
        if viewMode != .source, (csvTable != nil) != isCSV { setViewMode(.source) }
        updateSQLConsole()
        if let csvTable {
            csvTable.delimiter = language.id == "tsv" ? 0x09 : CSVDocument.sniffDelimiter(textView.string as NSString)
            csvTable.update(text: textView.string)
        }
        textView.markdownMode = language.id == "markdown"
        textView.lineComment = language.lineComment
        textView.blockComment = language.blockComment
        textView.indentAfterColon = language.indentAfterColon
        scheduleHighlight(delay: 0)
    }

    private func updateSQLConsole() {
        let wantsSQL = language.id == "sql"
        if wantsSQL, sqlConsole == nil, viewMode == .source {
            let console = SQLConsoleView(frame: bounds, editor: self,
                                         connectionID: pendingSQLConnectionID ?? DBConnectionStore.lastUsedID ?? DBConnectionStore.all.first?.id)
            console.autoresizingMask = [.width, .height]
            console.onConnectionChange = { [weak self] in self?.onSQLConnectionChange?() }
            let hadFocus = window?.firstResponder === textView
            console.embed(scrollView)
            addSubview(console)
            sqlConsole = console
            if hadFocus { window?.makeFirstResponder(textView) }
        } else if !wantsSQL, let console = sqlConsole {
            pendingSQLConnectionID = console.connectionID
            console.disconnect()
            let hadFocus = window?.firstResponder === textView
            scrollView.removeFromSuperview()
            console.removeFromSuperview()
            sqlConsole = nil
            scrollView.frame = bounds
            scrollView.autoresizingMask = [.width, .height]
            addSubview(scrollView)
            if hadFocus { window?.makeFirstResponder(textView) }
        }
    }

    /// Closes database sessions (tab is closing).
    func shutdown() {
        sqlConsole?.disconnect()
    }

    // MARK: - Text

    /// Takes a new version of the file written by another program: replaces only what changed
    /// (keeps scroll position and caret) and highlights the changed lines.
    func applyExternalText(_ text: String) {
        let old = textView.string as NSString
        let new = text as NSString
        let oldLen = old.length, newLen = new.length
        var prefix = 0
        let maxPrefix = min(oldLen, newLen)
        while prefix < maxPrefix && old.character(at: prefix) == new.character(at: prefix) { prefix += 1 }
        if prefix > 0 && prefix < maxPrefix && UTF16.isLeadSurrogate(old.character(at: prefix - 1)) { prefix -= 1 }
        var suffix = 0
        let maxSuffix = maxPrefix - prefix
        while suffix < maxSuffix && old.character(at: oldLen - 1 - suffix) == new.character(at: newLen - 1 - suffix) { suffix += 1 }
        if suffix > 0 && suffix < maxSuffix && UTF16.isTrailSurrogate(new.character(at: newLen - suffix)) { suffix -= 1 }
        let changed = EditorView.changedLines(old: textView.string, new: text)
        textView.replace(NSRange(location: prefix, length: oldLen - prefix - suffix),
                         with: new.substring(with: NSRange(location: prefix, length: newLen - prefix - suffix)))
        textView.flash(changed)
    }

    /// Character ranges (in `new`) of the lines that are new or changed compared with `old`.
    static func changedLines(old: String, new: String) -> [NSRange] {
        let ns = new as NSString
        var newLines: [Substring] = []
        var ranges: [NSRange] = []
        ns.enumerateSubstrings(in: NSRange(location: 0, length: ns.length), options: [.byLines, .substringNotRequired]) { _, _, enclosing, _ in
            ranges.append(enclosing)
        }
        let oldLines = old.split(separator: "\n", omittingEmptySubsequences: false)
        newLines = new.split(separator: "\n", omittingEmptySubsequences: false)
        guard oldLines.count + newLines.count < 60_000 else { return [] }
        var result: [NSRange] = []
        for change in newLines.difference(from: oldLines) {
            if case let .insert(offset, _, _) = change, offset < ranges.count {
                if let last = result.last, NSMaxRange(last) == ranges[offset].location {
                    result[result.count - 1] = NSUnionRange(last, ranges[offset])
                } else {
                    result.append(ranges[offset])
                }
            }
        }
        return result
    }

    /// 1-based line numbers of the selection (first, last).
    var selectedLines: (Int, Int) {
        let sel = textView.selectedRange()
        let first = lineIndex.line(containing: sel.location) + 1
        let endLoc = sel.length > 0 ? NSMaxRange(sel) - 1 : sel.location
        return (first, max(first, lineIndex.line(containing: endLoc) + 1))
    }

    /// Replaces the whole text (undoable).
    func replaceAllText(with text: String) {
        let sel = textView.selectedRange()
        let length = (textView.string as NSString).length
        textView.replace(NSRange(location: 0, length: length), with: text)
        let newLength = (text as NSString).length
        textView.setSelectedRange(NSRange(location: min(sel.location, newLength), length: 0))
    }

    func goTo(line: Int, column: Int = 0, length: Int = 0) {
        let idx = max(0, min(line - 1, lineIndex.count - 1))
        let textLength = (textView.string as NSString).length
        let location = min(lineIndex.starts[idx] + max(0, column), textLength)
        let range = NSRange(location: location, length: max(0, min(length, textLength - location)))
        textView.setSelectedRange(range)
        textView.scrollRangeToVisible(range)
        if range.length > 0 { textView.showFindIndicator(for: range) }
        focus()
    }

    /// 1-based line and column of the caret.
    func caretPosition() -> (line: Int, column: Int) {
        let location = textView.selectedRange().location
        let line = lineIndex.line(containing: location)
        return (line + 1, location - lineIndex.starts[line] + 1)
    }

    // MARK: - Marks (Find > Mark All)

    func mark(_ ranges: [NSRange]) {
        guard let lm = textView.layoutManager else { return }
        clearMarks()
        for r in ranges {
            lm.addTemporaryAttribute(.backgroundColor, value: Theme.markBackground, forCharacterRange: r)
        }
    }

    func clearMarks() {
        let length = (textView.string as NSString).length
        textView.layoutManager?.removeTemporaryAttribute(.backgroundColor,
                                                        forCharacterRange: NSRange(location: 0, length: length))
    }

    // MARK: - Highlighting

    func scheduleHighlight(delay: TimeInterval = 0.12) {
        highlightWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.highlightNow() }
        highlightWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    func highlightNow() {
        guard let lm = textView.layoutManager else { return }
        let text = textView.string
        let length = (text as NSString).length
        var range = NSRange(location: 0, length: length)
        if length > EditorView.fullHighlightLimit, let tc = textView.textContainer {
            let glyphs = lm.glyphRange(forBoundingRect: textView.visibleRect, in: tc)
            let visible = lm.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
            let start = max(0, visible.location - 20_000)
            let end = min(length, NSMaxRange(visible) + 20_000)
            range = (text as NSString).lineRange(for: NSRange(location: start, length: end - start))
        }
        Highlighter.highlight(lm, text: text, range: range, language: language)
    }

    @objc private func didScroll(_ note: Notification) {
        ruler.needsDisplay = true
        if viewMode == .split && csvTable == nil { preview?.scroll(toFraction: editorScrollFraction()) }
        if (textView.string as NSString).length > EditorView.fullHighlightLimit {
            scheduleHighlight(delay: 0.08)
        }
    }

    // MARK: - NSTextViewDelegate

    func textDidChange(_ notification: Notification) {
        lineIndex.rebuild(textView.string as NSString)
        ruler.updateThickness()
        ruler.needsDisplay = true
        scheduleHighlight()
        schedulePreview()
        onTextChange?()
    }

    func textViewDidChangeSelection(_ notification: Notification) {
        ruler.needsDisplay = true
        onSelectionChange?()
    }

    func undoManager(for view: NSTextView) -> UndoManager? {
        undo
    }
}
