import AppKit
import AVFoundation
import QuartzCore
import XMCCore

/// Shows a player's video. Frames are chosen and drawn on a display-link thread, so a busy
/// main thread does not delay them.
public final class PlayerView: NSView {
    private let metalLayer = CAMetalLayer()
    private let driver: DisplayDriver
    private let presenter = DirectPresenter()
    private let geometryRenderer: VideoRenderer
    private var headroomTimer: Timer?
    private var screenObserver: NSObjectProtocol?
    private var fillsLayer = false
    /// Whether frames bypass our shaders right now.
    public private(set) var isDirect = false
    /// Use the low-power path whenever the picture needs no processing.
    public var prefersDirect = false { didSet { updatePath() } }
    /// For Picture in Picture.
    public var directLayer: AVSampleBufferDisplayLayer { presenter.layer }
    /// Put subtitles into the frames on the direct path, for a window that shows nothing else.
    public var burnsSubtitles = false { didSet { if isDirect { presenter.setBurning(burnsSubtitles) } } }
    var burntFrames: Int { presenter.burntFrames }
    var hasDirectSubtitle: Bool { !presenter.subtitleLayer.isHidden && presenter.subtitleLayer.contents != nil }
    public var directStatistics: (frames: Int, worstClockError: Double) { presenter.statistics }

    public init(frame: NSRect, renderer: VideoRenderer) {
        metalLayer.device = renderer.device
        metalLayer.pixelFormat = VideoRenderer.outputFormat
        metalLayer.framebufferOnly = true
        metalLayer.isOpaque = true
        metalLayer.backgroundColor = .black
        metalLayer.colorspace = CGColorSpace(name: CGColorSpace.itur_709)
        driver = DisplayDriver(layer: metalLayer, renderer: renderer)
        geometryRenderer = renderer
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        for sublayer in [presenter.layer, presenter.subtitleLayer] {
            sublayer.isHidden = true
            metalLayer.addSublayer(sublayer)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    deinit {
        driver.stop()
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
    }

    public override func makeBackingLayer() -> CALayer { metalLayer }

    public var player: Player? {
        didSet {
            oldValue?.onDisplayNeeded = nil
            leaveDirect()
            let driver = self.driver, presenter = self.presenter
            player?.onDisplayNeeded = { driver.redraw(); presenter.redraw() }
            driver.setPlayer(player)
        }
    }

    /// Placement, filter and so on. `displayBits` is filled in from the screen.
    public var options = RenderOptions() { didSet { if options != oldValue { driver.setOptions(options); updatePath() } } }

    /// The picture on screen, for screenshots.
    public var currentFrame: VideoFrame? { isDirect ? presenter.currentFrame : driver.shownFrame }

    /// Switch between the paths when needed. Called whenever something relevant changes, and
    /// regularly, because the decision needs a decoded frame.
    private func updatePath() {
        guard let player, let frame = currentFrame ?? player.frames.peek(), window != nil else { return }
        let wanted = prefersDirect && !options.needsProcessing && DirectPresenter.supports(frame)
        if wanted != isDirect { wanted ? enterDirect(player) : leaveDirect() }
        if isDirect, fillsLayer != options.placement.fill {
            fillsLayer = options.placement.fill
            presenter.layer.videoGravity = fillsLayer ? .resizeAspectFill : .resizeAspect
        }
    }

    private func enterDirect(_ player: Player) {
        let current = driver.suspend()
        isDirect = true
        presenter.start(player, current: current)
        presenter.setBurning(burnsSubtitles)
        layoutDirect()
        presenter.layer.isHidden = false // above the Metal picture, which stays until this one has something
    }

    private func updateSubtitleGeometry() {
        let size = metalLayer.drawableSize, options = self.options, inset = Int(bottomInset * metalLayer.contentsScale), renderer = geometryRenderer
        presenter.update(scale: metalLayer.contentsScale) {
            renderer.geometry(for: $0, width: Int(size.width), height: Int(size.height), options: options, bottomInset: inset)
        }
    }

    private func leaveDirect() {
        guard isDirect else { return }
        let current = presenter.stop()
        isDirect = false
        driver.resume(current)
        // The Metal picture needs a moment to be drawn underneath.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            guard let self, !isDirect else { return }
            presenter.layer.isHidden = true
            presenter.subtitleLayer.isHidden = true
            presenter.layer.flushAndRemoveImage()
        }
    }

    private func layoutDirect() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        presenter.layer.frame = bounds
        presenter.subtitleLayer.contentsScale = metalLayer.contentsScale
        CATransaction.commit()
        if isDirect { updateSubtitleGeometry() }
    }

