import CFFmpeg
import Foundation

public struct MediaError: LocalizedError, Equatable {
    public let message: String
    public var errorDescription: String? { message }

    init(_ message: String) { self.message = message }
    init(_ action: String, code: Int32) {
        var text = [CChar](repeating: 0, count: 256)
        av_strerror(code, &text, text.count)
        message = "\(action): \(String(cString: text))"
    }
}

public struct MediaInfo: Sendable, Codable {
    public struct Video: Sendable, Codable {
        public let codec: String
        public let width: Int
        public let height: Int
        public let pixelAspect: Double
        public let frameRate: Double
        public let rotation: Int
        public let isMirrored: Bool
        /// Size as displayed, with square pixels and after rotation.
        public var displaySize: (width: Double, height: Double) {
            let w = Double(width) * pixelAspect, h = Double(height)
            return rotation == 90 || rotation == 270 ? (h, w) : (w, h)
        }
    }
    public struct Audio: Sendable, Codable {
        public let codec: String
        public let sampleRate: Int
        public let channels: Int
    }
    /// One selectable stream.
    public struct Track: Sendable, Equatable, Identifiable, Codable {
        public enum Kind: Int, Sendable, Codable { case video, audio, subtitle }
        public let id: Int32
        public let kind: Kind
        public let codec: String
        public let language: String?
        public let title: String?
        public let channels: Int
        public let isDefault: Bool
        public let isForced: Bool
    }

    public struct Chapter: Sendable, Equatable, Codable {
        public let start: Double
        public let title: String
    }

    public let duration: Double
    public let chapters: [Chapter]
    public let title: String?
    public let video: Video?
    public let audio: Audio?
    public let tracks: [Track]

    public func tracks(_ kind: Track.Kind) -> [Track] { tracks.filter { $0.kind == kind } }
}

/// Lets a blocked network read be given up from another thread.
final class Interrupt: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    var isSet: Bool { lock.withLock { flag } }
    func set() { lock.withLock { flag = true } }
}

/// Where a file comes from. A sandboxed process cannot open paths; it gets handles instead.
struct MediaSource {
    let url: URL
    /// Opened by someone else, for reading only. Each opening needs its own, because copies of a
    /// handle share their position.
    var handles: (() -> FileHandle?)?
    /// Not on a server.
    var isLocal: Bool { url.isFileURL }
}

/// An open container: reads packets for the chosen video and audio streams.
final class MediaFile: @unchecked Sendable {
    /// Seconds between attempts to reach a server that has gone. FFmpeg gives up after about six times that.
    static var longestRetryDelay = 8
    private(set) var context: UnsafeMutablePointer<AVFormatContext>
    let info: MediaInfo
    let videoStream: UnsafeMutablePointer<AVStream>?
    let audioStream: UnsafeMutablePointer<AVStream>?
    /// All of them are read all the time, so that switching is instant.
    private(set) lazy var subtitleStreams = Set(info.tracks(.subtitle).map(\.id))
    /// Subtracted from every timestamp so that playback starts at zero.
    let startTime: Double
    /// Set when reading stopped because of an error instead of a clean end of file.

    private let openedSize: UInt64
    private let interrupt: Interrupt
    private let url: URL
    private let handle: FileHandle?
    private var input: UnsafeMutablePointer<AVIOContext>?

    convenience init(url: URL, interrupt: Interrupt = Interrupt()) throws { try self.init(MediaSource(url: url), interrupt: interrupt) }

