import AppKit
import Darwin

/// One running Claude Code agent: in a roxy++ terminal tab or anywhere else on this Mac.
struct Agent: Equatable {
    enum Status: Equatable {
        case waiting        // finished its turn, wants your next message
        case needsYou       // asked something (permission, question) or rang the bell
        case working
        case maybeApproval  // a tool has been pending for a while: running, or waiting for approval
        case idle           // no conversation yet
    }

    let pid: pid_t
    var tabID: UUID?            // set for agents in roxy++ tabs
    var title: String
    var folder: String
    var status: Status
    var since: Date?            // when the current status started (for "waiting 3m")
    var message: String?        // what it asked for, or your last prompt
    var cost: Double?
    var host: String            // "roxy++", "Terminal", "iTerm2", "Code", …
    var hostPid: pid_t?
    var sessionID: String?
}

/// What a conversation transcript says (title, last prompt, cost, whether the turn is done).
struct TranscriptInfo {
    enum Phase { case done, toolPending, busy, empty }
    var title: String?
    var lastPrompt: String?
    var cost: Double?
    var phase: Phase = .empty
    var modified: Date = .distantPast

    private static var cache: [String: TranscriptInfo] = [:]

    static func read(_ url: URL) -> TranscriptInfo? {
        guard let mod = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate else { return nil }
        if let hit = cache[url.path], hit.modified == mod { return hit }
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        let chunk: UInt64 = 512 * 1024
        try? handle.seek(toOffset: size > chunk ? size - chunk : 0)
        guard let data = try? handle.readToEnd() else { return nil }
        var info = TranscriptInfo(modified: mod)
        var lines = data.split(separator: UInt8(ascii: "\n"))
        if size > chunk, !lines.isEmpty { lines.removeFirst() } // partial line
        var phaseFound = false
        for line in lines.reversed() {
            guard let obj = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                  let type = obj["type"] as? String else { continue }
            switch type {
            case "custom-title":
                if info.title == nil { info.title = (obj["customTitle"] as? String) ?? (obj["title"] as? String) }
            case "ai-title":
                if info.title == nil { info.title = obj["aiTitle"] as? String }
            case "last-prompt":
                if info.lastPrompt == nil { info.lastPrompt = obj["lastPrompt"] as? String }
            case "cost-state":
                if info.cost == nil { info.cost = obj["totalCostUSD"] as? Double }
            case "assistant" where !phaseFound:
                let message = obj["message"] as? [String: Any]
                let stop = message?["stop_reason"] as? String
                info.phase = stop == "end_turn" || stop == "stop_sequence" ? .done : (stop == "tool_use" ? .toolPending : .busy)
                phaseFound = true
            case "user" where !phaseFound:
                info.phase = .busy // your message or a tool result: Claude is on it
                phaseFound = true
            case "system" where !phaseFound:
                let sub = obj["subtype"] as? String ?? ""
                if ["turn_duration", "stop_hook_summary", "away_summary"].contains(sub) { info.phase = .done; phaseFound = true }
            default:
                break
            }
            if phaseFound && info.title != nil && info.lastPrompt != nil && info.cost != nil { break }
        }
        if cache.count > 100 { cache.removeAll() }
        cache[url.path] = info
        return info
    }
}

/// Finds every running Claude Code process and works out its status.
@MainActor
final class AgentMonitor {
    /// Claude agents in roxy++ tabs (provided by the window controller).
    var roxyTabs: () -> [Document] = { [] }

    private var known: [pid_t: (start: Date, claude: Bool)] = [:]
    private var waitingSince: [pid_t: (Agent.Status, Date)] = [:]

