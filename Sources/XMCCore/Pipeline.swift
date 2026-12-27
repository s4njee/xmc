import CFFmpeg
import Foundation
import QuartzCore

/// What a pipeline needs to know to open a file.
struct PipelineOptions: Codable, Equatable {
    var hardware = true
    /// ISO codes, most wanted first.
    var audioLanguages: [String] = []
    /// What the sound device takes; no channels when there is none.
    var outputRate = 0
    var channels = 0
}

struct PipelineOpened {
    let info: MediaInfo
    /// There is a video stream that can be decoded.
    let hasVideo: Bool
    /// The stream chosen for sound, or -1.
    let audioStream: Int32
}

struct PipelineStatus: Codable, Equatable {
    var generation = -1
    /// Everything up to the end of the file has been read.
    var hasEnded = false
    /// It ended for this reason, and not because it is over.
    var problem: String?
    /// How much is read but not decoded: the least of the active tracks.
    var secondsQueued = 0.0
    var videoPackets = 0, audioPackets = 0, bytes = 0
    /// The file is still being written, so its duration means nothing.
    var isGrowing = false
}

/// Everything that touches the bytes of a file: reading, decoding and subtitles. It runs in the
/// app or in a sandboxed service, and the player cannot tell the difference.
protocol MediaPipeline: AnyObject {
    /// Blocks. `cancel` makes it give up.
    func open(_ options: PipelineOptions) throws -> PipelineOpened
    /// Start over from another position. The first call starts everything.
    func restart(_ request: Restart)
    var status: PipelineStatus { get }
    func cancel()
    /// Returns when nothing will call the client any more, which must not block by then.
    func close()
}

/// Where the results go. Called on the pipeline's threads. The calls that hand over pictures and
/// sound block while there is no room, and return false when a restart has made them obsolete.
protocol PipelineClient: AnyObject {
    func video(_ frame: VideoFrame, decodeSeconds: Double, generation: Int) -> Bool
    func videoEnded(generation: Int, error: MediaError?)
    /// The first picture found is later than the one that was asked for.
    func needsEarlierStart(generation: Int)
    /// `silent`: no sound will follow.
    func audioRestarted(_ request: Restart, silent: Bool)
    func audio(_ samples: UnsafePointer<Float>, _ count: Int, generation: Int) -> Bool
    func audioEnded(generation: Int)
    /// The picture on screen may need another subtitle.
    func subtitlesChanged()
}

/// "fr", "fra" and "fr-CA" are the same language.
func languageCode(_ language: String?) -> String? {
    language.flatMap { Locale.Language(identifier: $0).languageCode }.map { $0.identifier(.alpha3) ?? $0.identifier }
}

/// The pipeline itself.
///
/// Threads: demux -> video decode -> client
///               -> audio decode -> client
///               -> subtitles
final class LocalPipeline: MediaPipeline, @unchecked Sendable {
    private let source: MediaSource
    private let subtitles: SubtitleStore
    private let client: PipelineClient
    private let packets: PacketBuffer
    private let interrupt = Interrupt()
    private let workers = DispatchGroup()
    private var options = PipelineOptions()
    var channels: Int { options.channels }
    private var file: MediaFile?
    private var decoder: VideoDecoder?
    private var hasAudio = false
    private var earlier: EarlierSubtitles?
    private var isRunning = false

    /// Keeps `client` alive, which has to let go of the pipeline after closing it.
    init(source: MediaSource, subtitles: SubtitleStore, client: PipelineClient, limits: PacketBuffer.Limits = .init()) {
        self.source = source
        self.subtitles = subtitles
        self.client = client
        packets = PacketBuffer(limits: limits)
    }

    func open(_ options: PipelineOptions) throws -> PipelineOpened {
        self.options = options
        let file = try MediaFile(source, interrupt: interrupt)
        var problem: Error?
        if file.videoStream != nil, let stream = file.videoStream, let info = file.info.video {
            do {
                decoder = try VideoDecoder(stream: stream, startTime: file.startTime, info: info, hardware: options.hardware)
            } catch { problem = error }
        }
        var audio: Int32 = -1
        if let stream = preferredAudio(in: file) {
            if options.channels > 0 {
                do {
                    // Opened here only to find out whether it works; the audio thread opens its own.
                    _ = try AudioDecoder(stream: stream, startTime: file.startTime, outputRate: options.outputRate, channels: options.channels)
                    audio = stream.pointee.index
                } catch { problem = problem ?? error }
            } else {
                problem = problem ?? MediaError("No audio output device")
            }
        }
        // One working stream is enough to play; none is a failure.
        guard decoder != nil || audio >= 0 else { throw problem ?? MediaError("Nothing to play") }
        self.file = file
        hasAudio = audio >= 0
        subtitles.load(file.context, startTime: file.startTime)
        // Not over the network, where it would compete with playback, nor for recordings, whose
        // times may have been repaired on the way here.
        if !file.subtitleStreams.isEmpty, source.isLocal, file.context.pointee.iformat.pointee.flags & AVFMT_TS_DISCONT == 0 {
            earlier = EarlierSubtitles(source)
        }
        return PipelineOpened(info: file.info, hasVideo: decoder != nil, audioStream: audio)
    }