    init(_ source: MediaSource, interrupt: Interrupt = Interrupt()) throws {
        let url = source.url
        self.url = url
        self.interrupt = interrupt
        var ctx: UnsafeMutablePointer<AVFormatContext>? = avformat_alloc_context()
        ctx?.pointee.interrupt_callback = AVIOInterruptCB(
            callback: { Unmanaged<Interrupt>.fromOpaque($0!).takeUnretainedValue().isSet ? 1 : 0 },
            opaque: Unmanaged.passUnretained(interrupt).toOpaque()) // outlived by `interrupt` above
        var options: OpaquePointer?
        defer { av_dict_free(&options) }
        if !url.isFileURL {
            for (key, value) in ["reconnect": "1", "reconnect_on_network_error": "1", "reconnect_streamed": "1",
                                 "reconnect_delay_max": String(Self.longestRetryDelay), "rw_timeout": "15000000", "user_agent": "xmc",
                                 "protocol_whitelist": "http,https,tcp,tls,crypto,data,httpproxy"] {
                av_dict_set(&options, key, value, 0)
            }
        }
        if let handles = source.handles {
            guard let handle = handles() else { throw MediaError("Could not open \(url.lastPathComponent)") }
            self.handle = handle
            var settings: OpaquePointer?
            defer { av_dict_free(&settings) }
            av_dict_set(&settings, "fd", String(handle.fileDescriptor), 0)
            let ret = avio_open2(&input, "fd:", AVIO_FLAG_READ, nil, &settings)
            guard ret >= 0 else {
                avformat_free_context(ctx)
                throw MediaError("Could not open \(url.lastPathComponent)", code: ret)
            }
            ctx?.pointee.pb = input // the name is then only a hint about the format
        } else {
            handle = nil
        }
        // The explicit protocol keeps names containing ":" from being parsed as URLs.
        let ret = avformat_open_input(&ctx, url.isFileURL ? "file:" + url.path : url.absoluteString, nil, &options)
        guard ret >= 0, let opened = ctx else {
            avio_closep(&input)
            throw MediaError("Could not open \(url.lastPathComponent)", code: ret)
        }
        // With the index at the end, playing means going back, and FFmpeg would read rubbish instead.
        if let pb = opened.pointee.pb, pb.pointee.seekable == 0 {
            let here = avio_seek(pb, 0, SEEK_CUR)
            let isBehind = (0..<Int(opened.pointee.nb_streams)).contains { index in
                guard let first = avformat_index_get_entry(opened.pointee.streams[index], 0) else { return false }
                return first.pointee.pos + 1_000_000 < here
            }
            if isBehind {
                avformat_close_input(&ctx)
                avio_closep(&input)
                throw MediaError("This file needs a server that allows jumping within it, and this one does not")
            }
        }
        let probed = avformat_find_stream_info(opened, nil)
        guard probed >= 0 else {
            avformat_close_input(&ctx)
            avio_closep(&input)
            throw MediaError("Could not read \(url.lastPathComponent)", code: probed)
        }

        func best(_ type: AVMediaType, related: Int32 = -1) -> UnsafeMutablePointer<AVStream>? {
            let index = av_find_best_stream(opened, type, -1, related, nil, 0)
            guard index >= 0, let stream = opened.pointee.streams[Int(index)] else { return nil }
            // Cover art is a single picture, not a video stream.
            return stream.pointee.disposition & AV_DISPOSITION_ATTACHED_PIC != 0 ? nil : stream
        }
        let video = best(AVMEDIA_TYPE_VIDEO)
        let audio = best(AVMEDIA_TYPE_AUDIO, related: video?.pointee.index ?? -1)
        guard video != nil || audio != nil else {
            avformat_close_input(&ctx)
            avio_closep(&input)
            throw MediaError("\(url.lastPathComponent) has no playable video or audio")
        }

        func codecName(_ stream: UnsafeMutablePointer<AVStream>) -> String {
            String(cString: avcodec_get_name(stream.pointee.codecpar.pointee.codec_id))
        }
        openedSize = Self.attributes(url, handle)?.size ?? 0
        let start = opened.pointee.start_time
        var duration = opened.pointee.duration
        // Recordings whose clock jumps look hours long. No real video needs under 8 kbit/s.
        if video != nil, duration != XMC_NOPTS, opened.pointee.iformat.pointee.flags & AVFMT_TS_DISCONT != 0, openedSize > 0,
           Double(openedSize) * 8 / (Double(duration) / Double(AV_TIME_BASE)) < 8000 { duration = XMC_NOPTS }
        context = opened
        videoStream = video
        audioStream = audio
        startTime = start == XMC_NOPTS ? 0 : Double(start) / Double(AV_TIME_BASE)
        info = MediaInfo(
            duration: duration == XMC_NOPTS ? 0 : Double(duration) / Double(AV_TIME_BASE),
            chapters: (0..<Int(opened.pointee.nb_chapters)).compactMap { i in
                guard let c = opened.pointee.chapters[i] else { return nil }
                let name = av_dict_get(c.pointee.metadata, "title", nil, 0).flatMap { $0.pointee.value }.map { String(cString: $0) }
                let at = Double(c.pointee.start) * av_q2d(c.pointee.time_base) - (start == XMC_NOPTS ? 0 : Double(start) / Double(AV_TIME_BASE))
                return .init(start: max(0, at), title: name ?? "Chapter \(i + 1)")
            },
            title: av_dict_get(opened.pointee.metadata, "title", nil, 0).flatMap { $0.pointee.value }.map { String(cString: $0) }
                .flatMap { $0.isEmpty ? nil : $0 },
            video: video.map { s in
                let par = s.pointee.codecpar.pointee
                let sar = av_guess_sample_aspect_ratio(opened, s, nil)
                let rate = av_guess_frame_rate(opened, s, nil)
                var mirrored: Int32 = 0
                let rotation = Int(xmc_stream_rotation(s, &mirrored))
                return .init(codec: codecName(s), width: Int(par.width), height: Int(par.height),
                             pixelAspect: sar.num > 0 && sar.den > 0 ? av_q2d(sar) : 1,
                             frameRate: rate.den > 0 ? av_q2d(rate) : 0,
                             rotation: rotation, isMirrored: mirrored != 0)
            },
            audio: audio.map { s in
                let par = s.pointee.codecpar.pointee
                return .init(codec: codecName(s), sampleRate: Int(par.sample_rate),
                             channels: Int(par.ch_layout.nb_channels))
            },
            tracks: (0..<Int(opened.pointee.nb_streams)).compactMap { i in
                guard let s = opened.pointee.streams[i], s.pointee.disposition & AV_DISPOSITION_ATTACHED_PIC == 0 else { return nil }
                let kind: MediaInfo.Track.Kind
                switch s.pointee.codecpar.pointee.codec_type {
                case AVMEDIA_TYPE_VIDEO: kind = .video
                case AVMEDIA_TYPE_AUDIO: kind = .audio
                case AVMEDIA_TYPE_SUBTITLE: kind = .subtitle
                default: return nil
                }
                func tag(_ name: String) -> String? {
                    av_dict_get(s.pointee.metadata, name, nil, 0).flatMap { $0.pointee.value }.map { String(cString: $0) }
                        .flatMap { $0.isEmpty ? nil : $0 }
                }
                return .init(id: Int32(i), kind: kind, codec: codecName(s), language: tag("language"), title: tag("title"),
                             channels: Int(s.pointee.codecpar.pointee.ch_layout.nb_channels),
                             isDefault: s.pointee.disposition & AV_DISPOSITION_DEFAULT != 0,
                             isForced: s.pointee.disposition & AV_DISPOSITION_FORCED != 0)
            })
    }