    func scan() -> [Agent] {
        var agents: [Agent] = []
        var claimed = Set<pid_t>()
        var sessions = Set<String>()

        for doc in roxyTabs() {
            guard let t = doc.terminal, t.claudeState != .none, let pid = t.claudePid else { continue }
            claimed.insert(pid)
            let dir = t.programDirectory
            let url = ClaudeProcess.transcript(pid: pid, directory: dir)
            let info = url.flatMap(TranscriptInfo.read)
            let status: Agent.Status
            if t.needsAttention && t.claudeState == .idle && t.lastMessage != nil && t.lastMessage != "Claude is waiting for your input" {
                status = .needsYou
            } else if t.claudeState == .working {
                status = .working
            } else if info == nil || info?.phase == .empty {
                status = .idle
            } else if info?.phase == .toolPending || info?.phase == .busy {
                status = .needsYou // screen went quiet mid-turn: it's asking something
            } else {
                status = .waiting
            }
            let id = url?.deletingPathExtension().lastPathComponent
            if let id { sessions.insert(id) }
            agents.append(Agent(pid: pid, tabID: doc.id, title: Self.title(info: info, terminalTitle: t.title),
                                folder: dir, status: status, since: status == .working ? nil : t.idleSince,
                                message: status == .needsYou ? (t.lastMessage ?? "Asked you something") : info?.lastPrompt,
                                cost: info?.cost, host: "roxy++", hostPid: nil, sessionID: id))
        }

        for pid in claudePids() where !claimed.contains(pid) {
            guard let dir = TerminalSession.currentDirectory(of: pid), !dir.isEmpty else { continue }
            let url = ClaudeProcess.transcript(pid: pid, directory: dir)
            let id = url?.deletingPathExtension().lastPathComponent
            if let id, sessions.contains(id) { continue }
            if let id { sessions.insert(id) }
            let info = url.flatMap(TranscriptInfo.read)
            let age = info.map { Date().timeIntervalSince($0.modified) } ?? .infinity
            let status: Agent.Status
            switch info?.phase ?? .empty {
            case .empty: status = .idle
            case .done: status = .waiting
            case .busy: status = age < 120 ? .working : .waiting
            case .toolPending: status = age < 15 ? .working : .maybeApproval
            }
            let (host, hostPid) = Self.host(of: pid)
            agents.append(Agent(pid: pid, tabID: nil, title: Self.title(info: info, terminalTitle: ""),
                                folder: dir, status: status, since: status == .working ? nil : info?.modified,
                                message: info?.lastPrompt, cost: info?.cost, host: host, hostPid: hostPid, sessionID: id))
        }
        return agents.sorted(by: Self.order)
    }

    /// Needs-you first (longest waiting first), then working, then the rest.
    private static func order(_ a: Agent, _ b: Agent) -> Bool {
        func rank(_ s: Agent.Status) -> Int {
            switch s { case .needsYou: 0; case .maybeApproval: 1; case .waiting: 2; case .working: 3; case .idle: 4 }
        }
        if rank(a.status) != rank(b.status) { return rank(a.status) < rank(b.status) }
        return (a.since ?? .distantFuture) < (b.since ?? .distantFuture)
    }

    private static func title(info: TranscriptInfo?, terminalTitle: String) -> String {
        if let t = info?.title, !t.isEmpty { return t }
        // Claude puts the task in the terminal title, after a status symbol
        let cleaned = terminalTitle.drop { !$0.isLetter && !$0.isNumber }.trimmingCharacters(in: .whitespaces)
        if !cleaned.isEmpty && cleaned.lowercased() != "claude code" && cleaned.lowercased() != "claude" { return cleaned }
        return "New conversation"
    }

    /// The app this process runs in (Terminal, iTerm2, VS Code, …).
    private static func host(of pid: pid_t) -> (String, pid_t?) {
        var current = pid
        for _ in 0..<12 {
            guard let parent = ClaudeProcess.parent(of: current), parent > 1 else { break }
            if let app = NSRunningApplication(processIdentifier: parent), app.activationPolicy == .regular {
                return (app.localizedName ?? "app", parent)
            }
            var buf = [CChar](repeating: 0, count: 256)
            proc_name(parent, &buf, UInt32(buf.count))
            let name = String(cString: buf)
            if name.hasPrefix("tmux") { return ("tmux", nil) }
            if name == "sshd" { return ("ssh", nil) }
            current = parent
        }
        return ("Terminal", nil)
    }

