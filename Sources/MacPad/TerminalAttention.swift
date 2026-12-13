import AppKit
import Darwin
import SwiftTerm
import UserNotifications

/// Terminal view that reports keyboard input, so typing echo isn't mistaken for a program working.
final class RoxyTerminalView: LocalProcessTerminalView {
    var onInput: (() -> Void)?

    override func send(source: TerminalView, data: ArraySlice<UInt8>) {
        onInput?()
        super.send(source: source, data: data)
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

    /// True if the program in the foreground of the terminal (`fd` = pty) is Claude Code.
    static func isForeground(ptyFD fd: Int32, shellPid: pid_t) -> Bool {
        guard fd >= 0 else { return false }
        let group = tcgetpgrp(fd)
        guard group > 0, group != shellPid else { return false }
        if let known = cache[group] { return known }
        let result = isClaude(group)
        if cache.count > 200 { cache.removeAll() }
        cache[group] = result
        return result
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
