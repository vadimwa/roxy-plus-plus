# MacPad — handoff notes for Claude Code

MacPad is a native macOS (AppKit, Swift Package, no Xcode project) Notepad++-style text editor for macOS 13+.
**Renamed: the app is shown to users as "roxy++"** (bundle name, menus, window title, installers). Internal names stay MacPad
(Swift target, executable, bundle id `local.macpad.editor`, ~/Library/Application Support/MacPad) so settings and sessions carry over.

It was written in a Claude (Cowork) cloud session **without access to a Swift compiler**, so it has
**never been compiled yet**. Expect a few compile errors on the first build — fixing them is the first job.

## Goal of this session
1. Build the app: `bash build.sh` — fix any Swift compile errors / warnings that matter.
2. Launch and smoke-test: `open "roxy++.app"` (tabs, session restore, find/replace, find in files,
   text tools, Markdown Formatted / Split / Source views).
3. Build installers: `bash make-installer.sh` → `dist/roxy++-<version>.dmg` and `.pkg`.
4. Install: `bash build.sh install` (or the .pkg).

## Build facts
- `swift build -c release` (tools-version 5.9, Swift 5 language mode). Concurrency diagnostics are warnings, not errors.
- `build.sh` assembles `roxy++.app` (Info.plist, icon from Resources/AppIcon.png via sips/iconutil, ad-hoc codesign).
  It clears `.build` automatically if the folder was moved/renamed (SwiftPM caches absolute paths).
- `make-installer.sh` options: `VERSION`, `UNIVERSAL=1` (needs full Xcode), `DEVELOPER_ID`, `INSTALLER_ID`, `NOTARY_PROFILE`.
- Run scripts with `bash script.sh` (the user hit "Operation not permitted" running `./build.sh` from ~/Downloads;
  project now lives in ~/Projects/MacPad).

## Architecture (Sources/MacPad)
- `main.swift`, `AppDelegate.swift`, `MenuBuilder.swift` — app setup, programmatic menus (custom actions target the window controller).
- `MainWindowController.swift` — single window; tabs/documents, open/save/close, session, find bar actions,
  text tools, Markdown commands, encoding/line endings, menu validation, undo routing (`undoAction`/`redoAction`).
- `Document.swift` — one tab; owns its `EditorView`.
- `EditorView.swift` — TextKit 1 NSTextView + line-number ruler; syntax highlighting via layout-manager temporary attributes;
  Markdown view modes `.source / .split / .rendered` (rendered = editable WKWebView).
- `EditorTextView.swift` — editing behaviour: auto-indent, block indent, line ops, comments, multi-cursor
  (custom virtual carets, `applyEdits` coalesces edits into one undoable replace), Markdown list continuation.
- `LineNumberRuler.swift`, `TabBarView.swift` (custom-drawn), `StatusBarView.swift`, `FindBarView.swift`, `FindInFilesController.swift`.
- `Language.swift` (regex language definitions: `primary` = comments/strings alternation, `secondary` = keywords etc.), `Highlighter.swift` (+ Theme colors).
- `Markdown.swift` — Markdown→HTML renderer (Swift) + page/CSS + JS: `baseScript` and `editorScript`
  (contenteditable WYSIWYG, toolbar, HTML→Markdown converter `toMarkdown()`, messages to Swift via `window.webkit.messageHandlers.macpad`).
- `MarkdownPreviewView.swift` — WKWebView wrapper; content swapped via `macpadSetContent`, edits come back as `{type:'markdown'}` messages.
- `Search.swift` (SearchEngine, LineIndex, GlobFilter, FileSearcher), `TextTools.swift`, `FileIO.swift` (encodings/line endings),
  `Session.swift` (session.json + backups in ~/Library/Application Support/MacPad), `Prefs.swift` (UserDefaults).
