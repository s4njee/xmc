// The smallest useful player: swift run MiniPlayer FILE
import AppKit
import XMCCore
import XMCRender

final class Delegate: NSObject, NSApplicationDelegate {
    var window: NSWindow!
    var player: Player!

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard CommandLine.arguments.count > 1, let device = MTLCreateSystemDefaultDevice(),
              let renderer = try? VideoRenderer(device: device) else { return NSApp.terminate(nil) }
        let view = PlayerView(frame: NSRect(x: 0, y: 0, width: 960, height: 540), renderer: renderer)
        window = NSWindow(contentRect: view.frame, styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.contentView = view
        window.center()
        window.makeKeyAndOrderFront(nil)

        player = Player(url: URL(fileURLWithPath: CommandLine.arguments[1]))
        player.onStateChange = { [weak view] in view?.setAnimating($0 == .playing) }
        view.player = player
        player.open()
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [unowned self] event in
            if event.charactersIgnoringModifiers == " " { player.togglePause(); return nil }
            return event
        }
    }
    func applicationWillTerminate(_ notification: Notification) { player?.close() }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

let delegate = Delegate()
NSApplication.shared.delegate = delegate
NSApp.setActivationPolicy(.regular)
NSApp.run()
