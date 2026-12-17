import AppKit

/// User preferences, persisted in UserDefaults.
enum Prefs {
    private static var d: UserDefaults { UserDefaults.standard }

    static func register() {
        d.register(defaults: [
            "fontSize": 13.0,
            "wordWrap": false,
            "tabWidth": 4,
            "useSpaces": true,
            "autoIndent": true,
            "showLineNumbers": true,
            "highlightCurrentLine": true,
            "showInvisibles": false,
            "markdownOpenMode": "rendered",
            "showExplorer": true,
            "showHiddenFiles": false,
            "showSQLNavigator": true,
            "notifyTerminalAttention": true,
            "showAgents": false,
        ])
    }

    /// Database navigator on the left of SQL tabs.
    static var showSQLNavigator: Bool {
        get { d.bool(forKey: "showSQLNavigator") }
        set {
            d.set(newValue, forKey: "showSQLNavigator")
            NotificationCenter.default.post(name: Notification.Name("MacPadSQLNavigatorToggled"), object: nil)
        }
    }

    /// Notify when a terminal tab needs the user (Claude Code waiting, bell, program notifications).
    static var notifyTerminalAttention: Bool {
        get { d.bool(forKey: "notifyTerminalAttention") }
        set { d.set(newValue, forKey: "notifyTerminalAttention") }
    }

    static var agentsWidth: CGFloat {
        get { let w = d.double(forKey: "agentsWidth"); return w >= 200 ? CGFloat(w) : 300 }
        set { d.set(Double(newValue), forKey: "agentsWidth") }
    }

    static var showAgents: Bool {
        get { d.bool(forKey: "showAgents") }
        set { d.set(newValue, forKey: "showAgents") }
    }

    static var fontSize: CGFloat {
        get { CGFloat(d.double(forKey: "fontSize")) }
        set { d.set(Double(min(48, max(8, newValue))), forKey: "fontSize") }
    }
    static var wordWrap: Bool {
        get { d.bool(forKey: "wordWrap") }
        set { d.set(newValue, forKey: "wordWrap") }
    }
    static var tabWidth: Int {
        get { max(1, d.integer(forKey: "tabWidth")) }
        set { d.set(newValue, forKey: "tabWidth") }
    }
    static var useSpaces: Bool {
        get { d.bool(forKey: "useSpaces") }
        set { d.set(newValue, forKey: "useSpaces") }
    }
    static var autoIndent: Bool {
        get { d.bool(forKey: "autoIndent") }
        set { d.set(newValue, forKey: "autoIndent") }
    }
    static var showLineNumbers: Bool {
        get { d.bool(forKey: "showLineNumbers") }
        set { d.set(newValue, forKey: "showLineNumbers") }
    }
    static var highlightCurrentLine: Bool {
        get { d.bool(forKey: "highlightCurrentLine") }
        set { d.set(newValue, forKey: "highlightCurrentLine") }
    }
    static var showInvisibles: Bool {
        get { d.bool(forKey: "showInvisibles") }
        set { d.set(newValue, forKey: "showInvisibles") }
    }

    /// How Markdown files open: "rendered" (editable formatted view), "split" or "source".
    static var markdownOpenMode: String {
        get { d.string(forKey: "markdownOpenMode") ?? "rendered" }
        set { d.set(newValue, forKey: "markdownOpenMode") }
    }

    /// "system" (follow macOS), "light" or "dark".
    static var appearance: String {
        get { d.string(forKey: "appearance") ?? "system" }
        set { d.set(newValue, forKey: "appearance"); applyAppearance() }
    }

    static func applyAppearance() {
        switch appearance {
        case "light": NSApp.appearance = NSAppearance(named: .aqua)
        case "dark": NSApp.appearance = NSAppearance(named: .darkAqua)
        default: NSApp.appearance = nil
        }
    }

    static var showExplorer: Bool {
        get { d.bool(forKey: "showExplorer") }
        set { d.set(newValue, forKey: "showExplorer") }
    }

    static var showHiddenFiles: Bool {
        get { d.bool(forKey: "showHiddenFiles") }
        set { d.set(newValue, forKey: "showHiddenFiles") }
    }

    /// Folder shown in the file explorer (nil = not chosen yet).
    static var explorerRoot: String? {
        get { d.string(forKey: "explorerRoot") }
        set { d.set(newValue, forKey: "explorerRoot") }
    }

    static var editorFont: NSFont {
        NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
    }
}