    deinit {
        var ctx: UnsafeMutablePointer<AVFormatContext>? = context
        avformat_close_input(&ctx)
        avio_closep(&input) // FFmpeg leaves an input that it did not open itself
    }

    func stream(_ index: Int32) -> UnsafeMutablePointer<AVStream>? {
        index >= 0 && index < Int32(context.pointee.nb_streams) ? context.pointee.streams[Int(index)] : nil
    }

    /// Demux loop: runs until the buffer is aborted, sleeping at the end of the file.
    /// Why a stream ends here, if not because it is over. Many formats report a lost connection
    /// as the end of the file.
    private func networkProblem(_ code: Int32, _ hasRead: Bool) -> String? {
        let connection = context.pointee.pb?.pointee.error ?? 0
        if let error = [code, connection].first(where: { $0 < 0 && $0 != XMC_EOF && $0 != XMC_EAGAIN }) {
            return MediaError("The connection was lost", code: error).message
        }
        return hasRead ? nil : "The server sent no sound or pictures"
    }

    func readAll(into buffer: PacketBuffer) {
        var restart = Restart(generation: -1)
        var failures = 0
        var timestamps = TimestampRepair(context)
        var size = openedSize, quietSince = Date(), hasRead = false
        while true {
            switch buffer.next(after: restart.generation) {
            case .aborted: return
            case .restart(let request):
                restart = request
                failures = 0
                timestamps = TimestampRepair(context)
                select(request, in: buffer)
                if let position = request.container { seek(to: position) }
                continue
            case .read: break
            }
            var packet: Packet? = av_packet_alloc()
            guard let p = packet else { return buffer.finish(generation: restart.generation) }
            let ret = av_read_frame(context, p)
            if ret < 0 {
                av_packet_free(&packet)
                failures += 1
                if ret == XMC_EAGAIN && failures < 100 { usleep(10_000); continue }
                // A recording that is still being written: wait for more instead of ending.
                if ret == XMC_EOF, url.isFileURL, let now = writtenSize() {
                    if now != size {
                        growing.set()
                        (size, quietSince) = (now, Date())
                    }
                    if Date().timeIntervalSince(quietSince) < 2 {
                        context.pointee.pb?.pointee.eof_reached = 0
                        usleep(100_000)
                        continue
                    }
                }
                buffer.finish(generation: restart.generation, problem: url.isFileURL ? nil : networkProblem(ret, hasRead))
                continue
            }
            failures = 0
            hasRead = true
            timestamps.apply(to: p, main: videoStream?.pointee.index ?? restart.audioStream)
            let index = p.pointee.stream_index
            if index == videoStream?.pointee.index {
                buffer.push(p, to: .video, generation: restart.generation)
            } else if index == restart.audioStream {
                buffer.push(p, to: .audio, generation: restart.generation)
            } else if subtitleStreams.contains(index) {
                buffer.push(p, to: .subtitle, generation: restart.generation)
            } else {
                av_packet_free(&packet)
            }
        }
    }