    /// Interactive Claude Code processes running as this user.
    private func claudePids() -> [pid_t] {
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(count) + 64)
        let n = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        let me = getuid()
        var result: [pid_t] = []
        var alive = Set<pid_t>()
        for pid in pids.prefix(Int(max(0, n))) where pid > 1 {
            alive.insert(pid)
            guard let start = ClaudeProcess.startTime(pid) else { continue }
            if let k = known[pid], k.start == start {
                if k.claude { result.append(pid) }
                continue
            }
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            var claude = false
            if proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size, info.pbi_uid == me, ClaudeProcess.isClaude(pid) {
                let args = ClaudeProcess.arguments(of: pid).dropFirst()
                // Not an agent: helpers and one-off commands
                let helper = ["mcp", "update", "doctor", "config", "install", "--version", "-v", "--help", "-h"]
                claude = !(args.first.map { helper.contains($0) } ?? false)
                // Nested claude processes (spawned by another claude) are part of that agent
                if claude, let parent = ClaudeProcess.parent(of: pid), known[parent]?.claude == true { claude = false }
            }
            known[pid] = (start, claude)
            if claude { result.append(pid) }
        }
        known = known.filter { alive.contains($0.key) }
        return result
    }
}

/// Right-hand pane listing every running agent and what it's doing.
final class AgentsPaneView: NSView, NSTableViewDataSource, NSTableViewDelegate {
    var onSelectTab: ((UUID) -> Void)?
    var onNewAgent: (() -> Void)?
    var onHide: (() -> Void)?

    private(set) var agents: [Agent] = []
    private let table = NSTableView()
    private let scroll = NSScrollView()
    private let titleLabel = NSTextField(labelWithString: "AGENTS")
    private let emptyLabel = NSTextField(wrappingLabelWithString: "No Claude Code agents are running.\nStart one with File ▸ New Claude Tab (⌃⌘C).")

