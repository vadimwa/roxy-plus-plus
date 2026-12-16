import AppKit
import Darwin
import SwiftTerm
import UserNotifications

/// Terminal view that reports keyboard input, so typing echo isn't mistaken for a program working.
final class RoxyTerminalView: LocalProcessTerminalView {
    var onInput: (() -> Void)?
    /// ⌘-click on a link; return true if it was handled (e.g. a file opened in roxy++).
    var onOpenLink: ((String) -> Bool)?

    override func send(source: TerminalView, data: ArraySlice<UInt8>) {
        onInput?()
        super.send(source: source, data: data)
    }

    override func requestOpenLink(source: TerminalView, request: TerminalLinkRequest) {
        if onOpenLink?(request.link) == true { return }
        super.requestOpenLink(source: source, request: request)
    }

    /// Sends text as a paste (bracketed), so programs like Claude Code take it literally.
    func paste(text: String) {
        send(txt: "\u{1b}[200~" + text + "\u{1b}[201~")
    }
}

/// A `path:line:column` reference found in terminal output.
struct FileReference: Equatable {
    var url: URL
    var line: Int?
    var column: Int?

    /// Resolves `link` (absolute, ~/…, relative to `base`, or file://) to an existing file.
    static func resolve(_ link: String, base: String) -> FileReference? {
        var text = link.trimmingCharacters(in: .whitespaces)
        if text.hasPrefix("file://") {
            guard let url = URL(string: text), url.isFileURL else { return nil }
            text = url.path
        } else if text.range(of: #"^[a-zA-Z][a-zA-Z0-9+.-]*://"#, options: .regularExpression) != nil {
            return nil // web and other URLs: leave them to the default handler
        }
        // Strip trailing punctuation that isn't part of the path (keeping a "(12)" line suffix)
        while let last = text.last, ")]}>,;'\"`".contains(last),
              !(last == ")" && text.range(of: #"\(\d+(,\d+)?\)$"#, options: .regularExpression) != nil) { text.removeLast() }
        var line: Int?, column: Int?
        // path:12:5, path:12, path#L12, path(12)
        let patterns = [#"^(.+?):(\d+):(\d+):?$"#, #"^(.+?):(\d+):?$"#, #"^(.+?)#L(\d+)(?:-L?\d+)?$"#, #"^(.+?)\((\d+)(?:,(\d+))?\)$"#]
        for p in patterns {
            guard let re = try? NSRegularExpression(pattern: p),
                  let m = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { continue }
            let ns = text as NSString
            line = Int(ns.substring(with: m.range(at: 2)))
            if m.numberOfRanges > 3, m.range(at: 3).location != NSNotFound { column = Int(ns.substring(with: m.range(at: 3))) }
            text = ns.substring(with: m.range(at: 1))
            break
        }
        let expanded = (text as NSString).expandingTildeInPath
        let path = expanded.hasPrefix("/") ? expanded : (base as NSString).appendingPathComponent(expanded)
        let url = URL(fileURLWithPath: path).standardizedFileURL
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else { return nil }
        return FileReference(url: url, line: line, column: column)
    }
}

/// Counts output batches; written on SwiftTerm's I/O thread, read on the main thread.
final class OutputActivity: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func mark() { lock.lock(); count &+= 1; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
}

/// Recognizes Claude Code among a terminal's processes.
enum ClaudeProcess {
    private static var cache: [pid_t: Bool] = [:]

    /// The pid of Claude Code if it's the program in the foreground of the terminal (`fd` = pty).
    static func foreground(ptyFD fd: Int32, shellPid: pid_t) -> pid_t? {
        guard fd >= 0 else { return nil }
        let group = tcgetpgrp(fd)
        guard group > 0, group != shellPid else { return nil }
        if let known = cache[group] { return known ? group : nil }
        let result = isClaude(group)
        if cache.count > 200 { cache.removeAll() }
        cache[group] = result
        return result ? group : nil
    }

    /// The conversation Claude process `pid` is writing: the newest transcript in
    /// ~/.claude/projects/<folder>/ changed since the process started.
    static func sessionID(pid: pid_t, directory: String) -> String? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        let started = Date(timeIntervalSince1970: TimeInterval(info.pbi_start_tvsec))
        let config = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude")
        let folder = String(directory.map { $0.isLetter || $0.isNumber ? $0 : "-" })
        let dir = config.appendingPathComponent("projects").appendingPathComponent(folder)
        guard let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey]) else { return nil }
        let newest = files.filter { $0.pathExtension == "jsonl" }
            .compactMap { url -> (URL, Date)? in
                guard let d = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                      d >= started.addingTimeInterval(-2) else { return nil }
                return (url, d)
            }
            .max { $0.1 < $1.1 }
        return newest.map { $0.0.deletingPathExtension().lastPathComponent }
    }