    /// Set once the file has grown during playback, which makes its reported duration wrong.
    let growing = Interrupt()

    /// Size of the file if it changed within the last few seconds, else nil.
    private func writtenSize() -> UInt64? {
        guard let now = Self.attributes(url, handle), Date().timeIntervalSince(now.changed) < 5 else { return nil }
        return now.size
    }

    private static func attributes(_ url: URL, _ handle: FileHandle?) -> (size: UInt64, changed: Date)? {
        var info = stat()
        guard handle.map({ fstat($0.fileDescriptor, &info) }) ?? (url.isFileURL ? stat(url.path, &info) : -1) == 0 else { return nil }
        return (UInt64(max(0, info.st_size)), Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9))
    }

    private func select(_ request: Restart, in buffer: PacketBuffer) {
        for i in 0..<Int32(context.pointee.nb_streams) {
            let wanted = i == videoStream?.pointee.index || i == request.audioStream || subtitleStreams.contains(i)
            stream(i)?.pointee.discard = wanted ? AVDISCARD_DEFAULT : AVDISCARD_ALL
        }
        func timeBase(_ s: UnsafeMutablePointer<AVStream>?) -> Double { s.map { av_q2d($0.pointee.time_base) } ?? 0 }
        let audio = stream(request.audioStream)
        buffer.configure(.video, active: videoStream != nil, timeBase: timeBase(videoStream))
        buffer.configure(.audio, active: audio != nil, timeBase: timeBase(audio))
    }

    /// For previews: skip everything but the picture.
    func keepOnlyVideo() {
        for i in 0..<Int32(context.pointee.nb_streams) where i != videoStream?.pointee.index { stream(i)?.pointee.discard = AVDISCARD_ALL }
    }

    func seek(to position: Double) {
        let ts = Int64((position + startTime) * Double(AV_TIME_BASE))
        // Never land after the position: decoding forward to it is what makes seeks exact.
        if avformat_seek_file(context, -1, Int64.min, ts, ts, 0) >= 0 { return }
        if av_seek_frame(context, -1, ts, AVSEEK_FLAG_BACKWARD) >= 0 { return }
        _ = av_seek_frame(context, -1, ts, AVSEEK_FLAG_BACKWARD | AVSEEK_FLAG_ANY)
    }
}

