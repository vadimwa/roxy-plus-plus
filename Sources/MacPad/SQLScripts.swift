import Foundation

/// DBeaver-style SQL scripts: New SQL Script creates a real file in the Scripts folder that saves itself,
/// and every SQL file remembers its connection and shows up in Database ▸ Recent SQL Scripts.
@MainActor
enum SQLScripts {
    struct Entry: Codable {
        var path: String
        var connection: UUID?
        var lastUsed: Date
    }

    private static let key = "recentSQLScripts"
    private static let maxEntries = 30

    /// ~/Library/Application Support/MacPad/Scripts
    static var folder: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        let url = base.appendingPathComponent("MacPad/Scripts", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// True for files in the Scripts folder (these save automatically and never ask).
    static func isScript(_ url: URL?) -> Bool {
        guard let url else { return false }
        let dir = folder.standardizedFileURL.resolvingSymlinksInPath().path
        return url.standardizedFileURL.resolvingSymlinksInPath().deletingLastPathComponent().path == dir
    }

    /// Creates an empty Script-N.sql (N one higher than any existing script).
    static func createScript() -> URL {
        let dir = folder
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        let used = names.compactMap { name -> Int? in
            guard name.hasPrefix("Script-"), name.hasSuffix(".sql") else { return nil }
            return Int(name.dropFirst(7).dropLast(4))
        }
        let url = dir.appendingPathComponent("Script-\((used.max() ?? 0) + 1).sql")
        FileManager.default.createFile(atPath: url.path, contents: Data())
        return url
    }

    // MARK: Recent list

    /// Most recent first; files that no longer exist are left out.
    static var recent: [Entry] {
        let all = stored
        let existing = all.filter { FileManager.default.fileExists(atPath: $0.path) }
        if existing.count != all.count { stored = existing }
        return existing
    }

    private static var stored: [Entry] {
        get {
            guard let data = UserDefaults.standard.data(forKey: key) else { return [] }
            return (try? JSONDecoder().decode([Entry].self, from: data)) ?? []
        }
        set {
            if let data = try? JSONEncoder().encode(Array(newValue.prefix(maxEntries))) {
                UserDefaults.standard.set(data, forKey: key)
            }
        }
    }

    /// The file was opened or created: move it to the top of the list.
    static func noteUsed(_ url: URL, connection: UUID?) {
        var list = stored
        let path = url.standardizedFileURL.path
        let old = list.first { $0.path == path }
        list.removeAll { $0.path == path }
        list.insert(Entry(path: path, connection: connection ?? old?.connection, lastUsed: Date()), at: 0)
        stored = list
    }

    /// Remembers the file's connection without changing its place in the list.
    static func setConnection(_ id: UUID?, for url: URL) {
        var list = stored
        let path = url.standardizedFileURL.path
        if let i = list.firstIndex(where: { $0.path == path }) {
            list[i].connection = id
        } else {
            list.insert(Entry(path: path, connection: id, lastUsed: Date()), at: 0)
        }
        stored = list
    }

    static func connection(for url: URL) -> UUID? {
        let path = url.standardizedFileURL.path
        return stored.first { $0.path == path }?.connection
    }

    static func forget(_ url: URL) {
        let path = url.standardizedFileURL.path
        stored = stored.filter { $0.path != path }
    }

    static func clear() { stored = [] }
}