    private func preferredAudio(in file: MediaFile) -> UnsafeMutablePointer<AVStream>? {
        let tracks = file.info.tracks(.audio)
        for wanted in options.audioLanguages {
            if let current = file.audioStream, languageCode(tracks.first { $0.id == current.pointee.index }?.language) == languageCode(wanted) { return current }
            if let track = tracks.first(where: { languageCode($0.language) == languageCode(wanted) }) { return file.stream(track.id) }
        }
        return file.audioStream
    }

    func restart(_ request: Restart) {
        packets.restart(request)
        if request.container != nil, request.exact, request.target > 0 {
            earlier?.read(before: request.target) { [weak self] packet in
                guard let self else { return PacketBuffer.release(packet) }
                if subtitles.handle(packet) { client.subtitlesChanged() }
            }
        }
        guard !isRunning, let file else { return }
        isRunning = true
        let packets = self.packets
        spawn("xmc.demux") { file.readAll(into: packets) }
        if let decoder {
            spawn("xmc.video") { self.runVideo(decoder) }
        } else if file.videoStream != nil {
            spawn("xmc.drain") { Self.discard(.video, from: packets) }
        }
        if !file.subtitleStreams.isEmpty { spawn("xmc.subtitles") { self.runSubtitles() } }
        if hasAudio { spawn("xmc.audio") { self.runAudio(file) } }
    }

    var status: PipelineStatus {
        var status = packets.status
        status.isGrowing = file?.growing.isSet == true
        return status
    }

    func cancel() { interrupt.set() }

    func close() {
        interrupt.set()
        earlier?.cancel()
        packets.abort()
        workers.wait()
        earlier = nil
        decoder = nil
        file = nil
    }

    // MARK: Threads

    private func spawn(_ name: String, _ body: @escaping () -> Void) {
        workers.enter()
        let group = workers
        let thread = Thread { body(); group.leave() }
        thread.name = name
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    private func runSubtitles() {
        var generation = -1, drained = false
        while true {
            switch packets.pop(.subtitle, generation: generation, drained: drained) {
            case .packet(let packet): if subtitles.handle(packet) { client.subtitlesChanged() }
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

    private func runVideo(_ decoder: VideoDecoder) {
        var restart = Restart(generation: -1)
        var drained = false
        var produced = false
        var spent = 0.0, mark = 0.0
        /// Exact restarts: the latest frame at or before the target, held until a later one proves it is the one to show.
        var held: VideoFrame?
        var searching = true

        func deliver(_ frame: VideoFrame) -> Bool {
            let seconds = spent + CACurrentMediaTime() - mark
            spent = 0
            let wanted = client.video(frame, decodeSeconds: seconds, generation: restart.generation)
            mark = CACurrentMediaTime() // waiting for queue space is not decoding
            return wanted
        }

        func accept(_ frame: VideoFrame) -> Bool {
            produced = true
            guard searching else { return deliver(frame) }
            if restart.exact && frame.pts <= restart.target + 0.0001 {
                held = frame
                return true
            }
            if held == nil, frame.pts > restart.target + 0.0001, let container = restart.container, container > 0, restart.attempt < 5 {
                client.needsEarlierStart(generation: restart.generation)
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
                client.videoEnded(generation: restart.generation, error: error)
            }
        }
    }

    private func runAudio(_ file: MediaFile) {
        var restart = Restart(generation: -1)
        var drained = false, skipping = false
        var decoder: AudioDecoder?
        var tempo: Tempo?

        func write(_ samples: UnsafePointer<Float>, _ count: Int) -> Bool { client.audio(samples, count, generation: restart.generation) }
        func accept(_ samples: UnsafePointer<Float>, _ count: Int) -> Bool {
            tempo.map { $0.process(samples, count, output: write) } ?? write(samples, count)
        }

        while true {
            switch packets.pop(.audio, generation: restart.generation, drained: drained) {
            case .aborted: return
            case .starving:
                // Keeps the clock running through a hole; `write` waits while there is no room.
                if skipping || decoder == nil { usleep(10_000) } else if let decoder { skipping = !decoder.fillSilence(0.1, output: accept) }
            case .restart(let request):
                let switched = decoder == nil || request.audioStream != restart.audioStream
                restart = request
                drained = false
                skipping = false
                if switched {
                    decoder = file.stream(request.audioStream).flatMap {
                        try? AudioDecoder(stream: $0, startTime: file.startTime, outputRate: options.outputRate, channels: options.channels)
                    }
                }
                decoder?.restart(at: request.target)
                tempo = Tempo(rate: options.outputRate, channels: options.channels, speed: request.speed)
                client.audioRestarted(request, silent: decoder == nil)
            case .packet(let packet):
                if !skipping, let decoder { skipping = !decoder.decodeSamples(packet, output: accept) }
                PacketBuffer.release(packet)
            case .end:
                drained = true
                if !skipping, let decoder, decoder.decodeSamples(nil, output: accept) {
                    _ = tempo?.process(nil, 0, output: write)
                }
                client.audioEnded(generation: restart.generation)
            }
        }
    }
}
