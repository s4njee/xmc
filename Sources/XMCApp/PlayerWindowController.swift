import AppKit
import Metal
import SwiftUI
import UniformTypeIdentifiers
import XMCCore
import XMCRender

@MainActor
final class PlayerWindowController: NSWindowController, NSWindowDelegate, NSMenuItemValidation, NSMenuDelegate {
    private let arguments: LaunchArguments
    private let stage: StageView
    let view: PlayerView
    let bar = ControlBar()
    private let overlay = NSTextField(labelWithString: "")
    private let message = NSTextField(labelWithString: "")
    let preview = NSImageView()
    private let previewTime = NSTextField(labelWithString: "")
    private let nowPlaying = NowPlaying()
    /// Separate from the one that draws the video, which belongs to the display thread.
    private let stillRenderer: VideoRenderer

    private(set) var player: Player?
    private var info: MediaInfo?
    private var state = Player.State.idle
    private var playlist = Playlist()
    private var grabber: FrameGrabber?
    private var overlayTimer: Timer?
    private var clockTimer: Timer?
    private var hideTimer: Timer?
    private var messageTimer: Timer?
    private var activity: NSObjectProtocol?
    private var audioDelay = 0.0
    private var subtitleDelay = 0.0
    private var scrollSeek: Double?
    private var settingsObserver: NSObjectProtocol?
    private var energyTimer: Timer?
    private var adjustPanel: NSPanel?
    private(set) var pip = PictureInPicture()
    private var wantsPiP = false { didSet { updateEnergy() } }

    /// Test and measurement runs leave no traces in the user's settings.
    private var keepsRecords: Bool { arguments.exitAfter == nil }