    /// Points at the bottom that subtitles stay out of, for controls.
    public var bottomInset = 0.0 { didSet { if bottomInset != oldValue { driver.setBottomInset(Int(bottomInset * metalLayer.contentsScale)); layoutDirect() } } }

    /// Draw every display refresh while true; otherwise only when something changes.
    public func setAnimating(_ animating: Bool) { driver.setAnimating(animating) }

    public override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateDrawableSize()
    }

    public override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateDrawableSize()
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateDrawableSize()
        headroomTimer?.invalidate()
        headroomTimer = nil
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        screenObserver = nil
        guard let window else { return }
        driver.start()
        screenObserver = NotificationCenter.default.addObserver(forName: NSWindow.didChangeScreenNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.screenChanged() }
        }
        screenChanged()
        // Headroom follows brightness, battery state and other apps, and has no notification of its own.
        let timer = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.updateHeadroom() } }
        timer.tolerance = 0.1
        RunLoop.main.add(timer, forMode: .common)
        headroomTimer = timer
    }

    /// Displays differ in refresh rate, colour depth and brightness, even at the same scale.
    private func screenChanged() {
        updateDrawableSize()
        if let rate = window?.screen?.maximumFramesPerSecond, rate > 0 { driver.moved(toRefresh: 1 / Double(rate)) }
        options.headroom = max(1, window?.screen?.maximumExtendedDynamicRangeColorComponentValue ?? 1)
    }

    private func updateHeadroom() {
        updatePath()
        guard driver.isShowingHDR, let screen = window?.screen else { return }
        let headroom = max(1, screen.maximumExtendedDynamicRangeColorComponentValue)
        if abs(headroom - options.headroom) > 0.01 { options.headroom = headroom }
    }

    private func updateDrawableSize() {
        let scale = window?.backingScaleFactor ?? 2
        let size = CGSize(width: bounds.width * scale, height: bounds.height * scale)
        guard size.width >= 1, size.height >= 1 else { return }
        metalLayer.contentsScale = scale
        if let depth = window?.screen?.depth { options.displayBits = min(depth.bitsPerSample, 10) }
        if metalLayer.drawableSize != size {
            metalLayer.drawableSize = size
            driver.redraw()
            layoutDirect()
        }
    }
}

private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = false
    var value: Bool { get { lock.withLock { stored } } set { lock.withLock { stored = newValue } } }
}

/// The time between display refreshes, from the times that callbacks aim for.
struct RefreshEstimate {
    /// The display cannot go faster than this. With several video windows, macOS sometimes calls
    /// one on a slow display at the rate of a faster display, while its frames still change only
    /// as often as its own display can.
    var shortest = 0.0
    private var last = 0.0
    private var gaps: [Double] = []

    init(shortest: Double = 0) { self.shortest = shortest }

    /// Nil until there is enough to go by.
    mutating func add(_ target: Double) -> Double? {
        let gap = target - last
        last = target
        guard gap > 1.0 / 250, gap < 1.0 / 20 else { return gaps.count < 8 ? nil : value }
        gaps.append(gap)
        if gaps.count > 32 { gaps.removeFirst() }
        return gaps.count < 8 ? nil : value
    }

