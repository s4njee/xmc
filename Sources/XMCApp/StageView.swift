import AppKit

/// Holds the video and everything on top of it, and turns mouse and trackpad input into callbacks.
@MainActor
final class StageView: NSView {
    var onActivity: () -> Void = {}
    var onLeave: () -> Void = {}
    var onClick: (_ count: Int) -> Void = { _ in }
    /// Finger movement in points: right and up are positive.
    var onScroll: (_ dx: CGFloat, _ dy: CGFloat, _ ended: Bool) -> Void = { _, _, _ in }
    var onMagnify: (CGFloat) -> Void = { _ in }
    var onDrop: ([URL]) -> Void = { _ in }

    override init(frame: NSRect) {
        super.init(frame: frame)
        registerForDraggedTypes([.fileURL])
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not used") }

    override var acceptsFirstResponder: Bool { true }
    override func mouseMoved(with event: NSEvent) { onActivity() }
    override func mouseEntered(with event: NSEvent) { onActivity() }
    override func mouseExited(with event: NSEvent) { onLeave() }
    override func mouseDown(with event: NSEvent) { onActivity(); window?.performDrag(with: event) }
    override func mouseUp(with event: NSEvent) { onClick(event.clickCount) }
    override func magnify(with event: NSEvent) { onMagnify(event.magnification) }

    override func scrollWheel(with event: NSEvent) {
        guard event.momentumPhase.isEmpty else { return } // seeking must stop when the fingers do
        let scale: CGFloat = event.hasPreciseScrollingDeltas ? 1 : 10, sign: CGFloat = event.isDirectionInvertedFromDevice ? 1 : -1
        onScroll(event.scrollingDeltaX * scale * sign, -event.scrollingDeltaY * scale * sign, event.phase.contains(.ended) || event.phase.isEmpty)
    }

    private func files(_ info: NSDraggingInfo) -> [URL] {
        info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
    }
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { files(sender).isEmpty ? [] : .copy }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let urls = files(sender)
        // Let Finder finish its drag before a file is opened.
        DispatchQueue.main.async { [weak self] in self?.onDrop(urls) }
        return !urls.isEmpty
    }
}