    private static func isClaude(_ pid: pid_t) -> Bool {
        var nameBuf = [CChar](repeating: 0, count: 256)
        proc_name(pid, &nameBuf, UInt32(nameBuf.count))
        let name = String(cString: nameBuf).lowercased()
        if name == "claude" { return true }

        var pathBuf = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        if proc_pidpath(pid, &pathBuf, UInt32(pathBuf.count)) > 0 {
            let path = String(cString: pathBuf).lowercased()
            // The native installer runs ~/.local/share/claude/versions/<version>
            if path.contains("/claude/versions/") || path.hasSuffix("/claude") { return true }
        }
        // npm install: node …/@anthropic-ai/claude-code/cli.js (or a `claude` script)
        if ["node", "bun", "deno"].contains(name) {
            return arguments(of: pid).dropFirst().contains {
                $0.contains("claude-code") || ($0 as NSString).lastPathComponent == "claude"
            }
        }
        return false
    }

    private static func arguments(of pid: pid_t) -> [String] {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return [] }
        var buf = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buf, &size, nil, 0) == 0 else { return [] }
        let argc = buf.withUnsafeBytes { $0.load(as: Int32.self) }
        var i = MemoryLayout<Int32>.size
        while i < size, buf[i] != 0 { i += 1 } // executable path
        while i < size, buf[i] == 0 { i += 1 }
        var args: [String] = []
        while args.count < argc, i < size {
            let start = i
            while i < size, buf[i] != 0 { i += 1 }
            args.append(String(decoding: buf[start..<i], as: UTF8.self))
            i += 1
        }
        return args
    }
}

/// Text of a desktop notification sent by a terminal program (OSC 9 / 777 / 99), or nil.
enum TerminalNotificationText {
    static func parse(code: Int, payload: [UInt8]) -> String? {
        let text = String(decoding: payload, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        switch code {
        case 9: // iTerm2: OSC 9 ; message — but "9;4;…" is a progress report
            if text.hasPrefix("4;") || text == "4" { return nil }
            return text.isEmpty ? nil : text
        case 777: // OSC 777 ; notify ; title ; body
            let parts = text.split(separator: ";", omittingEmptySubsequences: false).map(String.init)
            guard parts.count >= 2, parts[0] == "notify" else { return nil }
            let title = parts[1], body = parts.dropFirst(2).joined(separator: ";")
            if body.isEmpty { return title.isEmpty ? nil : title }
            return title.isEmpty ? body : "\(title): \(body)"
        case 99: // kitty: OSC 99 ; metadata ; payload
            guard let semi = text.firstIndex(of: ";") else { return nil }
            let body = String(text[text.index(after: semi)...])
            return body.isEmpty ? nil : body
        default:
            return nil
        }
    }
}

/// macOS notifications for terminal tabs; clicking one brings its tab forward.
final class AttentionNotifier: NSObject, UNUserNotificationCenterDelegate {
    static let shared = AttentionNotifier()
    var onClick: ((UUID) -> Void)?
    private var asked = false

    private var center: UNUserNotificationCenter? {
        Bundle.main.bundleIdentifier == nil ? nil : UNUserNotificationCenter.current()
    }

    func setUp() { center?.delegate = self }

    func post(tab: UUID, title: String, body: String) {
        guard let center else { return }
        let send = {
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.sound = .default
            content.userInfo = ["tab": tab.uuidString]
            // Same id per tab: a newer message replaces the older one
            center.add(UNNotificationRequest(identifier: tab.uuidString, content: content, trigger: nil))
        }
        if asked { send(); return }
        center.requestAuthorization(options: [.alert, .sound, .badge]) { [weak self] granted, _ in
            DispatchQueue.main.async {
                self?.asked = true
                if granted { send() }
            }
        }
    }

    func clear(tab: UUID) {
        center?.removeDeliveredNotifications(withIdentifiers: [tab.uuidString])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        let id = (response.notification.request.content.userInfo["tab"] as? String).flatMap(UUID.init(uuidString:))
        DispatchQueue.main.async { [weak self] in
            NSApp.activate(ignoringOtherApps: true)
            if let id { self?.onClick?(id) }
        }
        completionHandler()
    }
}
