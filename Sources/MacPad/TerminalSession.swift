import AppKit
import Darwin
import SwiftTerm

/// A shell running in a terminal tab (SwiftTerm emulator + the user's login shell).
final class TerminalSession: NSObject, LocalProcessTerminalViewDelegate {
    /// What Claude Code is doing in this tab (`.none` = it isn't running here).
    enum ClaudeState { case none, working, idle }

    let view: RoxyTerminalView
    private(set) var directory: String
    private(set) var title = ""
    private(set) var claudeState: ClaudeState = .none
    /// When Claude last finished working (nil while it works).
    private(set) var idleSince: Date?
    /// The latest thing the program asked for (notification text).
    private(set) var lastMessage: String?
    /// Claude Code's process while it runs in this tab.
    private(set) var claudePid: pid_t?
    /// ⌘-clicked a file path in the output.
    var onOpenFile: ((FileReference) -> Void)?
    /// Set when the program asked for the user (bell, notification, Claude went quiet); cleared when the tab is viewed.
    var needsAttention = false
    var onTitleChange: (() -> Void)?
    var onExit: (() -> Void)?
    /// The tab wants the user: the message to show.
    var onAttention: ((String) -> Void)?
    private var directoryTimer: Timer?

    // Activity tracking for Claude Code
    private let output = OutputActivity()
    private var lastOutputCount = 0
    private var lastInput = Date.distantPast
    private var lastExplicitAttention = Date.distantPast
    private var busyTicks = 0
    private var quietTicks = 0
    private var oscObservation: TerminalOscObservation?

    init(directory: URL?) {
        view = RoxyTerminalView(frame: NSRect(x: 0, y: 0, width: 800, height: 500))
        self.directory = (directory ?? FileManager.default.homeDirectoryForCurrentUser).path
        super.init()
        view.processDelegate = self
        view.optionAsMetaKey = false // keep ⌥ for typing special characters, like Terminal's default
        view.onInput = { [weak self] in self?.lastInput = Date() }
        view.onOpenLink = { [weak self] link in
            guard let self, let ref = FileReference.resolve(link, base: self.programDirectory) else { return false }
            self.onOpenFile?(ref)
            return true
        }
        view.setProcessOutputHandler { [output] in output.mark() }
        // Desktop notifications sent by programs (Claude Code with preferredNotifChannel iterm2/ghostty/kitty)
        oscObservation = view.observeOscEvents(codes: [9, 99, 777]) { [weak self] event in
            guard let text = TerminalNotificationText.parse(code: event.code, payload: event.payload) else { return }
            DispatchQueue.main.async { self?.requestAttention(text) }
        }
        applyPreferences()
        start()
        // Most shells don't report `cd` to the terminal (zsh only does inside Apple's Terminal),
        // so read the shell's current folder from the system instead.
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.refreshDirectory()
                self?.refreshClaudeState()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        directoryTimer = timer
    }

    deinit { directoryTimer?.invalidate() }

    private func refreshDirectory() {
        guard let pid = view.process?.shellPid, pid > 0, let path = TerminalSession.currentDirectory(of: pid),
              !path.isEmpty, path != directory else { return }
        directory = path
        onTitleChange?()
    }

    private func requestAttention(_ message: String) {
        lastExplicitAttention = Date()
        lastMessage = message
        onAttention?(message)
    }

    /// Claude Code shows an animated status line while it works and goes quiet when it's done
    /// or asking something, so quiet after sustained output (not typing echo) means it's waiting.
    private func refreshClaudeState() {
        let count = output.value
        let hadOutput = count != lastOutputCount
        lastOutputCount = count
        guard let process = view.process, process.running,
              let pid = ClaudeProcess.foreground(ptyFD: process.childfd, shellPid: process.shellPid) else {
            claudePid = nil
            idleSince = nil
            lastMessage = nil
            if claudeState != .none { claudeState = .none; busyTicks = 0; quietTicks = 0; onTitleChange?() }
            return
        }
        claudePid = pid
        var newState = claudeState == .none ? .idle : claudeState
        if hadOutput {
            quietTicks = 0
            if Date().timeIntervalSince(lastInput) > 1.5 { busyTicks += 1 }
            if busyTicks >= 3 { newState = .working }
        } else {
            busyTicks = 0
            quietTicks += 1
            if claudeState == .working && quietTicks >= 3 {
                newState = .idle
                // Claude's own notification (if set up) already said why
                if Date().timeIntervalSince(lastExplicitAttention) > 15 {
                    onAttention?("Claude is waiting for your input")
                }
            }
        }
        if newState != claudeState {
            if newState == .working { idleSince = nil; lastMessage = nil }
            if newState == .idle { idleSince = Date() }
            claudeState = newState
            onTitleChange?()
        }
    }

