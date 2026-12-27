import AppKit

/// The floating controls at the bottom of the window.
@MainActor
final class ControlBar: NSVisualEffectView {
    static let height: CGFloat = 74

    let scrubber = Scrubber()
    var onCommand: ((Command) -> Void)?
    var onVolume: ((Double) -> Void)?
    /// Fills the menu of the tracks and speed button right before it opens.
    var makeOptionsMenu: (() -> NSMenu)?

    private let play = NSButton(), muteButton = NSButton(), volume = NSSlider(value: 1, minValue: 0, maxValue: 1, target: nil, action: nil)
    private let elapsed = NSTextField(labelWithString: "0:00"), remaining = NSTextField(labelWithString: "0:00")

    override init(frame: NSRect) {
        super.init(frame: frame)
        material = .hudWindow
        blendingMode = .withinWindow
        state = .active
        appearance = NSAppearance(named: .vibrantDark)
        wantsLayer = true
        layer?.cornerRadius = 12
        layer?.masksToBounds = true

        volume.target = self
        volume.action = #selector(volumeMoved)
        volume.controlSize = .small
        volume.setAccessibilityLabel("Volume")
        for label in [elapsed, remaining] {
            label.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
            label.textColor = .white
            label.setContentCompressionResistancePriority(.required, for: .horizontal)
        }
        let options = NSButton()
        style(options, "captions.bubble", "Tracks and speed", #selector(showOptions(_:)))
        let left = NSStackView(views: [style(muteButton, "speaker.wave.2.fill", "Mute", #selector(press(_:)), .mute), volume])
        let middle = NSStackView(views: [
            style(NSButton(), "gobackward.5", "Back 5 seconds", #selector(press(_:)), .back),
            style(play, "play.fill", "Play or pause", #selector(press(_:)), .playPause, size: 22),
            style(NSButton(), "goforward.5", "Forward 5 seconds", #selector(press(_:)), .forward),
        ])
        middle.spacing = 18
        let right = NSStackView(views: [options, style(NSButton(), "pip.enter", "Picture in Picture", #selector(press(_:)), .pictureInPicture),
                                        style(NSButton(), "arrow.up.left.and.arrow.down.right", "Full screen", #selector(press(_:)), .fullScreen)])
        right.spacing = 12
        let bottom = NSStackView(views: [elapsed, scrubber, remaining])
        bottom.spacing = 10
        for view in [left, middle, right, bottom] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        let volumeWidth = volume.widthAnchor.constraint(equalToConstant: 70)
        volumeWidth.priority = .defaultHigh
        NSLayoutConstraint.activate([
            volumeWidth,
            left.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            left.centerYAnchor.constraint(equalTo: middle.centerYAnchor),
            left.trailingAnchor.constraint(lessThanOrEqualTo: middle.leadingAnchor, constant: -8),
            middle.centerXAnchor.constraint(equalTo: centerXAnchor),
            middle.centerYAnchor.constraint(equalTo: topAnchor, constant: 25),
            right.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            right.centerYAnchor.constraint(equalTo: middle.centerYAnchor),
            bottom.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            bottom.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            bottom.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
        ])
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not used") }

    @discardableResult
    private func style(_ button: NSButton, _ symbol: String, _ label: String, _ action: Selector, _ command: Command? = nil, size: CGFloat = 15) -> NSButton {
        button.isBordered = false
        button.contentTintColor = .white
        button.target = self
        button.action = action
        button.identifier = command.map { NSUserInterfaceItemIdentifier($0.rawValue) }
        button.toolTip = label
        button.refusesFirstResponder = true // the space bar must keep meaning play or pause
        button.symbolConfiguration = .init(pointSize: size, weight: .medium)
        setSymbol(button, symbol, label)
        return button
    }

    private func setSymbol(_ button: NSButton, _ symbol: String, _ label: String) {
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
        button.setAccessibilityLabel(label)
    }

    func update(time: Double, duration: Double) {
        scrubber.duration = duration
        scrubber.time = time
        guard !scrubber.dragging else { return }
        elapsed.stringValue = timeText(time)
        remaining.stringValue = duration > 0 ? "-" + timeText(duration - time) : "live"
    }
    func update(playing: Bool) { setSymbol(play, playing ? "pause.fill" : "play.fill", playing ? "Pause" : "Play") }
    func update(volume value: Double, muted: Bool) {
        volume.doubleValue = muted ? 0 : value
        setSymbol(muteButton, muted || value == 0 ? "speaker.slash.fill" : value < 0.5 ? "speaker.wave.1.fill" : "speaker.wave.2.fill", muted ? "Unmute" : "Mute")
    }

    override var mouseDownCanMoveWindow: Bool { false }
    override func mouseDown(with event: NSEvent) {} // a click between the buttons is not for the video

    @objc private func press(_ sender: NSButton) { if let c = sender.identifier.flatMap({ Command(rawValue: $0.rawValue) }) { onCommand?(c) } }
    @objc private func volumeMoved() { onVolume?(volume.doubleValue) }
    @objc private func showOptions(_ sender: NSButton) {
        makeOptionsMenu?().popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 6), in: sender)
    }
}