- `CSVTableView.swift` — CSV/TSV parser (keeps field ranges) + editable table; shown via EditorView `.rendered`/`.split` when language is csv/tsv.
- Database (PostgreSQL): `Postgres.swift` — own client on Network.framework (simple-query protocol → all values as text;
  SSLRequest framer below TLS; SCRAM-SHA-256/MD5/cleartext; cancel). `SQLSplitter.swift` — statement splitting (`;` or blank line,
  respects quotes/comments/$$). `DBConnections.swift` — saved connections (Application Support/MacPad/connections.json,
  passwords in Keychain) + Settings window (⌘,). `SQLConsoleView.swift` — wraps a SQL tab's editor: connection bar, results grid/output;
  one session per tab. EditorView installs it when language == sql. `SQLNavigatorView.swift` — DBeaver-style tree (databases ▸ schemas ▸ tables ▸ columns/indexes, sizes)
  on the left of SQL tabs; lazy pg_catalog queries over its own sessions (one per database); toggled by Prefs.showSQLNavigator.
  `SQLScripts.swift` — New SQL Script creates Application Support/MacPad/Scripts/Script-N.sql (autosaved, never asks;
  empty ones deleted on close); recent SQL files + their connection in UserDefaults `recentSQLScripts` (Database ▸ Recent SQL Scripts). Session stores the tab's `sqlConnection`.
- Terminal tabs: `TerminalSession.swift` (SwiftTerm `RoxyTerminalView` + login shell; cwd polled via proc_pidinfo).
  `TerminalAttention.swift` — Claude Code awareness: detects Claude as the pty's foreground process (native binary or node cli.js),
  state working/idle from output activity (quiet ≥3 s after sustained non-echo output ⇒ "waiting"), OSC 9/777/99 + bell → attention;
  `AttentionNotifier` posts macOS notifications (click selects the tab). Controller marks the tab (blue dot), dock badge, bounce;
  Shift+Return sends ESC+CR to Claude for a new line. Toggle: View ▸ Notify When a Terminal Needs Me (Prefs.notifyTerminalAttention).
  ⌘-click a path in terminal output → `FileReference.resolve` (relative to Claude's cwd; :line:col, #L, (line)) opens it in an editor tab.
  File ▸ New Claude Tab (⌃⌘C, starts `claude` in the git root). Edit ▸ Ask Claude About This (⌃⌘K, also editor context menu) pastes
  `@path#L10-20` into a Claude tab (bracketed paste), starting one if needed. Session saves Claude tabs (`claude`, `claudeSession` =
  newest ~/.claude/projects/<cwd-mangled>/*.jsonl since the process started) and reopens them with `claude --resume <id>`.
  Clean open files are polled every 1 s; outside changes are applied as a minimal edit (`EditorView.applyExternalText`) and the
  changed lines flash yellow (`EditorTextView.flash`).
- `AgentsPane.swift` — View ▸ Agents (⌃⌘A): right-hand pane (own split `agentsSplit` = [editor area | pane], so the explorer's
  autosaved split stays 2 views). `AgentMonitor.scan()` every 2 s: Claude in roxy++ tabs (state from TerminalSession) + every other
  interactive Claude process on the Mac (proc_listallpids; skips apps, helpers like `ugrep` = the claude binary under another argv0,
  `claude mcp`, nested claudes). Transcript (`ClaudeProcess.transcript`: --resume/--session-id arg, else newest jsonl since start)
  gives ai-title/custom-title, last-prompt, cost-state.totalCostUSD and the phase (end_turn ⇒ waiting; tool_use pending ⇒
  working / "needs approval" after 15 s). Click: roxy++ tab, or activates the host app (first ancestor that is a regular app).
- Testing aid: `MACPAD_SNAPSHOT=/path.png` env var saves a picture of the window 4 s after launch (screencapture isn't allowed).
- Testing the DB code: a throwaway server works (`initdb` + `pg_ctl`, PostgreSQL 18 is installed via Homebrew).

## Known risk areas to check after it compiles
- `NSRulerView` subclass `required init(coder:)` signature; NSTextView overrides (`setSelectedRanges`, `insertText`, drag methods).
- Undo per tab via `undoManager(for:)` delegate + controller-routed Undo/Redo menu items.
- WKWebView message handler / `find(_:configuration:)` availability; rendered-mode flush before save (`flushRenderedEdits`).
- Large-file performance (highlighting limited to visible range above 1.5M chars).

## User preferences
- Concise explanations; non-technical wording for end-user instructions.