    /// Folder of the program in the foreground (Claude's own folder while it runs), else the shell's.
    var programDirectory: String {
        if let pid = claudePid, let dir = TerminalSession.currentDirectory(of: pid), !dir.isEmpty { return dir }
        return directory
    }

    /// The Claude conversation running in this tab, to resume it after a restart.
    var claudeSessionID: String? {
        guard claudeState != .none, let pid = claudePid else { return nil }
        return ClaudeProcess.sessionID(pid: pid, directory: programDirectory)
    }

    /// Types a command into the shell and runs it.
    func run(_ command: String) {
        view.send(txt: command + "\r")
    }

    /// Working directory of a process (empty/nil if it can't be read).
    static func currentDirectory(of pid: pid_t) -> String? {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
        return withUnsafePointer(to: &info.pvi_cdir.vip_path) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
        }
    }

    var folderName: String { (directory as NSString).lastPathComponent }

    func applyPreferences() {
        view.font = Prefs.editorFont
        // Resolve the system colors for the current light/dark appearance
        var fg = NSColor.textColor, bg = NSColor.textBackgroundColor
        NSApp.effectiveAppearance.performAsCurrentDrawingAppearance {
            fg = NSColor.textColor.usingColorSpace(.sRGB) ?? fg
            bg = NSColor.textBackgroundColor.usingColorSpace(.sRGB) ?? bg
        }
        view.nativeForegroundColor = fg
        view.nativeBackgroundColor = bg
    }

    private func start() {
        let shell = ProcessInfo.processInfo.environment["SHELL"].flatMap { $0.isEmpty ? nil : $0 } ?? "/bin/zsh"
        var env = Terminal.getEnvironmentVariables(termName: "xterm-256color")
        env.append("TERM_PROGRAM=MacPad")
        if let path = ProcessInfo.processInfo.environment["PATH"] { env.append("PATH=\(path)") }
        if let tmp = ProcessInfo.processInfo.environment["TMPDIR"] { env.append("TMPDIR=\(tmp)") }
        view.startProcess(executable: shell, args: ["-l"], environment: env, currentDirectory: directory)
    }

    /// True if the shell is running a command right now (e.g. a build or ssh).
    var hasRunningCommand: Bool {
        guard let pid = view.process?.shellPid, pid > 0 else { return false }
        var children = [pid_t](repeating: 0, count: 64)
        let n = proc_listchildpids(pid, &children, Int32(children.count * MemoryLayout<pid_t>.size))
        return n > 0
    }

    func terminate() {
        directoryTimer?.invalidate()
        oscObservation = nil
        guard view.process?.running == true else { return }
        view.terminate()
    }

    // MARK: - LocalProcessTerminalViewDelegate

    func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) {}

    func bellRang(source: LocalProcessTerminalView, style: BellStyle) {
        if style.playsSound && NSApp.isActive && source.window?.isKeyWindow == true && source.superview != nil {
            source.playDefaultBell()
        }
        DispatchQueue.main.async { self.requestAttention(self.claudeState == .none ? "The terminal rang the bell" : "Claude needs your attention") }
    }

    func setTerminalTitle(source: LocalProcessTerminalView, title: String) {
        DispatchQueue.main.async {
            self.title = title
            self.onTitleChange?()
        }
    }

    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {
        guard let directory, !directory.isEmpty else { return }
        let path = URL(string: directory)?.path ?? directory // OSC 7 sends file:// URLs
        DispatchQueue.main.async {
            self.directory = path
            self.onTitleChange?()
        }
    }

    func processTerminated(source: TerminalView, exitCode: Int32?) {
        DispatchQueue.main.async {
            self.directoryTimer?.invalidate()
            self.onExit?()
        }
    }
}