    override init(frame: NSRect) {
        super.init(frame: frame)
        build()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    private func build() {
        titleLabel.font = .systemFont(ofSize: 11, weight: .semibold)
        titleLabel.textColor = .secondaryLabelColor
        let add = iconButton("plus", tip: "New Claude Tab (⌃⌘C)", action: #selector(addClicked))
        let hide = iconButton("sidebar.right", tip: "Hide Agents (⌃⌘A)", action: #selector(hideClicked))
        let header = NSStackView(views: [titleLabel, NSView(), add, hide])
        header.orientation = .horizontal
        header.spacing = 6
        header.edgeInsets = NSEdgeInsets(top: 0, left: 12, bottom: 0, right: 8)
        header.views[1].setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("agent"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil
        table.style = .inset
        table.rowHeight = 64
        table.intercellSpacing = NSSize(width: 0, height: 2)
        table.backgroundColor = .clear
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.action = #selector(rowClicked)
        let menu = NSMenu()
        menu.delegate = self
        table.menu = menu
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false

        emptyLabel.font = .systemFont(ofSize: 12)
        emptyLabel.textColor = .secondaryLabelColor
        emptyLabel.alignment = .center

        for v in [header, scroll, emptyLabel] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: topAnchor),
            header.leadingAnchor.constraint(equalTo: leadingAnchor),
            header.trailingAnchor.constraint(equalTo: trailingAnchor),
            header.heightAnchor.constraint(equalToConstant: 34),
            scroll.topAnchor.constraint(equalTo: header.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 1),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            emptyLabel.centerYAnchor.constraint(equalTo: centerYAnchor, constant: -20),
            emptyLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 20),
            emptyLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -20),
        ])
    }

    private func iconButton(_ symbol: String, tip: String, action: Selector) -> NSButton {
        let b = NSButton(image: NSImage(systemSymbolName: symbol, accessibilityDescription: tip) ?? NSImage(), target: self, action: action)
        b.isBordered = false
        b.toolTip = tip
        b.setContentHuggingPriority(.required, for: .horizontal)
        return b
    }

    override func draw(_ dirtyRect: NSRect) {
        Theme.gutterBackground.setFill()
        bounds.fill()
        Theme.separator.setFill()
        NSRect(x: 0, y: 0, width: 1, height: bounds.height).fill()
    }

    func update(_ newAgents: [Agent], selectedTab: UUID?) {
        let attention = newAgents.filter { [.needsYou, .waiting, .maybeApproval].contains($0.status) }.count
        titleLabel.stringValue = newAgents.isEmpty ? "AGENTS" : "AGENTS  \(newAgents.count)" + (attention > 0 ? " · \(attention) waiting" : "")
        emptyLabel.isHidden = !newAgents.isEmpty
        if newAgents != agents {
            agents = newAgents
            table.reloadData()
        } else {
            // Times ("waiting 3m") change on their own
            for row in 0..<agents.count { (table.view(atColumn: 0, row: row, makeIfNecessary: false) as? AgentCellView)?.refreshTime() }
        }
        if let selectedTab, let row = agents.firstIndex(where: { $0.tabID == selectedTab }) {
            if table.selectedRow != row { table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false) }
        } else if table.selectedRow >= 0, agents.indices.contains(table.selectedRow), agents[table.selectedRow].tabID != nil {
            table.deselectAll(nil)
        }
    }

    // MARK: - Table

    func numberOfRows(in tableView: NSTableView) -> Int { agents.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let cell = tableView.makeView(withIdentifier: AgentCellView.id, owner: self) as? AgentCellView ?? AgentCellView()
        cell.agent = agents[row]
        return cell
    }

    @objc private func rowClicked() {
        let row = table.clickedRow
        guard agents.indices.contains(row) else { return }
        show(agents[row])
    }

    private func show(_ agent: Agent) {
        if let tab = agent.tabID {
            onSelectTab?(tab)
        } else if let hostPid = agent.hostPid, let app = NSRunningApplication(processIdentifier: hostPid) {
            app.activate(options: [.activateAllWindows])
        }
    }

    @objc private func addClicked() { onNewAgent?() }
    @objc private func hideClicked() { onHide?() }
}

extension AgentsPaneView: NSMenuDelegate {
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let row = table.clickedRow
        guard agents.indices.contains(row) else { return }
        let agent = agents[row]
        func item(_ title: String, _ handler: @escaping () -> Void) {
            let i = NSMenuItem(title: title, action: #selector(ClosureItem.invoke(_:)), keyEquivalent: "")
            let box = ClosureItem(handler)
            i.target = box
            i.representedObject = box
            menu.addItem(i)
        }
        item(agent.tabID != nil ? "Show Tab" : "Show in \(agent.host)") { [weak self] in self?.show(agent) }
        item("Reveal Folder in Finder") {
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: agent.folder)])
        }
        if let id = agent.sessionID {
            item("Copy Conversation ID") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(id, forType: .string)
            }
        }
    }
}

/// Lets a menu item run a closure.
final class ClosureItem: NSObject {
    private let handler: () -> Void
    init(_ handler: @escaping () -> Void) { self.handler = handler }
    @objc func invoke(_ sender: Any?) { handler() }
}

/// One agent row: status icon, title, folder · status · time, and what it asked / your last prompt.
final class AgentCellView: NSTableCellView {
    static let id = NSUserInterfaceItemIdentifier("AgentCell")

    private let icon = NSImageView()
    private let spinner = NSProgressIndicator()
    private let title = NSTextField(labelWithString: "")
    private let detail = NSTextField(labelWithString: "")
    private let message = NSTextField(labelWithString: "")
    private let cost = NSTextField(labelWithString: "")

    var agent: Agent? { didSet { refresh() } }

