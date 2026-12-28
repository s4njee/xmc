import CAudioRing
import Foundation
import QuartzCore

/// Plays one file. Create a new player for each file, and call `close()` when done with it:
/// the worker threads keep the player alive until then.
///
/// A `MediaPipeline` reads and decodes the file and fills
///   the FrameQueue, pulled by the renderer, and
///   the AudioRing, pulled by the audio device, which drives the clock.
///
/// Seeks, speed changes and track switches are all a `Restart`: a new generation number that
/// makes every thread drop its old work and begin again from one position.
public final class Player: @unchecked Sendable {
    public enum State: Equatable, Sendable { 
        case idle, opening, playing, paused, seeking, ended, failed(String)
        /// Playing, but waiting for data.
        case buffering
    }

    public struct Options: Sendable {
        public var volume: Float = 1
        public var hardwareDecoding = true
        /// Load `movie.en.srt` and the like along with `movie.mkv`.
        public var findsSubtitleFiles = true
        /// ISO codes, most wanted first. Empty: only show what the file marks as default or forced.
        public var subtitleLanguages: [String] = []
        /// ISO codes, most wanted first. Empty: the file's own default.
        public var audioLanguages: [String] = []
        /// Where files are read and decoded: in a sandboxed service, or in this process when nil.
        public var isolation = IsolatedDecoding.standard
        /// Position to begin at.
        public var startTime = 0.0
        public init() {}
    }

    public struct Queues: Sendable {
        public let videoPackets, audioPackets, frames: Int
        public let audioSeconds: Double
        public let bytes: Int
    }

    public static let speedRange = 0.25...4.0

    public let url: URL
    public let clock = PlaybackClock()
    public let frames = FrameQueue(capacity: 8)
    public let stats = PlaybackStats()
    public let subtitles: SubtitleStore
    /// Called on the main thread.
    public var onStateChange: ((State) -> Void)?
    /// Called on the main thread once the file is open.
    public var onOpen: ((MediaInfo) -> Void)?
    /// Called on the main thread when subtitle tracks appear or the selection changes.
    public var onSubtitlesChange: (() -> Void)?
    /// Called on any thread when a paused picture changes and should be drawn.
    public var onDisplayNeeded: (() -> Void)?

    private let queue = DispatchQueue(label: "xmc.player") // owns everything below unless noted
    private var pipeline: MediaPipeline?
    private let options: Options
    private var volume: Float
    private var state = State.idle
    private let limits: PacketBuffer.Limits
    private var opened: PipelineOpened?
    private var output: AudioOutput?
    /// Set while a new service is being prepared: where to go on.
    private var recovery: Double?
    private var lostAt = -Double.infinity
    private var hasVideo = false
    private var timer: DispatchSourceTimer?
    private var wantsPlay = true
    private var restart = Restart()
    /// The clock is running (or paused mid-run) for the current generation.
    private var started = false
    /// The current generation has its first picture, or has no video to wait for.
    private var pictureReady = false
    private var restartedAt = 0.0
    private var queuedSeek: (target: Double, exact: Bool)?
    /// After stepping, audio no longer matches the picture and needs a restart before playing.
    private var needsAudioResync = false
    private var queuedSteps: [Bool] = [] // true = forward
    /// The restart in progress is a step back: stand on the frame's own time, not on the target.
    private var steppingBack = false

    // Shared with the worker threads.
    private let flags = NSLock()
    private struct Progress {
        var generation = 0
        var videoDone = true
        var audioReady = true // the ring has been emptied for this generation
        var audioDone = true
        var videoEnd = 0.0
        var announced = false // the first picture has arrived
        var error: MediaError?
    }
    private var progress = Progress()
    private var closed = false
    private var discardAudio = false
    private var ring: AudioRing? // stays when the device is lost
    private let opening = DispatchGroup()

    public convenience init(url: URL, options: Options = Options()) { self.init(url: url, options: options, limits: .init()) }

    init(url: URL, options: Options, limits: PacketBuffer.Limits) {
        self.url = url
        self.limits = limits
        subtitles = SubtitleStore(remote: options.isolation.map { _ in RemoteSubtitles() })
        self.options = options
        volume = options.volume
    }