    /// Skipped callbacks show up as multiples, so a short gap is the truth. The third shortest,
    /// because one or two can be off. A changed rate shows once the window has moved past it.
    private var value: Double {
        let gap = gaps.sorted()[2]
        return gap < shortest * 0.9 ? shortest : gap // displays round their rate, so only for real differences
    }
}

/// Runs the display link on its own thread. All state below `thread` belongs to that thread.
private final class DisplayDriver: NSObject, CAMetalDisplayLinkDelegate, @unchecked Sendable {
    private let layer: CAMetalLayer
    private let renderer: VideoRenderer
    private var runLoop: CFRunLoop?

    private var link: CAMetalDisplayLink?
    private var player: Player?
    private var current: VideoFrame? { didSet { shownLock.withLock { shown = current } } }
    private let shownLock = NSLock()
    private var shown: VideoFrame?
    var shownFrame: VideoFrame? { shownLock.withLock { shown } }
    private var color: ColorInfo?
    private var options = RenderOptions()
    private var bottomInset = 0
    private var subtitle: SubtitleImage?
    private let hdr = Flag()
    var isShowingHDR: Bool { hdr.value }
    private var animating = false
    private var needsRedraw = true
    private var estimate = RefreshEstimate()
    private var refresh = 1.0 / 60
    private var headroom = 1.0
    private var stopped = false
    private var suspended = false

    init(layer: CAMetalLayer, renderer: VideoRenderer) {
        self.layer = layer
        self.renderer = renderer
    }

    func start() {
        guard runLoop == nil else { return }
        let ready = DispatchSemaphore(value: 0)
        let thread = Thread { [self] in
            runLoop = CFRunLoopGetCurrent()
            RunLoop.current.add(Port(), forMode: .default) // keeps the loop alive while the link is paused
            ready.signal()
            let link = CAMetalDisplayLink(metalLayer: layer)
            link.delegate = self
            link.add(to: .current, forMode: .default)
            self.link = link
            while !stopped { autoreleasepool { _ = RunLoop.current.run(mode: .default, before: .distantFuture) } }
            link.invalidate()
        }
        thread.name = "xmc.display"
        thread.qualityOfService = .userInteractive
        thread.start()
        ready.wait()
    }

    private func perform(_ block: @escaping () -> Void) {
        guard let runLoop else { return block() } // not started yet: nothing to race with
        CFRunLoopPerformBlock(runLoop, CFRunLoopMode.defaultMode.rawValue, block)
        CFRunLoopWakeUp(runLoop)
    }

    func stop() { perform { [self] in stopped = true; player = nil; current = nil } }
    func redraw() { perform { [self] in needsRedraw = true; link?.isPaused = false } }
    func setAnimating(_ on: Bool) { perform { [self] in animating = on; if on { link?.isPaused = false } } }
    /// Lets another presenter take the frames, and returns the picture on screen. Waits, because
    /// a frame taken from the queue in the meantime would be lost.
    func suspend() -> VideoFrame? {
        let done = DispatchSemaphore(value: 0)
        perform { [self] in
            suspended = true
            link?.isPaused = true
            done.signal()
        }
        _ = done.wait(timeout: .now() + 0.1)
        return shownFrame
    }
    func resume(_ frame: VideoFrame?) {
        shownLock.withLock { shown = frame }
        perform { [self] in
            suspended = false
            current = frame
            needsRedraw = true
            link?.isPaused = false
        }
    }
    func setOptions(_ new: RenderOptions) { perform { [self] in options = new; needsRedraw = true; link?.isPaused = false } }
    /// The window is on another display, whose shortest refresh is `seconds`.
    func moved(toRefresh seconds: Double) {
        perform { [self] in
            refresh = seconds
            estimate = RefreshEstimate(shortest: seconds)
            needsRedraw = true
            link?.isPaused = false
        }
    }
    func setBottomInset(_ new: Int) { perform { [self] in bottomInset = new; needsRedraw = true; link?.isPaused = false } }
    func setPlayer(_ new: Player?) {
        perform { [self] in
            player = new
            current = nil
            subtitle = nil
            needsRedraw = true
            link?.isPaused = false
        }
    }