    init() {
        super.init(frame: .zero)
        identifier = Self.id
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        title.font = .systemFont(ofSize: 12.5, weight: .semibold)
        title.lineBreakMode = .byTruncatingTail
        detail.font = .systemFont(ofSize: 11)
        detail.textColor = .secondaryLabelColor
        detail.lineBreakMode = .byTruncatingTail
        message.font = .systemFont(ofSize: 11)
        message.textColor = .tertiaryLabelColor
        message.lineBreakMode = .byTruncatingTail
        cost.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
        cost.textColor = .tertiaryLabelColor
        cost.alignment = .right
        for v in [icon, spinner, title, detail, message, cost] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        for v in [title, detail, message] { v.setContentCompressionResistancePriority(.defaultLow, for: .horizontal) }
        cost.setContentCompressionResistancePriority(.required, for: .horizontal)
        cost.setContentHuggingPriority(.required, for: .horizontal)
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            icon.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            icon.widthAnchor.constraint(equalToConstant: 16),
            icon.heightAnchor.constraint(equalToConstant: 16),
            spinner.centerXAnchor.constraint(equalTo: icon.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: icon.centerYAnchor),
            title.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 8),
            title.topAnchor.constraint(equalTo: topAnchor, constant: 7),
            title.trailingAnchor.constraint(lessThanOrEqualTo: cost.leadingAnchor, constant: -6),
            cost.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            cost.firstBaselineAnchor.constraint(equalTo: title.firstBaselineAnchor),
            detail.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            detail.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 2),
            detail.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -6),
            message.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            message.topAnchor.constraint(equalTo: detail.bottomAnchor, constant: 2),
            message.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -6),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    private func refresh() {
        guard let agent else { return }
        title.stringValue = agent.title
        title.toolTip = agent.title
        message.stringValue = agent.message.map { $0.replacingOccurrences(of: "\n", with: " ") } ?? ""
        message.toolTip = agent.message
        message.textColor = agent.status == .needsYou ? .systemOrange : .tertiaryLabelColor
        cost.stringValue = agent.cost.map { String(format: "$%.2f", $0) } ?? ""
        let symbol: String
        let color: NSColor
        switch agent.status {
        case .needsYou: symbol = "exclamationmark.bubble.fill"; color = .systemOrange
        case .maybeApproval: symbol = "hand.raised.fill"; color = .systemOrange
        case .waiting: symbol = "bubble.left.fill"; color = .systemBlue
        case .working: symbol = ""; color = .systemGreen
        case .idle: symbol = "circle.dashed"; color = .tertiaryLabelColor
        }
        if agent.status == .working {
            icon.image = nil
            spinner.startAnimation(nil)
        } else {
            spinner.stopAnimation(nil)
            icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 13, weight: .medium))
            icon.contentTintColor = color
        }
        refreshTime()
        toolTip = "\(agent.folder)\n\(agent.host)" + (agent.sessionID.map { "\nConversation \($0)" } ?? "")
    }

    func refreshTime() {
        guard let agent else { return }
        let status: String
        switch agent.status {
        case .needsYou: status = "Needs you"
        case .maybeApproval: status = "Running a tool or needs approval"
        case .waiting: status = "Waiting for you"
        case .working: status = "Working"
        case .idle: status = "Ready"
        }
        var parts = [(agent.folder as NSString).lastPathComponent, status]
        if let since = agent.since, agent.status != .working, agent.status != .idle {
            let t = Date().timeIntervalSince(since)
            if t >= 60 { parts[1] += (agent.status == .maybeApproval ? " · " : " ") + Self.duration(t) }
        }
        if agent.tabID == nil { parts.append(agent.host) }
        detail.stringValue = parts.joined(separator: " · ")
    }

    private static func duration(_ t: TimeInterval) -> String {
        switch t {
        case ..<60: return "<1m"
        case ..<3600: return "\(Int(t / 60))m"
        case ..<86400: return "\(Int(t / 3600))h \(Int(t.truncatingRemainder(dividingBy: 3600) / 60))m"
        default: return "\(Int(t / 86400))d"
        }
    }
}