    // MARK: Control

    public func open() {
        queue.async { [weak self] in
            guard let self, self.state == .idle else { return }
            self.set(.opening)
            self.load()
        }
    }

    private func makePipeline() -> MediaPipeline {
        guard let isolation = options.isolation, let remote = subtitles.remote else {
            return LocalPipeline(source: MediaSource(url: url), subtitles: subtitles, client: self, limits: limits)
        }
        return RemotePipeline(url: url, isolation: isolation, subtitles: remote, client: self,
                              onLost: { [weak self] pipeline in self?.queue.async { self?.lost(pipeline) } })
    }

    /// Opens the file, or opens it again after the service was lost.
    private func load(retries: Int = 1) {
        let pipeline = makePipeline(), sound = output.map { (rate: Int($0.ring.sampleRate), channels: $0.ring.channels) }
        self.pipeline = pipeline
        // A server can take its time, and everyone else needs the queue meanwhile.
        opening.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let device = sound ?? AudioOutput.deviceFormat()
            let result = Result { try pipeline.open(self.pipelineOptions(device)) }
            self.opening.leave()
            self.queue.async {
                guard !self.flags.withLock({ self.closed }), self.pipeline === pipeline else { return }
                do {
                    let file = try result.get()
                    // `lost` leaves this to us as long as the file is not open.
                    if (pipeline as? RemotePipeline)?.wasLost == true { throw ServiceLost() }
                    if self.recovery == nil { try self.finishOpening(file, device) } else { self.finishRecovery() }
                } catch is ServiceLost where retries > 0 {
                    pipeline.close()
                    self.load(retries: retries - 1)
                } catch { self.fail(error is ServiceLost ? Self.crashMessage : error.localizedDescription) }
            }
        }
    }

    private static let crashMessage = "The decoder stopped twice at this place in the file"

    /// The service crashed, probably because of the file. Try once to go on from here in a new one.
    private func lost(_ old: RemotePipeline) {
        guard pipeline === old, opened != nil, recovery == nil, !flags.withLock({ closed }) else { return } // `load` handles the rest
        let now = CACurrentMediaTime(), target = queuedSeek?.target ?? position
        output?.pause()
        clock.hold(at: target)
        stopTimer()
        (started, pictureReady) = (false, false)
        queuedSteps.removeAll()
        // Frees whoever waits to hand something over.
        restart.generation += 1
        let generation = restart.generation
        flags.withLock { progress = Progress(generation: generation, videoDone: false, audioReady: false, audioDone: false) }
        frames.reset(generation: generation)
        old.close()
        guard now - lostAt > 10 else { return fail(Self.crashMessage) }
        lostAt = now
        recovery = target
        if ![.ended, .opening].contains(state) { set(.seeking) }
        load()
    }

    private func finishRecovery() {
        guard let target = recovery else { return }
        recovery = nil
        if state != .ended { begin(at: target, exact: true) }
    }

    private func pipelineOptions(_ device: (rate: Int, channels: Int)?) -> PipelineOptions {
        PipelineOptions(hardware: options.hardwareDecoding, audioLanguages: options.audioLanguages,
                        outputRate: device?.rate ?? 0, channels: device?.channels ?? 0)
    }

    public func play() { queue.async { [weak self] in self?.setWantsPlay(true) } }
    public func pause() { queue.async { [weak self] in self?.setWantsPlay(false) } }
    public func togglePause() {
        queue.async { [weak self] in
            guard let self else { return }
            self.setWantsPlay(self.state == .ended || !self.wantsPlay)
        }
    }

    /// Go to a time. Exact seeks land on the frame shown at that time; inexact ones on the
    /// nearest earlier keyframe, which is fast enough to follow a dragged scrubber.
    public func seek(to time: Double, exact: Bool = true) {
        queue.async { [weak self] in self?.requestSeek(time, exact: exact) }
    }

    public func seek(by offset: Double) {
        queue.async { [weak self] in
            guard let self else { return }
            self.requestSeek((self.queuedSeek?.target ?? self.position) + offset, exact: true)
        }
    }

    /// Pause and move by one frame.
    public func step(forward: Bool) { queue.async { [weak self] in self?.stepFrame(forward: forward) } }

    public func setSpeed(_ speed: Double) {
        queue.async { [weak self] in
            guard let self else { return }
            let speed = min(max(speed, Self.speedRange.lowerBound), Self.speedRange.upperBound)
            guard speed != self.restart.speed else { return }
            self.restart.speed = speed
            if self.isLoaded { self.begin(at: self.position, exact: true) }
        }
    }

    public func selectAudio(_ track: Int32?) {
        queue.async { [weak self] in
            guard let self, self.isLoaded, self.restart.audioStream != track ?? -1 else { return }
            self.restart.audioStream = track ?? -1
            self.begin(at: self.position, exact: true)
        }
    }

    /// nil turns subtitles off. Takes effect at once, without interrupting playback.
    public func selectSubtitle(_ track: Int32?) {
        subtitles.select(track)
        tracksChanged()
    }

    public func setSubtitleStyle(_ style: SubtitleStyle) {
        subtitles.style = style
        onDisplayNeeded?()
    }

    /// Adds a subtitle file and shows it. Blocks while reading, so call it off the main thread.
    public func addSubtitles(from url: URL) throws {
        let language = SubtitleFiles.language(in: url.deletingPathExtension().lastPathComponent.split(separator: ".").dropFirst().map(String.init))
        selectSubtitle(try subtitles.load(file: url, language: language).id)
    }

    private func tracksChanged() {
        DispatchQueue.main.async { [weak self] in self?.onSubtitlesChange?() }
        onDisplayNeeded?()
    }

    public func setVolume(_ volume: Float) {
        queue.async { [weak self] in
            self?.volume = volume
            self?.output?.volume = volume
        }
    }

    /// Positive values play the sound later relative to the picture.
    public func setAudioDelay(_ seconds: Double) { clock.setAudioDelay(seconds) }

    /// Stops playback and waits for the worker threads to finish.
    public func close() {
        flags.withLock { closed = true }
        queue.sync {
            stopTimer()
            pipeline?.cancel()
            frames.abort()
            output?.stop()
            opening.wait()
            pipeline?.close()
            pipeline = nil
            opened = nil
            output = nil
            if state != .ended { state = .idle }
        }
    }

    // MARK: Inspection

    public var currentState: State { queue.sync { state } }
    /// Whether playback continues once buffering or seeking is over.
    public var intendsToPlay: Bool { queue.sync { wantsPlay && state != .ended } }
    public var info: MediaInfo? { queue.sync { opened?.info } }
    /// The process that reads and decodes the file, when it is not this one.
    public var decoderProcess: pid_t? { queue.sync { (pipeline as? RemotePipeline)?.processIdentifier } }
    public var speed: Double { queue.sync { restart.speed } }
    public var audioTrack: Int32? { queue.sync { restart.audioStream >= 0 ? restart.audioStream : nil } }
    /// Where playback is, or where a seek in progress is heading.
    public var currentTime: Double { queue.sync { queuedSeek?.target ?? position } }
    public var underrunFrames: Int { queue.sync { output.map { Int(xmc_ring_underrun_frames($0.ring.raw)) } ?? 0 } }
    public var queues: Queues {
        queue.sync {
            let status = pipeline?.status ?? PipelineStatus()
            return Queues(videoPackets: status.videoPackets, audioPackets: status.audioPackets, frames: frames.count,
                          audioSeconds: output?.ring.secondsQueued ?? 0, bytes: status.bytes)
        }
    }

    private var isLoaded: Bool { opened != nil && [.playing, .paused, .seeking, .ended, .opening, .buffering].contains(state) }

    private var position: Double {
        if let recovery { return recovery }
        let time = clock.time()
        guard time.isFinite else { return restart.target }
        let duration = pipeline?.status.isGrowing == true ? 0 : opened?.info.duration ?? 0
        return max(0, duration > 0 ? min(time, duration) : time)
    }

    // MARK: Opening

    private func finishOpening(_ file: PipelineOpened, _ device: (rate: Int, channels: Int)?) throws {
        if file.audioStream >= 0, let device {
            let clock = self.clock
            output = AudioOutput(sampleRate: device.rate, channels: device.channels, volume: volume,
                                 onLatency: { clock.setLatency($0) },
                                 onFailure: { [weak self] in self?.queue.async { self?.lostAudioDevice() } })
        }
        guard file.hasVideo || output != nil else { throw MediaError("Nothing to play") }
        opened = file
        flags.withLock { ring = output?.ring }
        hasVideo = file.hasVideo
        if output != nil { restart.audioStream = file.audioStream }

        if options.findsSubtitleFiles && hasVideo && url.isFileURL {
            for found in SubtitleFiles.matching(url) { _ = try? subtitles.load(file: found.url, language: found.language) }
        }
        selectSubtitle(preferredSubtitle())

        let info = file.info
        DispatchQueue.main.async { [weak self] in self?.onOpen?(info) }

        let start = options.startTime > 0 && options.startTime < info.duration ? options.startTime : 0
        begin(at: start, exact: true, moveDemuxer: start > 0)
    }

    private func preferredSubtitle() -> Int32? {
        let tracks = subtitles.tracks
        for wanted in options.subtitleLanguages {
            let matches = tracks.filter { languageCode($0.language) == languageCode(wanted) }
            if let track = matches.first(where: { !$0.isForced }) ?? matches.first { return track.id }
        }
        // Someone put a file next to the video on purpose.
        return (tracks.first { $0.file != nil } ?? tracks.first(where: \.isForced) ?? tracks.first(where: \.isDefault))?.id
    }

    // MARK: Restarting

    private func requestSeek(_ time: Double, exact: Bool) {
        guard isLoaded else { return }
        let duration = opened?.info.duration ?? 0
        let target = max(0, duration > 0 ? min(time, duration) : time)
        // While dragging, let the picture of the last seek arrive before starting the next one;
        // otherwise a fast drag would show nothing at all.
        if recovery != nil { return recovery = target }
        if !exact, !pictureReady, CACurrentMediaTime() - restartedAt < 0.5 {
            queuedSeek = (target, exact)
            return
        }
        begin(at: target, exact: exact)
    }

    /// Restart every thread at `target` with the current speed and tracks.
    private func begin(at target: Double, exact: Bool, moveDemuxer: Bool = true, container: Double? = nil,
                       attempt: Int = 0, keepSteps: Bool = false) {
        if recovery != nil { return recovery = target }
        output?.pause() // the audio thread may only empty the ring while the device is idle
        queuedSeek = nil
        if !keepSteps { queuedSteps.removeAll(); steppingBack = false }
        needsAudioResync = false
        started = false
        pictureReady = !hasVideo
        restartedAt = CACurrentMediaTime()
        restart.generation += 1
        restart.target = target
        restart.exact = exact
        restart.attempt = attempt
        restart.container = moveDemuxer ? container ?? target : nil
        let generation = restart.generation, withVideo = hasVideo, withAudio = output != nil
        flags.withLock {
            progress = Progress(generation: generation, videoDone: !withVideo, audioReady: !withAudio,
                                audioDone: !withAudio)
        }
        clock.hold(at: target)
        frames.reset(generation: generation)
        pipeline?.restart(restart)
        if state != .opening { set(.seeking) }
        startTimer()
    }

    /// Every frame decoded from this position is later than the target: move the demuxer back.
    private func moveFurtherBack(_ generation: Int) {
        guard generation == restart.generation, let container = restart.container else { return }
        begin(at: restart.target, exact: restart.exact, container: max(0, container - exp2(Double(restart.attempt))),
              attempt: restart.attempt + 1, keepSteps: true)
    }

    private func firstPicture(_ generation: Int, pts: Double) {
        guard generation == restart.generation else { return }
        pictureReady = true
        // The first picture can be later than the target at the start of a file or after an inexact seek.
        if !started, steppingBack || !restart.exact || pts > restart.target { clock.hold(at: pts) }
        onDisplayNeeded?()
        if let next = queuedSeek { begin(at: next.target, exact: next.exact) }
    }

    private func stepFrame(forward: Bool) {
        guard isLoaded, hasVideo, recovery == nil else { return }
        if state == .ended && forward { return }
        wantsPlay = false
        output?.pause()
        clock.pause()
        queuedSteps.append(forward)
        if queuedSteps.count == 1 { takeSteps() }
    }

    /// Works through queued steps, coming back later whenever the next frame is not decoded yet.
    private func takeSteps(waited: Int = 0) {
        while let forward = queuedSteps.first {
            let (current, next) = pictureReady ? frames.steps(at: clock.time()) : (nil, nil)
            guard let current else { return retrySteps(waited) }
            if forward {
                guard let next else {
                    // Nothing after this one: the last frame of the file.
                    if flags.withLock({ progress.videoDone }) { queuedSteps.removeFirst(); continue }
                    return retrySteps(waited)
                }
                started = true // nothing left to wait for; just stand on the frame
                clock.hold(at: next)
                frames.discard(before: next)
                needsAudioResync = true
                stopTimer()
                set(.paused)
                onDisplayNeeded?()
            } else if current > 0.001 {
                begin(at: current - 0.001, exact: true, keepSteps: true)
                steppingBack = true
            }
            queuedSteps.removeFirst()
        }
    }

    private func retrySteps(_ waited: Int) {
        guard waited < 1000, isLoaded else { return queuedSteps.removeAll() }
        queue.asyncAfter(deadline: .now() + 0.005) { [weak self] in self?.takeSteps(waited: waited + 1) }
    }

    private func update(_ generation: Int, _ change: (inout Progress) -> Void) {
        flags.withLock { if progress.generation == generation { change(&progress) } }
    }

    // MARK: State

    private func set(_ new: State) {
        guard state != new else { return }
        state = new
        DispatchQueue.main.async { [weak self] in self?.onStateChange?(new) }
    }

    private func fail(_ message: String) {
        stopTimer()
        output?.stop()
        set(.failed(message))
    }

    /// The timer only runs while there is something to wait for, so a paused player is idle.
    private func startTimer() {
        guard timer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(10), leeway: .milliseconds(3))
        timer.setEventHandler { [weak self] in self?.tick() }
        timer.resume()
        self.timer = timer
    }

    private func stopTimer() {
        timer?.cancel()
        timer = nil
    }

    private func tick() {
        let now = flags.withLock { progress }
        // A broken video track is only fatal when there is no audio to play instead.
        if let error = now.error, output == nil, restart.container == nil { return fail(error.message) }
        if now.videoDone && !pictureReady && frames.count == 0 { pictureReady = true } // past the last frame

        if !started {
            guard pictureReady else { return }
            if !wantsPlay {
                set(.paused)
                return stopTimer()
            }
            let videoReady = now.videoDone || frames.count >= 2
            let audioReady = now.audioReady && (now.audioDone || (output?.ring.secondsQueued ?? 0) >= 0.2)
            if videoReady && audioReady { startPlayback() }
            return
        }
        if checkBuffering(now) { return }
        guard state == .playing, now.videoDone, now.audioDone, clock.time() >= now.videoEnd else { return }
        if let output, output.ring.readable > 0 { return }
        if let end = opened?.info.duration, !hasVideo, clock.time() < end - 0.1, output == nil { return }
        // From a service this can arrive a moment later than the end of the pictures.
        guard let status = pipeline?.status, status.generation == restart.generation, status.hasEnded else { return }
        output?.pause()
        clock.hold(at: max(now.videoEnd, position))
        if let problem = status.problem { return fail(problem) }
        stopTimer()
        set(.ended)
    }

    /// Stops the clock when data runs out and starts it again once enough has arrived. Returns
    /// whether playback is waiting.
    private func checkBuffering(_ now: Progress) -> Bool {
        guard let status = pipeline?.status, status.generation == restart.generation else { return false }
        if state == .buffering {
            let full = status.hasEnded || status.secondsQueued >= 1.5
            guard full, now.videoDone || frames.count >= 2, now.audioDone || (output?.ring.secondsQueued ?? 1) >= 0.2 else { return true }
            resumeClock()
            set(.playing)
            return false
        }
        guard state == .playing, !status.hasEnded else { return false }
        let noSound = output != nil && !now.audioDone && restart.audioStream >= 0 && output!.ring.secondsQueued < 0.04
        let noPicture = !now.videoDone && frames.count == 0 && status.videoPackets == 0 && clock.time() > now.videoEnd
        guard noSound || noPicture, status.secondsQueued < 0.1 else { return false }
        output?.pause()
        clock.pause()
        set(.buffering)
        return true
    }

    private func resumeClock() {
        let position = self.position
        clock.resume()
        do { if output?.ring.isDrained == false { try output?.start() } } catch { dropAudio(resumeAt: position) }
    }

    private func startPlayback() {
        started = true
        if let output, output.ring.readable > 0 {
            clock.start(audio: output.ring, at: restart.target)
            do { try output.start() } catch { dropAudio(resumeAt: restart.target) }
        } else {
            clock.start(at: restart.target, speed: restart.speed)
        }
        set(.playing)
    }

    /// The device refused to start: keep playing the picture on the host clock.
    private func dropAudio(resumeAt media: Double) {
        output?.stop()
        output = nil
        flags.withLock { discardAudio = true; progress.audioDone = true }
        clock.start(at: media, speed: restart.speed)
    }

    /// Every output device disappeared mid-playback.
    private func lostAudioDevice() {
        guard output != nil else { return }
        let running = started && state == .playing, position = self.position
        dropAudio(resumeAt: position)
        if !running { clock.pause() }
    }

    /// For tests.
    func simulateDeviceChange() { queue.sync { output }?.simulateDeviceChange() }

    private func setWantsPlay(_ play: Bool) {
        if play && state == .ended {
            wantsPlay = true
            return begin(at: 0, exact: true)
        }
        guard play != wantsPlay, [.idle, .opening, .playing, .paused, .seeking, .buffering].contains(state) else { return }
        wantsPlay = play
        if opened == nil { return } // still to be opened: it will come up paused or playing accordingly
        guard started else { return startTimer() } // `tick` takes it from here
        if play {
            if needsAudioResync { return begin(at: position, exact: true) }
            resumeClock()
            startTimer()
            set(.playing)
        } else {
            output?.pause()
            clock.pause()
            stopTimer()
            set(.paused)
        }
    }
}

