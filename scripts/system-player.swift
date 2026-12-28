import AppKit
import AVKit

// Plays a file in a window with the system's own player, for scripts/compare-cpu.py.
// Usage: system-player FILE WIDTH HEIGHT SECONDS
let arguments = CommandLine.arguments
NSApplication.shared.setActivationPolicy(.regular)
let player = AVPlayer(url: URL(fileURLWithPath: arguments[1]))
player.isMuted = true
let view = AVPlayerView()
view.player = player
let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: Double(arguments[2])!, height: Double(arguments[3])!), styleMask: [.titled], backing: .buffered, defer: false)
window.contentView = view
window.center()
window.orderFrontRegardless()
player.play()
DispatchQueue.main.asyncAfter(deadline: .now() + Double(arguments[4])!) { exit(0) }
NSApplication.shared.run()
