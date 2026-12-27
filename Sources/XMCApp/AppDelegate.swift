import AppKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let arguments: LaunchArguments
    private var controller: PlayerWindowController?
    private var settingsWindow: NSWindow?
    private var shortcutObserver: NSObjectProtocol?
    private var boundShortcuts: [Command: Shortcut?] = [:]
    private let recents = NSMenu(title: "Open Recent")

    init(arguments: LaunchArguments) { self.arguments = arguments }

    func applicationWillFinishLaunching(_ notification: Notification) {
        Settings.register()
        NSWindow.allowsAutomaticWindowTabbing = false
        NSApp.mainMenu = makeMenu()
        updateShortcuts()
        shortcutObserver = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateShortcuts() }
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.activate()
        if !arguments.files.isEmpty { open(arguments.files) } else if controller == nil { openDocument(nil) }
        if arguments.exitAfter == nil, Settings.offersCrashReports, let report = CrashReports().newest() { offer(report) }
        if let seconds = arguments.exitAfter {
            // A timer rather than a main-queue block, which would hold up the queue while quitting.
            Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { _ in MainActor.assumeIsolated { NSApp.terminate(nil) } }
        }
    }

    /// Finder's "Open With" and files dropped on the Dock icon.
    func application(_ application: NSApplication, open urls: [URL]) {
        open(urls)
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let path = arguments.snapshot { try? controller?.snapshot(to: path) }
        if let path = arguments.statsJSON {
            do { try controller?.report().write(to: path) } catch { NSLog("Could not write stats: \(error)") }
        }
        controller?.closePlayer()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    /// Nothing is sent anywhere: the user can attach the file to a message if they want to.
    private func offer(_ report: URL) {
        let alert = NSAlert()
        alert.messageText = "xmc quit unexpectedly last time"
        alert.informativeText = "macOS wrote a report about it. It names the libraries in use and where the crash happened."
        alert.addButton(withTitle: "Show Report")
        alert.addButton(withTitle: "Ignore")
        if alert.runModal() == .alertFirstButtonReturn { NSWorkspace.shared.activateFileViewerSelecting([report]) }
    }

    @objc func openDocument(_ sender: Any?) {
        let panel = NSOpenPanel()
        // Containers macOS has no type for, such as MKV, must stay selectable: no filter.
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        if panel.runModal() == .OK { open(panel.urls) }
    }

    @objc func openLocation(_ sender: Any?) {
        let alert = NSAlert()
        alert.messageText = "Open a network address"
        alert.informativeText = "An http or https address of a media file or an HLS playlist."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 360, height: 24))
        field.placeholderString = "https://"
        alert.accessoryView = field
        alert.addButton(withTitle: "Open")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let text = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if let url = URL(string: text), ["http", "https"].contains(url.scheme?.lowercased()), url.host != nil { open([url]) }
    }

    @objc func openSubtitles(_ sender: Any?) {
        let panel = NSOpenPanel()
        if panel.runModal() == .OK, let url = panel.url { controller?.addSubtitles(url) }
    }

    @objc func showSettings(_ sender: Any?) {
        let window = settingsWindow ?? NSWindow(contentViewController: NSHostingController(rootView: SettingsView()))
        if settingsWindow == nil {
            window.title = "Settings"
            window.styleMask = [.titled, .closable]
            window.isReleasedWhenClosed = false
            window.center()
            settingsWindow = window
        }
        window.makeKeyAndOrderFront(nil)
    }

    @objc func openRecent(_ sender: NSMenuItem) { if let url = sender.representedObject as? URL { open([url]) } }

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === recents else { return }
        menu.removeAllItems()
        for url in NSDocumentController.shared.recentDocumentURLs {
            let item = NSMenuItem(title: url.lastPathComponent, action: #selector(openRecent(_:)), keyEquivalent: "")
            item.representedObject = url
            menu.addItem(item)
        }
        if menu.items.isEmpty { return }
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Clear Menu", action: #selector(NSDocumentController.clearRecentDocuments(_:)), keyEquivalent: ""))
        menu.items.last?.target = NSDocumentController.shared
    }

    private func updateShortcuts() {
        for item in NSApp.mainMenu?.items.compactMap(\.submenu).flatMap(\.items) ?? [] {
            guard let command = (item.representedObject as? String).flatMap(Command.init) else { continue }
            let shortcut = command.shortcut()
            guard boundShortcuts[command] != .some(shortcut) else { continue }
            boundShortcuts[command] = .some(shortcut)
            item.keyEquivalent = shortcut?.keyEquivalent ?? ""
            item.keyEquivalentModifierMask = shortcut?.modifiers ?? []
        }
    }

    private func open(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        do {
            let controller = try self.controller ?? PlayerWindowController(arguments: arguments)
            self.controller = controller
            controller.open(urls)
        } catch {
            let alert = NSAlert()
            alert.messageText = "xmc cannot use this Mac's graphics hardware"
            alert.informativeText = "\(error)"
            alert.runModal()
            NSApp.terminate(nil)
        }
    }

    private func makeMenu() -> NSMenu {
        let bar = NSMenu()
        func submenu(_ title: String, _ items: [NSMenuItem]) {
            let holder = NSMenuItem()
            holder.submenu = NSMenu(title: title)
            items.forEach { holder.submenu?.addItem($0) }
            bar.addItem(holder)
        }
        func item(_ title: String, _ action: Selector, _ key: String, _ modifiers: NSEvent.ModifierFlags = .command) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
            item.keyEquivalentModifierMask = modifiers
            return item
        }
        submenu("xmc", [
            item("About xmc", #selector(NSApplication.orderFrontStandardAboutPanel(_:)), ""),
            .separator(),
            item("Settings…", #selector(showSettings(_:)), ","),
            .separator(),
            item("Hide xmc", #selector(NSApplication.hide(_:)), "h"),
            item("Quit xmc", #selector(NSApplication.terminate(_:)), "q"),
        ])
        let recent = NSMenuItem(title: "Open Recent", action: nil, keyEquivalent: "")
        recent.submenu = recents
        recents.delegate = self
        submenu("File", [
            item("Open…", #selector(openDocument(_:)), "o"),
            item("Open Location…", #selector(openLocation(_:)), "l"),
            recent,
            item("Add Subtitles…", #selector(openSubtitles(_:)), "o", [.command, .shift]),
            .separator(),
            item("Close Window", #selector(NSWindow.performClose(_:)), "w"),
        ])
        for group in Command.Menu.allCases {
            submenu(group.rawValue, Command.allCases.filter { $0.menu == group }.map { command in
                let entry = NSMenuItem(title: command.title, action: #selector(PlayerWindowController.performCommand(_:)), keyEquivalent: "")
                entry.representedObject = command.rawValue
                return entry
            })
        }
        submenu("Window", [item("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m")])
        return bar
    }
}
