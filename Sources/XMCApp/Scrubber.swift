import AppKit
import XMCCore

func timeText(_ seconds: Double) -> String {
    let s = Int(max(0, seconds.isFinite ? seconds : 0))
    return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) : String(format: "%d:%02d", s / 60, s % 60)
}

/// The time line: position, chapter marks, dragging, and hovering for previews.
@MainActor
final class Scrubber: NSView {
    var duration = 0.0 { didSet { needsDisplay = true; updateAccessibility() } }
    var time = 0.0 { didSet { if !dragging { needsDisplay = true; updateAccessibility() } } }
    var chapters: [MediaInfo.Chapter] = [] { didSet { needsDisplay = true } }
    /// Time, and whether the mouse was released.
    var onScrub: ((Double, Bool) -> Void)?
    /// Time and position in this view; nil when the mouse leaves.
    var onHover: ((Double, CGFloat)?) -> Void = { _ in }
    private(set) var dragging = false
    private var dragTime = 0.0

    override init(frame: NSRect) {
        super.init(frame: frame)
        setAccessibilityElement(true)
        setAccessibilityRole(.slider)
        setAccessibilityLabel("Position")
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not used") }

    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: 18) }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private func updateAccessibility() { setAccessibilityValue("\(timeText(time)) of \(timeText(duration))") }
    override func accessibilityPerformIncrement() -> Bool { onScrub?(min(duration, time + 5), true); return true }
    override func accessibilityPerformDecrement() -> Bool { onScrub?(max(0, time - 5), true); return true }

    private func seconds(at event: NSEvent) -> Double {
        let x = convert(event.locationInWindow, from: nil).x
        return min(max(0, x / max(1, bounds.width)), 1) * duration
    }

    override func draw(_ dirtyRect: NSRect) {
        let line = NSRect(x: 0, y: bounds.midY - 2, width: bounds.width, height: 4)
        NSColor.white.withAlphaComponent(0.25).setFill()
        NSBezierPath(roundedRect: line, xRadius: 2, yRadius: 2).fill()
        guard duration > 0 else { return }
        let x = bounds.width * min(1, max(0, (dragging ? dragTime : time) / duration))
        NSColor.white.withAlphaComponent(0.9).setFill()
        NSBezierPath(roundedRect: NSRect(x: 0, y: line.minY, width: x, height: 4), xRadius: 2, yRadius: 2).fill()
        NSColor.black.withAlphaComponent(0.7).setFill()
        for chapter in chapters where chapter.start > 0.5 {
            NSRect(x: bounds.width * chapter.start / duration - 1, y: line.minY, width: 2, height: 4).fill()
        }
        NSColor.white.setFill()
        NSBezierPath(ovalIn: NSRect(x: min(max(0, x - 6), bounds.width - 12), y: bounds.midY - 6, width: 12, height: 12)).fill()
    }

    override func mouseDown(with event: NSEvent) { guard duration > 0 else { return }; dragging = true; scrub(event, done: false) }
    override func mouseDragged(with event: NSEvent) { if dragging { scrub(event, done: false) } }
    override func mouseUp(with event: NSEvent) {
        guard dragging else { return }
        scrub(event, done: true)
        time = dragTime
        dragging = false
    }
    private func scrub(_ event: NSEvent, done: Bool) {
        dragTime = seconds(at: event)
        needsDisplay = true
        onScrub?(dragTime, done)
        hover(event)
    }

    private func hover(_ event: NSEvent) {
        guard duration > 0 else { return }
        let time = seconds(at: event)
        onHover((time, bounds.width * time / duration))
    }
    override func mouseMoved(with event: NSEvent) { hover(event) }
    override func mouseExited(with event: NSEvent) { if !dragging { onHover(nil) } }
}
