import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var controllerStorage: MainWindowController?
    /// Set when another copy of roxy++ was already running and the user chose to switch to it.
    private var forwardTo: NSRunningApplication?

    var controller: MainWindowController {
        if let c = controllerStorage { return c }
        let c = MainWindowController()
        controllerStorage = c
        return c
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        Prefs.register()
        if let other = otherRunningCopy(), !resolveDuplicate(other) {
            forwardTo = other
            return
        }
        Prefs.applyAppearance()
        NSApp.mainMenu = MenuBuilder.build(controller: controller)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let other = forwardTo {
            // Give "open file" events a moment to arrive (they're passed on), then step aside.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                other.activate(options: [.activateAllWindows])
                exit(0)
            }
            return
        }
        // Files passed on the command line: `MacPad file1 file2` (ignores -psn / -Apple* flags)
        let args = CommandLine.arguments.dropFirst().filter { !$0.hasPrefix("-") }
        if !args.isEmpty {
            let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            let urls = args.map { URL(fileURLWithPath: $0, relativeTo: cwd).standardizedFileURL }
                .filter { FileManager.default.fileExists(atPath: $0.path) }
            if !urls.isEmpty { controller.open(urls: urls) }
        }
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        // Testing aid: MACPAD_SNAPSHOT=/path.png saves a picture of the window after launch
        if let path = ProcessInfo.processInfo.environment["MACPAD_SNAPSHOT"], let view = controller.window?.contentView {
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
                guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
                view.cacheDisplay(in: view.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
            }
        }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        if let other = forwardTo {
            if let app = other.bundleURL {
                NSWorkspace.shared.open(urls, withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
            }
            return
        }
        controller.open(urls: urls)
        controller.window?.makeKeyAndOrderFront(nil)
    }

    // MARK: - One copy at a time

    /// Another running roxy++ (same bundle id — e.g. the installed app and a fresh build).
    private func otherRunningCopy() -> NSRunningApplication? {
        guard let id = Bundle.main.bundleIdentifier else { return nil }
        return NSRunningApplication.runningApplications(withBundleIdentifier: id)
            .first { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier && !$0.isTerminated }
    }

    /// Two copies would overwrite each other's open tabs, so ask which one to keep.
    /// Returns true to continue launching this copy (the other one has quit).
    private func resolveDuplicate(_ other: NSRunningApplication) -> Bool {
        let version = other.bundleURL.flatMap { Bundle(url: $0)?.infoDictionary?["CFBundleShortVersionString"] as? String }
        let place = other.bundleURL.map { ($0.deletingLastPathComponent().path as NSString).abbreviatingWithTildeInPath } ?? ""
        let alert = NSAlert()
        alert.messageText = "roxy++ is already open"
        alert.informativeText = "Another copy\(version.map { " (version \($0))" } ?? "") is running from \(place). "
            + "Two copies at the same time overwrite each other's open tabs.\n\n"
            + "Switch to the open copy, or quit it and use this one? Quitting it keeps all its tabs."
        alert.addButton(withTitle: "Switch to Open Copy")
        alert.addButton(withTitle: "Quit It and Use This One")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertSecondButtonReturn else { return false }

        other.terminate()
        let deadline = Date().addingTimeInterval(15)
        while !other.isTerminated && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        if !other.isTerminated {
            let failed = NSAlert()
            failed.messageText = "The other copy didn't quit"
            failed.informativeText = "It may be waiting for you to save something. Switch to it and quit it yourself, then open this copy again."
            failed.runModal()
            return false
        }
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        controllerStorage?.saveSession()
        return .terminateNow
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        controllerStorage?.checkExternalChanges()
        controllerStorage?.clearAttentionForCurrentTab()
    }

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
        true
    }
}