// MARK: - What the pipeline delivers

extension Player: PipelineClient {
    func video(_ frame: VideoFrame, decodeSeconds: Double, generation: Int) -> Bool {
        stats.addDecode(decodeSeconds, hardware: frame.isHardware)
        update(generation) { $0.videoEnd = max($0.videoEnd, frame.pts + frame.duration) }
        guard frames.push(frame, generation: generation, now: { self.clock.time() }) == .pushed else { return false }
        var isFirst = false
        update(generation) { isFirst = !$0.announced; $0.announced = true }
        if isFirst { queue.async { self.firstPicture(generation, pts: frame.pts) } }
        return true
    }

    func videoEnded(generation: Int, error: MediaError?) { update(generation) { $0.videoDone = true; $0.error = error } }

    func needsEarlierStart(generation: Int) { queue.async { self.moveFurtherBack(generation) } }

    func audioRestarted(_ request: Restart, silent: Bool) {
        // `begin` paused the device before asking for this restart, so the ring is ours.
        guard let ring = flags.withLock({ self.ring }) else { return }
        xmc_ring_reset(ring.raw, request.target, request.speed)
        if silent { xmc_ring_finish(ring.raw) }
        update(request.generation) { $0.audioReady = true; $0.audioDone = silent }
    }

    func audio(_ samples: UnsafePointer<Float>, _ count: Int, generation: Int) -> Bool {
        guard let ring = flags.withLock({ self.ring }) else { return true }
        var done = 0
        while done < count {
            // Checked first, so that nothing stale gets in after a restart has emptied the ring.
            let (stop, discard) = flags.withLock { (closed || progress.generation != generation, discardAudio) }
            if stop { return false }
            if discard { return true }
            done += Int(xmc_ring_write(ring.raw, samples + done * ring.channels, Int32(count - done)))
            if done < count { usleep(10_000) } // the ring holds a second, so this never causes an underrun
        }
        return true
    }

    func audioEnded(generation: Int) {
        guard let ring = flags.withLock({ progress.generation == generation ? self.ring : nil }) else { return }
        xmc_ring_finish(ring.raw)
        update(generation) { $0.audioDone = true }
    }

    func subtitlesChanged() { onDisplayNeeded?() }
}
