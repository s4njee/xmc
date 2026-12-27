import AppKit

/// Lets time pass while handling window events, as a running app does. With the run loop alone a
/// window never learns that it is visible, and the display link stays off.
@MainActor
func pump(_ seconds: Double) {
    let end = Date().addingTimeInterval(seconds)
    repeat {
        if let event = NSApplication.shared.nextEvent(matching: .any, until: min(end, Date().addingTimeInterval(0.01)), inMode: .default, dequeue: true) {
            NSApplication.shared.sendEvent(event)
        }
    } while Date() < end
}
