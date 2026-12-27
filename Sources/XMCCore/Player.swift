import CAudioRing
import CFFmpeg
import Foundation
import QuartzCore

/// Plays one file. Create a new player for each file, and call `close()` when done with it:
/// the worker threads keep the player alive until then.
///
/// Threads: demux -> video decode -> FrameQueue (pulled by the renderer)
///               -> audio decode -> AudioRing (pulled by the audio device, drives the clock)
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
    public let subtitles = SubtitleStore()
    /// Called on the main thread.
    public var onStateChange: ((State) -> Void)?
    /// Called on the main thread once the file is open.
    public var onOpen: ((MediaInfo) -> Void)?
    /// Called on the main thread when subtitle tracks appear or the selection changes.
    public var onSubtitlesChange: (() -> Void)?
    /// Called on any thread when a paused picture changes and should be drawn.
    public var onDisplayNeeded: (() -> Void)?

    private let queue = DispatchQueue(label: "xmc.player") // owns everything below unless noted
    private let packets: PacketBuffer
    private let interrupt = Interrupt()
    private let options: Options
    private var hardware: Bool { options.hardwareDecoding }
    private var volume: Float
    private var state = State.idle
    private var file: MediaFile?
    private var earlierSubtitles: EarlierSubtitles?
    private var output: AudioOutput?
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
        var error: MediaError?
    }
    private var progress = Progress()
    private var closed = false
    private var discardAudio = false
    private let workers = DispatchGroup()

    public convenience init(url: URL, options: Options = Options()) { self.init(url: url, options: options, limits: .init()) }

    init(url: URL, options: Options, limits: PacketBuffer.Limits) {
        self.url = url
        packets = PacketBuffer(limits: limits)
        self.options = options
        volume = options.volume
    }

    // MARK: Control

    public func open() {
        queue.async { [weak self] in
            guard let self, self.state == .idle else { return }
            self.set(.opening)
            // A server can take its time, and everyone else needs the queue meanwhile.
            self.workers.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                let result = Result { try MediaFile(url: self.url, interrupt: self.interrupt) }
                self.workers.leave()
                self.queue.async {
                    guard !self.flags.withLock({ self.closed }) else { return }
                    do { try self.openFile(result.get()) } catch { self.fail(error.localizedDescription) }
                }
            }
        }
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
        subtitlesChanged()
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

    private func subtitlesChanged() {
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
        interrupt.set()
        flags.withLock { closed = true }
        queue.sync {
            stopTimer()
            earlierSubtitles?.cancel()
            earlierSubtitles = nil
            packets.abort()
            frames.abort()
            output?.stop()
            workers.wait()
            output = nil
            file = nil
            if state != .ended { state = .idle }
        }
    }

    // MARK: Inspection

    public var currentState: State { queue.sync { state } }
    /// Whether playback continues once buffering or seeking is over.
    public var intendsToPlay: Bool { queue.sync { wantsPlay && state != .ended } }
    public var info: MediaInfo? { queue.sync { file?.info } }
    public var speed: Double { queue.sync { restart.speed } }
    public var audioTrack: Int32? { queue.sync { restart.audioStream >= 0 ? restart.audioStream : nil } }
    /// Where playback is, or where a seek in progress is heading.
    public var currentTime: Double { queue.sync { queuedSeek?.target ?? position } }
    public var underrunFrames: Int { queue.sync { output.map { Int(xmc_ring_underrun_frames($0.ring.raw)) } ?? 0 } }
    public var queues: Queues {
        queue.sync {
            Queues(videoPackets: packets.count(.video), audioPackets: packets.count(.audio), frames: frames.count,
                   audioSeconds: output?.ring.secondsQueued ?? 0, bytes: packets.bytesQueued)
        }
    }

    private var isLoaded: Bool { file != nil && [.playing, .paused, .seeking, .ended, .opening, .buffering].contains(state) }

    private var position: Double {
        let time = clock.time()
        guard time.isFinite else { return restart.target }
        let duration = file?.growing.isSet == true ? 0 : file?.info.duration ?? 0
        return max(0, duration > 0 ? min(time, duration) : time)
    }

    // MARK: Opening

    private func openFile(_ file: MediaFile) throws {
        var video: VideoDecoder?
        var problem: Error?
        if let stream = file.videoStream, let info = file.info.video {
            do {
                video = try VideoDecoder(stream: stream, startTime: file.startTime, info: info, hardware: hardware)
            } catch { problem = error }
        }
        let audioStream = preferredAudio(in: file)
        if let stream = audioStream {
            if let device = AudioOutput.deviceFormat() {
                do {
                    // Opened here only to find out whether it works; the audio thread opens its own.
                    _ = try AudioDecoder(stream: stream, startTime: file.startTime, outputRate: device.rate, channels: device.channels)
                    let clock = self.clock
                    output = AudioOutput(sampleRate: device.rate, channels: device.channels, volume: volume,
                                         onLatency: { clock.setLatency($0) },
                                         onFailure: { [weak self] in self?.queue.async { self?.lostAudioDevice() } })
                } catch { problem = problem ?? error }
            } else {
                problem = problem ?? MediaError("No audio output device")
            }
        }
        // One working stream is enough to play; none is a failure.
        guard video != nil || output != nil else { throw problem ?? MediaError("Nothing to play") }
        self.file = file
        hasVideo = video != nil
        if output != nil, let stream = audioStream { restart.audioStream = stream.pointee.index }

        subtitles.load(file.context, startTime: file.startTime)
        if options.findsSubtitleFiles && hasVideo && url.isFileURL {
            for found in SubtitleFiles.matching(url) { _ = try? subtitles.load(file: found.url, language: found.language) }
        }
        selectSubtitle(preferredSubtitle())

        let info = file.info
        DispatchQueue.main.async { [weak self] in self?.onOpen?(info) }

        let start = options.startTime > 0 && options.startTime < info.duration ? options.startTime : 0
        begin(at: start, exact: true, moveDemuxer: start > 0)
        let packets = self.packets
        spawn("xmc.demux") { file.readAll(into: packets) }
        if let video {
            spawn("xmc.video") { self.runVideo(video) }
        } else if file.videoStream != nil {
            spawn("xmc.drain") { Self.discard(.video, from: packets) }
        }
        // Not over the network, where it would compete with playback, nor for recordings, whose
        // times may have been repaired on the way here.
        if !file.subtitleStreams.isEmpty, url.isFileURL, file.context.pointee.iformat.pointee.flags & AVFMT_TS_DISCONT == 0 {
            earlierSubtitles = EarlierSubtitles(url: url)
            readEarlierSubtitles(before: start)
        }
        if !file.subtitleStreams.isEmpty { spawn("xmc.subtitles") { self.runSubtitles() } }
        if let output { spawn("xmc.audio") { self.runAudio(file: file, ring: output.ring) } }
    }

    /// "fr", "fra" and "fr-CA" are the same language.
    private func code(_ language: String?) -> String? {
        language.flatMap { Locale.Language(identifier: $0).languageCode }.map { $0.identifier(.alpha3) ?? $0.identifier }
    }

    private func preferredAudio(in file: MediaFile) -> UnsafeMutablePointer<AVStream>? {
        let tracks = file.info.tracks(.audio)
        for wanted in options.audioLanguages {
            if let current = file.audioStream, code(tracks.first { $0.id == current.pointee.index }?.language) == code(wanted) { return current }
            if let track = tracks.first(where: { code($0.language) == code(wanted) }) { return file.stream(track.id) }
        }
        return file.audioStream
    }

    private func preferredSubtitle() -> Int32? {
        let tracks = subtitles.tracks
        for wanted in options.subtitleLanguages {
            let matches = tracks.filter { code($0.language) == code(wanted) }
            if let track = matches.first(where: { !$0.isForced }) ?? matches.first { return track.id }
        }
        // Someone put a file next to the video on purpose.
        return (tracks.first { $0.file != nil } ?? tracks.first(where: \.isForced) ?? tracks.first(where: \.isDefault))?.id
    }

    private func runSubtitles() {
        var generation = -1, drained = false
        while true {
            switch packets.pop(.subtitle, generation: generation, drained: drained) {
            case .packet(let packet): if subtitles.handle(packet) { onDisplayNeeded?() }
            case .restart(let request): generation = request.generation; drained = false
            case .end: drained = true
            case .aborted: return
            case .starving: break // audio only
            }
        }
    }

    /// Throw away packets of a stream that cannot be decoded, so they do not pile up.
    private static func discard(_ kind: MediaKind, from packets: PacketBuffer) {
        var generation = -1, drained = false
        while true {
            switch packets.pop(kind, generation: generation, drained: drained) {
            case .packet(let packet): PacketBuffer.release(packet)
            case .restart(let request): generation = request.generation; drained = false
            case .end: drained = true
            case .aborted: return
            case .starving: usleep(10_000)
            }
        }
    }

    // MARK: Restarting

    private func requestSeek(_ time: Double, exact: Bool) {
        guard isLoaded else { return }
        let duration = file?.info.duration ?? 0
        let target = max(0, duration > 0 ? min(time, duration) : time)
        // While dragging, let the picture of the last seek arrive before starting the next one;
        // otherwise a fast drag would show nothing at all.
        if !exact, !pictureReady, CACurrentMediaTime() - restartedAt < 0.5 {
            queuedSeek = (target, exact)
            return
        }
        begin(at: target, exact: exact)
    }

    /// Restart every thread at `target` with the current speed and tracks.
    private func begin(at target: Double, exact: Bool, moveDemuxer: Bool = true, container: Double? = nil,
                       attempt: Int = 0, keepSteps: Bool = false) {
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
                                audioDone: !withAudio, videoEnd: 0, error: nil)
        }
        clock.hold(at: target)
        frames.reset(generation: generation)
        packets.restart(restart)
        if state != .opening { set(.seeking) }
        startTimer()
        if moveDemuxer, exact { readEarlierSubtitles(before: target) }
    }

    private func readEarlierSubtitles(before target: Double) {
        guard target > 0 else { return }
        earlierSubtitles?.read(before: target) { [weak self] packet in
            guard let self else { return PacketBuffer.release(packet) }
            if subtitles.handle(packet) { onDisplayNeeded?() }
        }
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
        guard isLoaded, hasVideo else { return }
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

    // MARK: Workers

    private func spawn(_ name: String, _ body: @escaping () -> Void) {
        workers.enter()
        let group = workers
        let thread = Thread { body(); group.leave() }
        thread.name = name
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    private func update(_ generation: Int, _ change: (inout Progress) -> Void) {
        flags.withLock { if progress.generation == generation { change(&progress) } }
    }

    private func runVideo(_ decoder: VideoDecoder) {
        var restart = Restart(generation: -1)
        var drained = false
        var produced = false
        var spent = 0.0, mark = 0.0
        /// Exact restarts: the latest frame at or before the target, held until a later one proves it is the one to show.
        var held: VideoFrame?
        var searching = true, announced = false

        func deliver(_ frame: VideoFrame) -> Bool {
            stats.addDecode(spent + CACurrentMediaTime() - mark, hardware: frame.isHardware)
            spent = 0
            update(restart.generation) { $0.videoEnd = max($0.videoEnd, frame.pts + frame.duration) }
            let result = frames.push(frame, generation: restart.generation) { self.clock.time() }
            mark = CACurrentMediaTime() // waiting for queue space is not decoding
            guard result == .pushed else { return false }
            if !announced {
                announced = true
                let generation = restart.generation
                queue.async { self.firstPicture(generation, pts: frame.pts) }
            }
            return true
        }

        func accept(_ frame: VideoFrame) -> Bool {
            produced = true
            guard searching else { return deliver(frame) }
            if restart.exact && frame.pts <= restart.target + 0.0001 {
                held = frame
                return true
            }
            if held == nil, frame.pts > restart.target + 0.0001, let container = restart.container, container > 0, restart.attempt < 5 {
                let generation = restart.generation
                queue.async { self.moveFurtherBack(generation) }
                return false
            }
            searching = false
            if let first = held { held = nil; if !deliver(first) { return false } }
            return deliver(frame)
        }

        var skipping = false // everything until the next restart is unwanted
        while true {
            switch packets.pop(.video, generation: restart.generation, drained: drained) {
            case .aborted: return
            case .starving: break // audio only
            case .restart(let request):
                restart = request
                decoder.flush()
                drained = false
                held = nil
                searching = true
                announced = false
                skipping = false
                spent = 0
            case .packet(let packet):
                if !skipping {
                    mark = CACurrentMediaTime()
                    skipping = !decoder.decodeFrames(packet, output: accept)
                    spent += CACurrentMediaTime() - mark
                }
                PacketBuffer.release(packet)
            case .end:
                drained = true
                if !skipping {
                    mark = CACurrentMediaTime()
                    if decoder.decodeFrames(nil, output: accept), let last = held { held = nil; _ = deliver(last) }
                }
                let error = decoder.unsupported.map { MediaError("Unsupported pixel format \($0)") }
                    ?? (produced ? nil : MediaError("No video frames could be decoded"))
                update(restart.generation) { $0.videoDone = true; $0.error = error }
            }
        }
    }

    private func runAudio(file: MediaFile, ring: AudioRing) {
        var restart = Restart(generation: -1)
        var drained = false, skipping = false
        var decoder: AudioDecoder?
        var tempo: Tempo?

        func write(_ samples: UnsafePointer<Float>, _ count: Int) -> Bool {
            var done = 0
            while done < count {
                done += Int(xmc_ring_write(ring.raw, samples + done * ring.channels, Int32(count - done)))
                if done < count {
                    let (stop, discard) = flags.withLock { (closed || progress.generation != restart.generation, discardAudio) }
                    if stop { return false }
                    if discard { return true }
                    usleep(10_000) // the ring holds a second, so this never causes an underrun
                }
            }
            return true
        }
        func accept(_ samples: UnsafePointer<Float>, _ count: Int) -> Bool {
            tempo.map { $0.process(samples, count, output: write) } ?? write(samples, count)
        }

        while true {
            switch packets.pop(.audio, generation: restart.generation, drained: drained) {
            case .aborted: return
            case .starving:
                // Keeps the clock running through a hole; `write` waits while the ring is full.
                if skipping || decoder == nil { usleep(10_000) } else if let decoder { skipping = !decoder.fillSilence(0.1, output: accept) }
            case .restart(let request):
                let switched = decoder == nil || request.audioStream != restart.audioStream
                restart = request
                drained = false
                skipping = false
                if switched {
                    decoder = file.stream(request.audioStream).flatMap {
                        try? AudioDecoder(stream: $0, startTime: file.startTime, outputRate: Int(ring.sampleRate),
                                          channels: ring.channels)
                    }
                }
                decoder?.restart(at: request.target)
                tempo = Tempo(rate: Int(ring.sampleRate), channels: ring.channels, speed: request.speed)
                // `begin` paused the device before asking for this restart, so the ring is ours.
                xmc_ring_reset(ring.raw, request.target, request.speed)
                if decoder == nil { xmc_ring_finish(ring.raw) }
                let silent = decoder == nil
                update(request.generation) { $0.audioReady = true; $0.audioDone = silent }
            case .packet(let packet):
                if !skipping, let decoder { skipping = !decoder.decodeSamples(packet, output: accept) }
                PacketBuffer.release(packet)
            case .end:
                drained = true
                if !skipping, let decoder, decoder.decodeSamples(nil, output: accept) {
                    _ = tempo?.process(nil, 0, output: write)
                }
                xmc_ring_finish(ring.raw)
                update(restart.generation) { $0.audioDone = true }
            }
        }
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
        if let end = file?.info.duration, !hasVideo, clock.time() < end - 0.1, output == nil { return }
        output?.pause()
        clock.hold(at: max(now.videoEnd, position))
        stopTimer()
        set(.ended)
    }

    /// Stops the clock when data runs out and starts it again once enough has arrived. Returns
    /// whether playback is waiting.
    private func checkBuffering(_ now: Progress) -> Bool {
        if state == .buffering {
            let full = packets.hasEnded || packets.secondsQueued >= 1.5
            guard full, now.videoDone || frames.count >= 2, now.audioDone || (output?.ring.secondsQueued ?? 1) >= 0.2 else { return true }
            resumeClock()
            set(.playing)
            return false
        }
        guard state == .playing, !packets.hasEnded else { return false }
        let noSound = output != nil && !now.audioDone && restart.audioStream >= 0 && output!.ring.secondsQueued < 0.04
        let noPicture = !now.videoDone && frames.count == 0 && packets.count(.video) == 0 && clock.time() > now.videoEnd
        guard noSound || noPicture, packets.secondsQueued < 0.1 else { return false }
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
        if file == nil { return } // still to be opened: it will come up paused or playing accordingly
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