/// Broadcast recordings and joined files can jump to a different time in the middle. This shifts
/// everything after a jump so that playback continues without a gap.
struct TimestampRepair {
    private let enabled: Bool
    private let bases: [Double]
    private var offset = 0.0
    private var end: Double?

    init(_ context: UnsafeMutablePointer<AVFormatContext>) {
        enabled = (context.pointee.iformat?.pointee.flags ?? 0) & AVFMT_TS_DISCONT != 0
        bases = (0..<Int(context.pointee.nb_streams)).map { context.pointee.streams[$0].map { av_q2d($0.pointee.time_base) } ?? 0 }
    }

    /// Jumps are detected on the `main` stream only: others may be sparse.
    mutating func apply(to packet: Packet, main: Int32) {
        let index = packet.pointee.stream_index
        guard enabled, bases.indices.contains(Int(index)), bases[Int(index)] > 0 else { return }
        let base = bases[Int(index)]
        if index == main, packet.pointee.dts != XMC_NOPTS {
            let time = Double(packet.pointee.dts) * base + offset
            if let end, abs(time - end) > 5 { offset += end - time }
            end = Double(packet.pointee.dts) * base + offset + Double(max(packet.pointee.duration, 0)) * base
        }
        guard offset != 0 else { return }
        let shift = Int64((offset / base).rounded())
        if packet.pointee.pts != XMC_NOPTS { packet.pointee.pts += shift }
        if packet.pointee.dts != XMC_NOPTS { packet.pointee.dts += shift }
    }
}

/// Opens a file, decodes a part of everything in it, seeks, and decodes again. Used by the
/// fuzzer: whatever the input, this must return.
public func exercise(_ url: URL, packets limit: Int = 400) {
    guard let file = try? MediaFile(url: url) else { return }
    let video = file.videoStream.flatMap { s in file.info.video.flatMap { try? VideoDecoder(stream: s, startTime: file.startTime, info: $0, hardware: false) } }
    video?.appliesDolbyVision = true // reads the metadata wherever there is any
    let audio = file.audioStream.flatMap { try? AudioDecoder(stream: $0, startTime: file.startTime, outputRate: 48_000) }
    let subtitles = SubtitleStore()
    subtitles.load(file.context, startTime: file.startTime)
    let geometry = SubtitleGeometry(viewWidth: 640, viewHeight: 360, videoX: 0, videoY: 0, videoWidth: 640, videoHeight: 360, sourceWidth: 640, sourceHeight: 360)
    for target in [0, max(0, min(file.info.duration, 1e6) / 2)] {
        file.seek(to: target)
        video?.flush()
        audio?.restart(at: target)
        for _ in 0..<limit {
            guard let packet = av_packet_alloc() else { return }
            guard av_read_frame(file.context, packet) >= 0 else { PacketBuffer.release(packet); break }
            let index = packet.pointee.stream_index
            if index == file.videoStream?.pointee.index { _ = video?.decodeFrames(packet) { _ in true } }
            if index == file.audioStream?.pointee.index { _ = audio?.decodeSamples(packet) { _, _ in true } }
            if file.subtitleStreams.contains(index) { _ = subtitles.handle(packet) } else { PacketBuffer.release(packet) }
        }
        _ = video?.decodeFrames(nil) { _ in true }
        for track in subtitles.tracks {
            subtitles.select(track.id)
            for time in stride(from: target, to: target + 10, by: 0.5) { _ = subtitles.image(at: time, geometry) }
        }
    }
}