    func metalDisplayLink(_ link: CAMetalDisplayLink, needsUpdate update: CAMetalDisplayLink.Update) {
        guard !suspended else { link.isPaused = true; return }
        let target = update.targetPresentationTimestamp
        refresh = estimate.add(target) ?? refresh

        var due: VideoFrame?
        if let player {
            // Aim for the nearest refresh: a frame due in the later half waits for the next one.
            if let next = player.frames.dequeue(at: player.clock.time(atHost: target) + refresh / 2) {
                player.stats.addDropped(next.dropped)
                player.stats.refresh = refresh
                due = next.frame
                current = next.frame
            } else if current == nil, let first = player.frames.peek() {
                current = first // show a picture while audio is still starting
                needsRedraw = true
            }
        }
        let texture = update.drawable.texture
        let geometry = current.flatMap {
            renderer.geometry(for: $0, width: texture.width, height: texture.height, options: options, bottomInset: bottomInset)
        }
        // Subtitles belong to the frame they appear on. Only during long still pictures do they
        // follow the clock instead.
        if let player, let current, let geometry, due != nil || needsRedraw || (animating && current.duration > 0.1) {
            let clock = player.clock.time(atHost: target)
            let time = current.duration > 0.1 && clock.isFinite ? max(current.pts, min(clock, current.pts + current.duration)) : current.pts
            let image = player.subtitles.image(at: time, geometry)
            if image !== subtitle { subtitle = image; needsRedraw = true }
        }
        guard due != nil || needsRedraw else {
            if !animating { link.isPaused = true }
            return
        }
        needsRedraw = false
        if let frame = current { configure(for: frame.color) }

        let drawable = update.drawable
        guard drawable.texture.pixelFormat == layer.pixelFormat else {
            needsRedraw = true // the format just changed; the next drawable has it
            return
        }
        // Brightness follows the display smoothly instead of jumping.
        if hdr.value {
            let gap = options.headroom - headroom
            headroom = abs(gap) < 0.01 ? options.headroom : headroom + gap * 0.1
            if gap != 0 { needsRedraw = true }
        }
        var now = options
        now.headroom = headroom
        guard let commands = renderer.encode(current, subtitle: current == nil ? nil : subtitle, into: drawable.texture, options: now) else { return }
        if let due, let player {
            let stats = player.stats, clock = player.clock
            drawable.addPresentedHandler { shown in
                guard shown.presentedTime > 0 else { return }
                stats.addPresentation(.init(pts: due.pts, host: shown.presentedTime,
                                            error: clock.time(atHost: shown.presentedTime) - due.pts, target: target))
            }
            commands.addCompletedHandler { stats.addRender($0.gpuEndTime - $0.gpuStartTime) }
        }
        commands.present(drawable)
        commands.commit()
        if animating, let player, let geometry, let next = player.frames.peek() { player.subtitles.prepare(next.pts, geometry) }
    }

    /// Tell the system what the pixels mean, so ColorSync maps them to the display.
    private func configure(for new: ColorInfo) {
        guard new != color else { return }
        color = new
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        hdr.value = new.transfer != .sdr
        // HDR is tone mapped here rather than by the system, so that it looks the same everywhere
        // and rolls off smoothly on SDR displays too.
        layer.pixelFormat = hdr.value ? VideoRenderer.linearFormat : VideoRenderer.outputFormat
        layer.colorspace = hdr.value ? CGColorSpace(name: CGColorSpace.extendedLinearITUR_2020) : new.colorSpace
        layer.wantsExtendedDynamicRangeContent = hdr.value
        CATransaction.commit()
    }
}