    init(arguments: LaunchArguments) throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw RenderError(message: "No Metal device") }
        self.arguments = arguments
        let frame = NSRect(x: 0, y: 0, width: 960, height: 540)
        stage = StageView(frame: frame)
        view = PlayerView(frame: frame, renderer: try VideoRenderer(device: device))
        stillRenderer = try VideoRenderer(device: device)
        let window = NSWindow(contentRect: frame, styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        super.init(window: window)
        window.contentView = stage
        window.backgroundColor = .black
        window.collectionBehavior = .fullScreenPrimary
        window.isReleasedWhenClosed = false
        window.contentMinSize = NSSize(width: 400, height: 225)
        window.delegate = self
        window.center()
        layOut()
        connect()
        if arguments.showStats { toggleStats() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    private func layOut() {
        view.autoresizingMask = [.width, .height]
        view.frame = stage.bounds
        stage.addSubview(view)

        for label in [overlay, message, previewTime] {
            label.textColor = .white
            label.backgroundColor = NSColor.black.withAlphaComponent(0.65)
            label.drawsBackground = true
            label.maximumNumberOfLines = 0
            label.isHidden = true
        }
        overlay.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        message.font = .systemFont(ofSize: 20, weight: .semibold)
        previewTime.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        preview.imageScaling = .scaleProportionallyUpOrDown
        preview.wantsLayer = true
        preview.layer?.borderWidth = 1
        preview.layer?.borderColor = NSColor.white.withAlphaComponent(0.6).cgColor
        preview.isHidden = true
        for item in [overlay, message, bar] as [NSView] {
            item.translatesAutoresizingMaskIntoConstraints = false
            stage.addSubview(item)
        }
        stage.addSubview(preview) // these two follow the mouse, so they are placed by hand
        stage.addSubview(previewTime)
        let width = bar.widthAnchor.constraint(equalToConstant: 640)
        width.priority = .defaultHigh
        NSLayoutConstraint.activate([
            overlay.leadingAnchor.constraint(equalTo: stage.leadingAnchor, constant: 12),
            overlay.topAnchor.constraint(equalTo: stage.topAnchor, constant: 12),
            message.trailingAnchor.constraint(equalTo: stage.trailingAnchor, constant: -16),
            message.topAnchor.constraint(equalTo: stage.topAnchor, constant: 16),
            bar.centerXAnchor.constraint(equalTo: stage.centerXAnchor),
            bar.bottomAnchor.constraint(equalTo: stage.bottomAnchor, constant: -16),
            bar.heightAnchor.constraint(equalToConstant: ControlBar.height),
            bar.widthAnchor.constraint(lessThanOrEqualTo: stage.widthAnchor, constant: -24),
            width,
        ])
    }

    private func connect() {
        stage.onActivity = { [weak self] in self?.showControls() }
        stage.onLeave = { [weak self] in self?.hideControls() }
        stage.onClick = { [weak self] count in if count == 2 { self?.run(.fullScreen) } }
        stage.onScroll = { [weak self] dx, dy, ended in self?.scrolled(dx, dy, ended) }
        stage.onMagnify = { [weak self] amount in
            guard let self else { return }
            view.options.placement.zoom = min(max(view.options.placement.zoom * (1 + amount), 1), 8)
        }
        stage.onDrop = { [weak self] urls in self?.dropped(urls) }
        bar.onCommand = { [weak self] in self?.run($0) }
        bar.onVolume = { [weak self] in self?.setVolume($0) }
        bar.makeOptionsMenu = { [weak self] in self?.optionsMenu() ?? NSMenu() }
        bar.scrubber.onScrub = { [weak self] time, done in
            self?.player?.seek(to: time, exact: done)
            self?.showControls()
        }
        bar.scrubber.onHover = { [weak self] in self?.hovered($0) }
        nowPlaying.onCommand = { [weak self] in self?.run($0) }
        nowPlaying.onSeek = { [weak self] in self?.player?.seek(to: $0) }
        settingsObserver = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.applySettings() }
        }
        pip.player = { [weak self] in self?.player }
        pip.duration = { [weak self] in self?.info?.duration ?? 0 }
        pip.onChange = { [weak self] active, problem in
            guard let self else { return }
            view.burnsSubtitles = active
            if !active { wantsPiP = false }
            if let problem { show(problem) }
        }
        // Unplugging has a notification only for run loops in C; looking now and then is simpler.
        let timer = Timer(timeInterval: 10, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.updateEnergy() } }
        timer.tolerance = 5
        RunLoop.main.add(timer, forMode: .common)
        energyTimer = timer
        applySettings()
    }

    private func updateEnergy() {
        let wanted = wantsPiP || (arguments.energy ?? Settings.energySaving).isWanted
        if view.prefersDirect != wanted { view.prefersDirect = wanted }
    }

    private func togglePiP() {
        guard !wantsPiP else { return pip.stop() }
        view.options.placement = Placement()
        wantsPiP = true
        guard view.isDirect else {
            wantsPiP = false
            return show("Picture in Picture can't show this video")
        }
        pip.start(view.directLayer)
    }

    private func applySettings() {
        updateEnergy()
        view.options.filter = Settings.filter
        var style = Settings.subtitleStyle
        style.delay = subtitleDelay
        if let player, player.subtitles.style != style { player.setSubtitleStyle(style) }
        let volume = arguments.mute ? 0 : Settings.muted ? 0 : Settings.volume
        player?.setVolume(Float(volume))
        bar.update(volume: Settings.volume, muted: Settings.muted)
    }

    // MARK: Opening and closing

    func open(_ urls: [URL]) {
        playlist = Playlist(opening: urls)
        if let url = playlist.current { play(url) }
        if let each = arguments.each {
            Timer.scheduledTimer(withTimeInterval: each, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { if let self, let next = self.playlist.next { self.play(next) } }
            }
        }
    }

    private var isolation: IsolatedDecoding? { arguments.inProcess ? nil : .bundled }

    private func play(_ url: URL) {
        closePlayer()
        playlist.move(to: url)
        var options = Player.Options()
        options.volume = arguments.mute || Settings.muted ? 0 : Float(Settings.volume)
        options.hardwareDecoding = !arguments.softwareDecoding && Settings.hardwareDecoding
        options.isolation = isolation
        options.audioLanguages = Settings.audioLanguages
        options.subtitleLanguages = Settings.subtitleLanguages
        if keepsRecords, Settings.resume, let position = ResumeStore().position(for: url) {
            options.startTime = position
            show("Continuing at \(timeText(position))")
        }
        let player = Player(url: url, options: options)
        self.player = player
        player.onOpen = { [weak self, weak player] info in
            MainActor.assumeIsolated { if let self, self.player === player { self.opened(url, info) } }
        }
        player.onStateChange = { [weak self, weak player] state in
            MainActor.assumeIsolated { if let self, self.player === player { self.changed(to: state) } }
        }
        view.player = player
        view.options.placement = Placement()
        view.options.adjustments = keepsRecords ? AdjustmentStore().adjustments(for: url) : Adjustments()
        adjustPanel?.close() // it shows the previous file's values
        applySettings()
        window?.title = url.lastPathComponent
        window?.representedURL = url
        showWindow(nil)
        window?.makeFirstResponder(stage)
        if keepsRecords { NSDocumentController.shared.noteNewRecentDocumentURL(url) }
        player.open()
    }

    func closePlayer() {
        rememberPosition()
        view.setAnimating(false)
        view.player = nil
        player?.close()
        player = nil
        info = nil
        grabber = nil
        (audioDelay, subtitleDelay) = (0, 0)
        hovered(nil)
        nowPlaying.clear()
        updateActivity()
        state = .idle
    }

    private func rememberPosition() {
        guard keepsRecords, let player, player.url.isFileURL, let info, info.duration > 0 else { return }
        ResumeStore().save(state == .ended ? info.duration : player.currentTime, duration: info.duration, for: player.url)
    }

    func windowWillClose(_ notification: Notification) {
        if wantsPiP { pip.stop() }
        adjustPanel?.close()
        // With --stats-json the report is written at exit, so keep the player until then.
        if arguments.statsJSON == nil { closePlayer() }
        [overlayTimer, clockTimer, hideTimer, messageTimer, energyTimer].forEach { $0?.invalidate() }
    }

    private func opened(_ url: URL, _ info: MediaInfo) {
        self.info = info
        bar.scrubber.chapters = info.chapters
        if info.video != nil, url.isFileURL { grabber = FrameGrabber(url: url, isolation: isolation) }
        showControls()
        guard let window, let video = info.video, !window.styleMask.contains(.fullScreen),
              let screen = (window.screen ?? NSScreen.main)?.visibleFrame else { return }
        // Pixel-for-pixel if it fits, otherwise as large as comfortably fits.
        let scale = window.backingScaleFactor
        var size = NSSize(width: video.displaySize.width / scale, height: video.displaySize.height / scale)
        let shrink = min(1, screen.width * 0.9 / size.width, screen.height * 0.85 / size.height)
        size = NSSize(width: max(400, size.width * shrink), height: max(225, size.height * shrink))
        window.setContentSize(size)
        window.center()
        if let index = arguments.screen, NSScreen.screens.indices.contains(index) {
            let area = NSScreen.screens[index].visibleFrame
            window.setFrameOrigin(NSPoint(x: area.midX - window.frame.width / 2, y: area.midY - window.frame.height / 2))
        }
    }

    private func changed(to state: Player.State) {
        self.state = state
        view.setAnimating(state == .playing)
        bar.update(playing: state == .playing || state == .buffering || (state == .seeking && player?.intendsToPlay == true))
        updateActivity()
        updateTime()
        updateNowPlaying()
        pip.refresh()
        switch state {
        case .paused: showControls()
        case .buffering:
            showControls()
            show("Buffering…")
        case .playing: showControls() // restarts the timer that hides them
        case .ended:
            rememberPosition()
            if keepsRecords, Settings.autoNext, let next = playlist.next { play(next) } else { showControls() }
        case .failed(let reason):
            if arguments.exitAfter != nil { return NSLog("Playback failed: \(reason)") }
            guard let window else { return }
            let alert = NSAlert()
            alert.messageText = "This file can't be played"
            alert.informativeText = reason
            alert.beginSheetModal(for: window)
        default: break
        }
    }

    /// Keep the display awake while a video plays, and only then.
    private func updateActivity() {
        let wanted = state == .playing && player != nil
        if wanted, activity == nil {
            let options: ProcessInfo.ActivityOptions = info?.video == nil ? [.userInitiated] : [.userInitiated, .idleDisplaySleepDisabled]
            activity = ProcessInfo.processInfo.beginActivity(options: options, reason: "Playing media")
        } else if !wanted, let running = activity {
            ProcessInfo.processInfo.endActivity(running)
            activity = nil
        }
    }

    private func updateNowPlaying() {
        guard let player, let info, state != .opening else { return }
        nowPlaying.update(title: info.title ?? player.url.deletingPathExtension().lastPathComponent, time: player.currentTime,
                          duration: info.duration, speed: player.speed, playing: state == .playing)
    }

    // MARK: Controls

    private func updateTime() {
        guard let player else { return }
        bar.update(time: player.currentTime, duration: info?.duration ?? 0)
    }

    private func showControls() {
        NSCursor.setHiddenUntilMouseMoves(false)
        if bar.isHidden { updateTime() }
        bar.isHidden = false
        bar.alphaValue = 1
        view.bottomInset = ControlBar.height + 20
        if clockTimer == nil {
            let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.updateTime() } }
            RunLoop.main.add(timer, forMode: .common)
            clockTimer = timer
        }
        hideTimer?.invalidate()
        guard state == .playing else { return }
        let timer = Timer(timeInterval: 2.5, repeats: false) { [weak self] _ in MainActor.assumeIsolated { self?.hideControls() } }
        RunLoop.main.add(timer, forMode: .common)
        hideTimer = timer
    }

    func hideControls() {
        guard state == .playing, !bar.scrubber.dragging, let window else { return }
        let mouse = bar.convert(window.mouseLocationOutsideOfEventStream, from: nil)
        if bar.bounds.contains(mouse), window.isKeyWindow { return showControls() } // about to click something
        NSAnimationContext.runAnimationGroup { $0.duration = 0.2; bar.animator().alphaValue = 0 } completionHandler: { [weak self] in
            MainActor.assumeIsolated { if let self, self.bar.alphaValue < 0.1 { self.bar.isHidden = true } }
        }
        hovered(nil)
        clockTimer?.invalidate()
        clockTimer = nil
        view.bottomInset = 0
        if window.styleMask.contains(.fullScreen) { NSCursor.setHiddenUntilMouseMoves(true) }
    }

    /// A short note in the corner.
    private func show(_ text: String) {
        message.stringValue = " \(text) "
        message.isHidden = false
        messageTimer?.invalidate()
        messageTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.message.isHidden = true }
        }
    }

    func hovered(_ at: (time: Double, x: CGFloat)?) {
        guard let at, let grabber else {
            grabber?.cancel()
            preview.isHidden = true
            previewTime.isHidden = true
            preview.image = nil
            return
        }
        let size = NSSize(width: 192, height: 108)
        let x = stage.convert(NSPoint(x: at.x, y: 0), from: bar.scrubber).x, bottom = bar.frame.maxY + 10
        let left = min(max(8, x - size.width / 2), stage.bounds.width - size.width - 8)
        let chapter = info?.chapters.last { $0.start <= at.time }.map { "  " + $0.title } ?? ""
        previewTime.stringValue = " \(timeText(at.time))\(chapter) "
        previewTime.sizeToFit()
        previewTime.frame.origin = NSPoint(x: min(max(8, x - previewTime.frame.width / 2), stage.bounds.width - previewTime.frame.width - 8), y: bottom)
        preview.frame = NSRect(origin: NSPoint(x: left, y: bottom + 20), size: size)
        previewTime.isHidden = false
        let renderer = stillRenderer
        grabber.frame(near: at.time) { [weak self] frame in
            let image = renderer.image(of: frame, maxSize: CGSize(width: 384, height: 216), toneMapped: true)
            DispatchQueue.main.async {
                guard let self, let image, !self.previewTime.isHidden else { return }
                self.preview.image = NSImage(cgImage: image, size: .zero)
                self.preview.isHidden = false
            }
        }
    }

    /// Sideways seeks, up and down changes the volume; whichever starts first keeps the gesture.
    private func scrolled(_ dx: CGFloat, _ dy: CGFloat, _ ended: Bool) {
        guard let player, let info else { return }
        if scrollSeek != nil || abs(dx) > abs(dy) {
            let target = min(max(0, (scrollSeek ?? player.currentTime) + dx * 0.15), info.duration)
            scrollSeek = ended ? nil : target
            player.seek(to: target, exact: ended)
            show(timeText(target))
        } else if dy != 0 {
            setVolume(Settings.volume + dy / 400)
        } else if ended, let target = scrollSeek {
            player.seek(to: target)
            scrollSeek = nil
        }
    }

    private func dropped(_ urls: [URL]) {
        let subtitles = urls.filter { ["srt", "ass", "ssa", "vtt", "sup", "idx", "sub"].contains($0.pathExtension.lowercased()) }
        if !subtitles.isEmpty, subtitles.count == urls.count { subtitles.forEach(addSubtitles) } else { open(urls.filter { !subtitles.contains($0) }) }
    }

    func addSubtitles(_ url: URL) {
        guard let player else { return }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result { try player.addSubtitles(from: url) }
            DispatchQueue.main.async {
                if case .failure(let error) = result { self?.show(error.localizedDescription) } else { self?.show("Subtitles: \(url.lastPathComponent)") }
            }
        }
    }

    private func setVolume(_ value: Double) {
        Settings.muted = false
        Settings.volume = min(max(value, 0), 1) // the settings observer applies it
        show("Volume \(Int((Settings.volume * 100).rounded()))%")
    }

    // MARK: Commands

    @objc func performCommand(_ sender: NSMenuItem) {
        if let command = (sender.representedObject as? String).flatMap(Command.init) { run(command) }
    }

    func run(_ command: Command) {
        guard command != .statistics else { return toggleStats() }
        guard command != .fullScreen else { window?.toggleFullScreen(nil); return }
        guard let player else { return }
        switch command {
        case .playPause: player.togglePause()
        case .back: skip(-5)
        case .forward: skip(5)
        case .backLong: skip(-60)
        case .forwardLong: skip(60)
        case .startOver: player.seek(to: 0)
        case .stepBack: player.step(forward: false)
        case .stepForward: player.step(forward: true)
        case .slower: setSpeed(Self.speeds.last { $0 < player.speed - 0.001 })
        case .faster: setSpeed(Self.speeds.first { $0 > player.speed + 0.001 })
        case .normalSpeed: setSpeed(1)
        case .previousChapter: chapter(-1)
        case .nextChapter: chapter(1)
        case .previousFile: if let url = playlist.previous { play(url) }
        case .nextFile: if let url = playlist.next { play(url) }
        case .volumeUp: setVolume(Settings.volume + 0.05)
        case .volumeDown: setVolume(Settings.volume - 0.05)
        case .mute:
            Settings.muted.toggle()
            show(Settings.muted ? "Muted" : "Sound on")
        case .nextAudio:
            let tracks = info?.tracks(.audio) ?? []
            guard tracks.count > 1 else { return show("No other audio track") }
            let now = tracks.firstIndex { $0.id == player.audioTrack } ?? -1
            chooseAudio(tracks[(now + 1) % tracks.count])
        case .audioEarlier, .audioLater:
            audioDelay = ((audioDelay + (command == .audioLater ? 0.05 : -0.05)) * 100).rounded() / 100
            player.setAudioDelay(audioDelay)
            show(String(format: "Audio delay %+.2f s", audioDelay))
        case .nextSubtitle:
            let tracks = player.subtitles.tracks
            guard !tracks.isEmpty else { return show("No subtitles") }
            let now = tracks.firstIndex { $0.id == player.subtitles.selectedTrack?.id } ?? -1
            chooseSubtitle(now + 1 < tracks.count ? tracks[now + 1] : nil)
        case .subtitleEarlier, .subtitleLater:
            subtitleDelay = ((subtitleDelay + (command == .subtitleLater ? 0.1 : -0.1)) * 10).rounded() / 10
            applySettings()
            show(String(format: "Subtitle delay %+.1f s", subtitleDelay))
        case .subtitleLarger: Settings.subtitleScale = min(Settings.subtitleScale + 0.1, 2.5)
        case .subtitleSmaller: Settings.subtitleScale = max(Settings.subtitleScale - 0.1, 0.5)
        case .pictureInPicture: togglePiP()
        case .fill: view.options.placement.fill.toggle()
        case .crop:
            let now = Self.crops.firstIndex { $0.shape == view.options.placement.crop } ?? 0
            let next = Self.crops[(now + 1) % Self.crops.count]
            view.options.placement.crop = next.shape
            show(next.shape == nil ? "No crop" : "Crop to \(next.name)")
        case .resetZoom: view.options.placement = Placement()
        case .adjustments: showAdjustments()
        case .loadShader: chooseShader()
        case .removeShader: view.options.shader = nil
        case .screenshot: screenshot()
        case .fullScreen, .statistics: break
        }
    }

    private func showAdjustments() {
        adjustPanel?.close()
        let panel = NSPanel(contentRect: .zero, styleMask: [.titled, .closable, .utilityWindow], backing: .buffered, defer: false)
        panel.title = "Adjust Picture"
        panel.isReleasedWhenClosed = false
        panel.contentViewController = NSHostingController(rootView: AdjustmentsView(values: view.options.adjustments) { [weak self] values in
            guard let self, let player else { return }
            view.options.adjustments = values
            if keepsRecords { AdjustmentStore().save(values, for: player.url) }
        })
        if let window { panel.setFrameTopLeftPoint(NSPoint(x: window.frame.minX + 20, y: window.frame.maxY - 50)) }
        window?.addChildWindow(panel, ordered: .above)
        panel.makeKeyAndOrderFront(nil)
        adjustPanel = panel
    }

    private func chooseShader() {
        guard let window else { return }
        let panel = NSOpenPanel()
        panel.message = "Choose a Metal file that defines picture_shader."
        panel.beginSheetModal(for: window) { [weak self] response in
            MainActor.assumeIsolated { if response == .OK, let url = panel.url { self?.loadShader(url) } }
        }
    }

    func loadShader(_ url: URL) {
        do {
            view.options.shader = try UserShader(contentsOf: url, device: stillRenderer.device)
            show("Shader: \(url.lastPathComponent)")
        } catch {
            guard let window else { return }
            let alert = NSAlert()
            alert.messageText = "This shader does not compile"
            alert.informativeText = (error as? RenderError)?.message ?? error.localizedDescription
            alert.beginSheetModal(for: window)
        }
    }

    private static let speeds = [0.25, 0.5, 0.75, 1, 1.25, 1.5, 1.75, 2, 3, 4]

    private func skip(_ seconds: Double) {
        player?.seek(by: seconds)
        show(seconds < 0 ? "−\(Int(-seconds)) s" : "+\(Int(seconds)) s")
        updateTime()
    }

    private func setSpeed(_ speed: Double?) {
        guard let speed else { return }
        player?.setSpeed(speed)
        show("\(speed.formatted())×")
    }

    private func chapter(_ step: Int) {
        guard let player, let chapters = info?.chapters, !chapters.isEmpty else { return show("No chapters") }
        // Shortly after a chapter begins, "previous" means the one before it.
        let now = chapters.lastIndex { $0.start <= player.currentTime + 0.05 - (step < 0 ? 3 : 0) } ?? -1
        let target = step < 0 ? max(0, now) : now + 1
        guard chapters.indices.contains(target) else { return }
        player.seek(to: chapters[target].start)
        show(chapters[target].title)
    }

    private func chooseAudio(_ track: MediaInfo.Track) {
        player?.selectAudio(track.id)
        show("Audio: \(label(track.language, track.title, track.codec))")
    }

    private func chooseSubtitle(_ track: SubtitleTrack?) {
        player?.selectSubtitle(track?.id)
        show("Subtitles: \(track.map { label($0.language, $0.title ?? $0.file?.lastPathComponent, $0.codec) } ?? "off")")
    }

    private func label(_ language: String?, _ title: String?, _ codec: String) -> String {
        let name = language.flatMap { $0 == "und" ? nil : Locale.current.localizedString(forLanguageCode: $0) ?? $0 }
        let parts = [name, title].compactMap { $0 }
        return parts.isEmpty ? codec : parts.joined(separator: " – ")
    }

    private func screenshot() {
        guard let player else { return }
        let time = player.currentTime, renderer = stillRenderer, still = view.currentFrame
        guard let frame = still else { return }
        let stamp = timeText(time).replacingOccurrences(of: ":", with: ".")
        let folder = FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask)[0]
        let base = "\(player.url.deletingPathExtension().lastPathComponent) \(stamp)"
        var url = folder.appendingPathComponent(base + ".png"), number = 2
        while FileManager.default.fileExists(atPath: url.path) { url = folder.appendingPathComponent("\(base) \(number).png"); number += 1 }
        let target = url
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result { () throws -> Void in
                guard let image = renderer.image(of: frame) else { throw RenderError(message: "Could not draw the frame") }
                try VideoRenderer.writePNG(image, to: target)
            }
            DispatchQueue.main.async {
                if case .failure(let error) = result { self?.show("Screenshot failed: \((error as? RenderError)?.message ?? error.localizedDescription)") }
                else { self?.show("Saved in Pictures") }
            }
        }
    }

    // MARK: Menus

    /// Tracks and speed, for the button in the control bar.
    private func optionsMenu() -> NSMenu {
        let menu = NSMenu()
        addTracks(to: menu, audio: true)
        menu.addItem(.separator())
        addTracks(to: menu, audio: false)
        menu.addItem(.separator())
        menu.addItem(.sectionHeader(title: "Speed"))
        for speed in Self.speeds { add(to: menu, "\(speed.formatted())×", on: player?.speed == speed) { $0.setSpeed(speed) } }
        return menu
    }

    private func addTracks(to menu: NSMenu, audio: Bool) {
        guard let player else { return }
        if audio {
            menu.addItem(.sectionHeader(title: "Audio"))
            for track in info?.tracks(.audio) ?? [] {
                add(to: menu, "\(label(track.language, track.title, track.codec)) (\(track.codec), \(track.channels) ch)", on: track.id == player.audioTrack) { $0.chooseAudio(track) }
            }
        } else {
            let selected = player.subtitles.selectedTrack
            menu.addItem(.sectionHeader(title: "Subtitles"))
            add(to: menu, "Off", on: selected == nil) { $0.chooseSubtitle(nil) }
            for track in player.subtitles.tracks {
                add(to: menu, label(track.language, track.title ?? track.file?.lastPathComponent, track.codec) + (track.isForced ? " (forced)" : ""),
                    on: track.id == selected?.id) { $0.chooseSubtitle(track) }
            }
        }
    }

    private final class Action: NSObject {
        let body: (PlayerWindowController) -> Void
        init(_ body: @escaping (PlayerWindowController) -> Void) { self.body = body }
    }

    private func add(to menu: NSMenu, _ title: String, on: Bool, _ body: @escaping (PlayerWindowController) -> Void) {
        let item = NSMenuItem(title: title, action: #selector(performAction(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = Action(body)
        item.state = on ? .on : .off
        menu.addItem(item)
    }

    /// Picture shapes that films are commonly made in.
    static let crops: [(name: String, shape: Double?)] = [
        ("none", nil), ("16:9", 16.0 / 9), ("1.85:1", 1.85), ("2:1", 2), ("2.35:1", 2.35), ("2.39:1", 2.39), ("4:3", 4.0 / 3),
    ]

    @objc private func performAction(_ sender: NSMenuItem) { (sender.representedObject as? Action)?.body(self) }

    /// The track lists at the end of the Audio and Subtitles menus.
    func menuNeedsUpdate(_ menu: NSMenu) {
        for item in menu.items.reversed() where item.tag == 1 || item.representedObject is Action || item.isSectionHeader { menu.removeItem(item) }
        guard player != nil else { return }
        let divider = NSMenuItem.separator()
        divider.tag = 1
        menu.addItem(divider)
        addTracks(to: menu, audio: menu.title == Command.Menu.audio.rawValue)
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        guard let command = (item.representedObject as? String).flatMap(Command.init) else { return true }
        switch command {
        case .statistics: item.state = overlay.isHidden ? .off : .on; return true
        case .fullScreen: return true
        case .mute: item.state = Settings.muted ? .on : .off; return player != nil
        case .pictureInPicture: item.state = wantsPiP ? .on : .off; return info?.video != nil
        case .removeShader: return view.options.shader != nil
        case .fill: item.state = view.options.placement.fill ? .on : .off; return player != nil
        case .nextFile: return playlist.next != nil
        case .previousFile: return playlist.previous != nil
        case .nextChapter, .previousChapter: return info?.chapters.isEmpty == false
        default:
            if case .failed = state { return false }
            return player != nil
        }
    }

    private func toggleStats() {
        overlay.isHidden.toggle()
        overlayTimer?.invalidate()
        overlayTimer = nil
        guard !overlay.isHidden else { return }
        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateOverlay() }
        }
        RunLoop.main.add(timer, forMode: .common)
        overlayTimer = timer
        updateOverlay()
    }

    /// The controls as an image, for checking the layout without anyone at the screen.
    func snapshot(to url: URL) throws {
        showControls()
        stage.layoutSubtreeIfNeeded()
        hovered((time: (info?.duration ?? 0) / 2, x: bar.scrubber.bounds.width / 2))
        RunLoop.main.run(until: Date().addingTimeInterval(1))
        guard let picture = stage.bitmapImageRepForCachingDisplay(in: stage.bounds) else { return }
        stage.cacheDisplay(in: stage.bounds, to: picture)
        try picture.representation(using: .png, properties: [:])?.write(to: url)
    }

    // MARK: Statistics

    private func updateOverlay() {
        guard let player else { return overlay.stringValue = " No file " }
        let recent = player.stats.recent(), queues = player.queues
        func ms(_ s: Double) -> String { String(format: "%.1f ms", s * 1000) }
        var lines = [String]()
        if let v = info?.video {
            lines.append(String(format: "%@ %d×%d %.3f fps", v.codec, v.width, v.height, v.frameRate))
        }
        if let a = info?.audio { lines.append("\(a.codec) \(a.sampleRate) Hz \(a.channels) ch") }
        let time = player.clock.time()
        lines += [
            "path      \(player.stats.isHardware ? "VideoToolbox" : "software") decode → \(view.isDirect ? "direct" : "Metal")",
            String(format: "time      %.2f / %.2f s", time.isFinite ? time : 0, info?.duration ?? 0),
            "decode    \(ms(recent.decode))",
            "gpu       \(ms(recent.render))",
            "a/v error \(ms(recent.error))",
            String(format: "judder    %.1f%% at %.0f Hz", player.stats.judder * 100, 1 / player.stats.refresh),
            "dropped   \(player.stats.dropped)   hidden \(player.frames.staleCount)",
            "underrun  \(player.underrunFrames) samples",
            String(format: "queues    video %d pkt, audio %d pkt, %.1f MB", queues.videoPackets, queues.audioPackets, Double(queues.bytes) / 1e6),
            String(format: "ready     %d frames, %.2f s audio", queues.frames, queues.audioSeconds),
        ]
        overlay.stringValue = lines.map { " \($0) " }.joined(separator: "\n")
    }

    /// Measurement report for --stats-json.
    func report() throws -> Data {
        guard let player else { return Data("{}".utf8) }
        func summary(_ values: [Double]) -> [String: Double] {
            guard !values.isEmpty else { return [:] }
            let sorted = values.map { $0 * 1000 }.sorted()
            func at(_ q: Double) -> Double { sorted[min(sorted.count - 1, Int(Double(sorted.count) * q))] }
            return ["mean": sorted.reduce(0, +) / Double(sorted.count), "min": sorted[0], "p05": at(0.05),
                    "p50": at(0.5), "p95": at(0.95), "max": sorted[sorted.count - 1]]
        }
        let shown = player.stats.presentations
        // Ours and the decoder's, without the GPU, the media engine and the window server.
        let decoder = player.decoderProcess
        let usage = [getpid(), decoder ?? 0].filter { $0 > 0 }.map(Self.usage)
        let report: [String: Any] = [
            "file": player.url.lastPathComponent,
            "state": "\(player.currentState)",
            "windowVisible": window?.occlusionState.contains(.visible) ?? false,
            "clock": { let t = player.clock.time(); return t.isFinite ? t : -1 }() as Double,
            "presented": shown.count,
            "presentations": ["pts": shown.map(\.pts), "host": shown.map(\.host), "target": shown.map(\.target)],
            "hardware": player.stats.isHardware,
            "cpuSeconds": usage.map(\.seconds).reduce(0, +),
            "cpuEnergyJoules": usage.map(\.joules).reduce(0, +),
            "cpuInstructions": usage.map(\.instructions).reduce(0, +),
            "decoderProcess": Int(decoder ?? 0),
            "direct": view.isDirect,
            "directFrames": view.directStatistics.frames,
            "directClockErrorMs": view.directStatistics.worstClockError * 1000,
            "dropped": player.stats.dropped,
            "hidden": player.frames.staleCount,
            "judderPercent": player.stats.judder * 100,
            "plannedJudderPercent": player.stats.plannedJudder * 100,
            "lateMs": summary(shown.map { $0.host - $0.target }),
            "refreshHz": 1 / player.stats.refresh,
            "underrunFrames": player.underrunFrames,
            "avErrorMs": summary(shown.map(\.error)),
            "intervalMs": summary(zip(shown.dropFirst(), shown).map { $0.host - $1.host }),
            "decodeMs": summary(player.stats.decodeTimes),
            "gpuMs": summary(player.stats.renderTimes),
        ]
        return try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
    }

    private static func usage(of process: pid_t) -> (seconds: Double, joules: Double, instructions: Double) {
        var usage = rusage_info_v6(), units = mach_timebase_info_data_t()
        mach_timebase_info(&units)
        _ = withUnsafeMutablePointer(to: &usage) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(process, RUSAGE_INFO_V6, $0) }
        }
        let ticks = Double(usage.ri_user_time + usage.ri_system_time)
        return (ticks * Double(units.numer) / Double(units.denom) / 1e9, Double(usage.ri_energy_nj) / 1e9, Double(usage.ri_instructions))
    }
}
