import CFFmpeg
import CoreVideo
import Foundation

/// Owns a codec context and turns packets into AVFrames.
class Decoder {
    private(set) var context: UnsafeMutablePointer<AVCodecContext>
    private let stream: UnsafeMutablePointer<AVStream>
    let timeBase: Double
    let startTime: Double
    private let frame: UnsafeMutablePointer<AVFrame>
    private(set) var errorCount = 0

    init(stream: UnsafeMutablePointer<AVStream>, startTime: Double, hardware: Bool = false) throws {
        guard let f = av_frame_alloc() else { throw MediaError("Out of memory") }
        do { context = try Self.open(stream, hardware: hardware) } catch {
            var frame: UnsafeMutablePointer<AVFrame>? = f
            av_frame_free(&frame)
            throw error
        }
        self.stream = stream
        frame = f
        timeBase = av_q2d(stream.pointee.time_base)
        self.startTime = startTime
    }

    private static func open(_ stream: UnsafeMutablePointer<AVStream>, hardware: Bool) throws -> UnsafeMutablePointer<AVCodecContext> {
        let par = stream.pointee.codecpar!
        let name = String(cString: avcodec_get_name(par.pointee.codec_id))
        guard let codec = avcodec_find_decoder(par.pointee.codec_id) else {
            throw MediaError("No decoder for \(name)")
        }
        var ctx = avcodec_alloc_context3(codec)
        guard let c = ctx else { throw MediaError("Out of memory") }
        var ret = avcodec_parameters_to_context(c, par)
        c.pointee.pkt_timebase = stream.pointee.time_base
        c.pointee.thread_count = 0 // one per core
        if hardware { _ = xmc_enable_hardware(c) } // no device just means software decoding
        if ret >= 0 { ret = avcodec_open2(c, codec, nil) }
        guard ret >= 0 else {
            avcodec_free_context(&ctx)
            throw MediaError("Could not start the \(name) decoder", code: ret)
        }
        return c
    }

    /// Start over with a software-only decoder for the same stream.
    fileprivate func reopenInSoftware() throws {
        let fresh = try Self.open(stream, hardware: false)
        var old: UnsafeMutablePointer<AVCodecContext>? = context
        avcodec_free_context(&old)
        context = fresh
    }

    /// Forget everything in flight, ready for packets from another position.
    func flush() { avcodec_flush_buffers(context) }

    deinit {
        var f: UnsafeMutablePointer<AVFrame>? = frame
        av_frame_free(&f)
        var c: UnsafeMutablePointer<AVCodecContext>? = context
        avcodec_free_context(&c)
    }

    /// Decode one packet (nil drains the decoder). Damaged packets are counted and skipped.
    /// `output` returns false to stop early.
    func decode(_ packet: Packet?, output: (UnsafeMutablePointer<AVFrame>) -> Bool) -> Bool {
        var pending = true
        while pending {
            let sent = avcodec_send_packet(context, packet)
            pending = sent == XMC_EAGAIN // decoder is full: take frames out, then send again
            if sent < 0 && sent != XMC_EAGAIN && sent != XMC_EOF { errorCount += 1 }
            var received = 0
            while true {
                let ret = avcodec_receive_frame(context, frame)
                if ret == XMC_EAGAIN || ret == XMC_EOF { break }
                if ret < 0 { errorCount += 1; break }
                received += 1
                let more = output(frame)
                av_frame_unref(frame)
                if !more { return false }
            }
            if pending && received == 0 { errorCount += 1; pending = false }
        }
        return true
    }

    /// Seconds from the start of the file, or nil when the frame has no timestamp.
    func time(of frame: UnsafeMutablePointer<AVFrame>) -> Double? {
        let ts = frame.pointee.best_effort_timestamp
        return ts == XMC_NOPTS ? nil : Double(ts) * timeBase - startTime
    }
}

/// Decodes video into IOSurface-backed pixel buffers: straight from the media engine when it
/// supports the file, otherwise on the CPU into a pool.
final class VideoDecoder: Decoder {
    /// Hardware is given up on after this many errors with no good frame in between.
    private static let hardwareErrorLimit = 3

    private var usingHardware: Bool
    private var errorsAtLastFrame = 0
    /// Packets since the keyframe before last, kept so that software can pick up mid-stream.
    /// One keyframe group is not enough: frames of the previous one may still await reordering.
    private var replay: [Packet] = []
    private var lastKeyIndex = 0
    private var replayBytes = 0
    private var lastOutput = -Double.infinity
    private(set) var fellBack = false
    private var scaler: UnsafeMutablePointer<SwsContext>?
    private var pool: CVPixelBufferPool?
    private var poolKey: (Int32, Int32, OSType) = (0, 0, 0)
    private var nextPTS = 0.0
    private let frameDuration: Double
    private let info: MediaInfo.Video
    /// Profile 5. Everything else has a base layer that is right by itself.
    var appliesDolbyVision: Bool
    private let tick: AVRational
    private var lastVision: XMCDolbyVision?
    /// Created at the first interlaced frame, then used until the next restart.
    private var deinterlacer: OpaquePointer?
    private(set) var unsupported: String?

    init(stream: UnsafeMutablePointer<AVStream>, startTime: Double, info: MediaInfo.Video, hardware: Bool = true) throws {
        usingHardware = hardware
        frameDuration = info.frameRate > 0 ? 1 / info.frameRate : 1 / 25
        self.info = info
        appliesDolbyVision = xmc_needs_dolby_vision(stream) != 0
        tick = stream.pointee.time_base
        try super.init(stream: stream, startTime: startTime, hardware: hardware)
    }

    deinit {
        xmc_deinterlacer_free(deinterlacer)
        sws_freeContext(scaler)
        clearReplay()
    }

    override func flush() {
        super.flush()
        xmc_deinterlacer_free(deinterlacer)
        deinterlacer = nil
        clearReplay()
        lastOutput = -.infinity
        errorsAtLastFrame = errorCount
    }

    func decodeFrames(_ packet: Packet?, output: (VideoFrame) -> Bool) -> Bool {
        if usingHardware, let packet { remember(packet) }
        let more = decodeOnce(packet, after: -.infinity, output: output)
        guard more, usingHardware,
              simulateHardwareFailure || errorCount - errorsAtLastFrame >= Self.hardwareErrorLimit else { return more }
        return fallBack(draining: packet == nil, output: output)
    }

    private func decodeOnce(_ packet: Packet?, after skip: Double, output: (VideoFrame) -> Bool) -> Bool {
        func finish(_ raw: UnsafeMutablePointer<AVFrame>, _ hardware: Bool, _ base: AVRational?) -> Bool {
            guard let frame = makeFrame(raw, decodedInHardware: hardware, timeBase: base) else { return unsupported == nil }
            errorsAtLastFrame = errorCount
            if !frame.isHardware && usingHardware && !fellBack { usingHardware = false; clearReplay() }
            guard frame.pts > skip else { return true }
            lastOutput = frame.pts
            return output(frame)
        }
        let more = decode(packet) { raw in
            if deinterlacer == nil && xmc_is_interlaced(raw) == 0 { return finish(raw, xmc_hardware_buffer(raw) != nil, nil) }
            return deinterlace(raw, finish)
        }
        return more && packet == nil && deinterlacer != nil ? deinterlace(nil, finish) : more
    }

    private func deinterlace(_ raw: UnsafeMutablePointer<AVFrame>?, _ finish: (UnsafeMutablePointer<AVFrame>, Bool, AVRational?) -> Bool) -> Bool {
        var input = raw, local: UnsafeMutablePointer<AVFrame>?
        defer { av_frame_free(&local) }
        let hardware = raw.map { xmc_hardware_buffer($0) != nil } ?? false
        if let raw {
            if raw.pointee.pts == XMC_NOPTS { raw.pointee.pts = raw.pointee.best_effort_timestamp }
            if hardware {
                // The filter works in main memory; fine for interlaced video, which is at most 1080i.
                local = av_frame_alloc()
                guard let local, av_hwframe_transfer_data(local, raw, 0) >= 0, av_frame_copy_props(local, raw) >= 0 else { return true }
                input = local
            }
            if deinterlacer == nil { deinterlacer = xmc_deinterlacer_create(input, tick) }
        }
        guard let deinterlacer else { return raw.map { finish($0, hardware, nil) } ?? true }
        guard xmc_deinterlacer_write(deinterlacer, input) >= 0 else { return true }
        var out = av_frame_alloc()
        defer { av_frame_free(&out) }
        while let out, xmc_deinterlacer_read(deinterlacer, out) >= 0 {
            defer { av_frame_unref(out) }
            out.pointee.best_effort_timestamp = out.pointee.pts
            if !finish(out, hardware, xmc_deinterlacer_time_base(deinterlacer)) { return false }
        }
        return true
    }

    /// The media engine rejected this stream: decode it again on the CPU from the last keyframe,
    /// leaving out frames that were already delivered.
    private func fallBack(draining: Bool, output: (VideoFrame) -> Bool) -> Bool {
        usingHardware = false
        fellBack = true
        let packets = replay, resume = lastOutput
        replay = []
        replayBytes = 0
        defer { packets.forEach(PacketBuffer.release) }
        guard (try? reopenInSoftware()) != nil else { return true }
        for packet in packets where !decodeOnce(packet, after: resume, output: output) { return false }
        return draining ? decodeOnce(nil, after: resume, output: output) : true
    }

    private func remember(_ packet: Packet) {
        if packet.pointee.flags & AV_PKT_FLAG_KEY != 0 {
            for old in replay[..<lastKeyIndex] {
                replayBytes -= Int(old.pointee.size)
                PacketBuffer.release(old)
            }
            replay.removeFirst(lastKeyIndex)
            lastKeyIndex = replay.count
        }
        // Without keyframes this would grow for ever; such a stream restarts from what is left.
        if replayBytes > 128 << 20 { clearReplay() }
        guard let copy = av_packet_clone(packet) else { return }
        replay.append(copy)
        replayBytes += Int(packet.pointee.size)
    }

    private func clearReplay() {
        replay.forEach(PacketBuffer.release)
        replay = []
        replayBytes = 0
        lastKeyIndex = 0
    }

    /// For tests: treat the media engine as broken from the next packet on.
    var simulateHardwareFailure = false

    /// `timeBase` is only set for frames whose timestamps are not in the stream's own units.
    private func makeFrame(_ raw: UnsafeMutablePointer<AVFrame>, decodedInHardware: Bool, timeBase base: AVRational?) -> VideoFrame? {
        let f = raw.pointee
        let full = f.color_range == AVCOL_RANGE_JPEG
            || [AV_PIX_FMT_YUVJ420P, AV_PIX_FMT_YUVJ422P, AV_PIX_FMT_YUVJ444P].contains { $0.rawValue == f.format }
        let hardware = xmc_hardware_buffer(raw)
        let format = hardware == nil ? AVPixelFormat(rawValue: f.format) : xmc_hardware_format(raw)
        var target = XMCPixelTarget()
        guard xmc_pixel_target(format, full ? 1 : 0, &target) >= 0 else {
            unsupported = av_get_pix_fmt_name(format).map { String(cString: $0) } ?? "unknown"
            return nil
        }
        let buffer: CVPixelBuffer
        if let hardware, format == target.av_format {
            buffer = hardware // zero-copy
        } else if let copy = copyToPool(raw, target, full: full, download: hardware != nil) {
            buffer = copy
        } else {
            return nil
        }

        let unit = base.map(av_q2d) ?? timeBase
        let pts = f.best_effort_timestamp == XMC_NOPTS ? nextPTS : Double(f.best_effort_timestamp) * unit - startTime
        let duration = f.duration > 0 ? Double(f.duration) * unit : frameDuration
        nextPTS = pts + duration
        var color = Self.color(of: f, target: target, full: full)
        var vision: XMCDolbyVision?
        if appliesDolbyVision {
            var metadata = XMCDolbyVision()
            if xmc_dolby_vision(raw, &metadata) != 0 { lastVision = metadata }
            vision = lastVision
            // These files leave their colours untagged, because nothing else can describe them.
            (color.transfer, color.primaries, color.matrix) = (.pq, .bt2020, .bt2020)
        }
        let peak = color.transfer == .pq ? xmc_peak_nits(raw) : 0
        return VideoFrame(pixelBuffer: buffer, pts: pts, duration: duration, color: color, pixelAspect: info.pixelAspect,
                          isHardware: decodedInHardware, rotation: info.rotation, isMirrored: info.isMirrored,
                          peak: peak > 0 ? min(peak, 10_000) : 1000, dolbyVision: vision)
    }

    /// `download` is for the few hardware layouts the renderer cannot read, such as ProRes 4444.
    private func copyToPool(_ raw: UnsafeMutablePointer<AVFrame>, _ target: XMCPixelTarget, full: Bool, download: Bool) -> CVPixelBuffer? {
        var target = target
        guard let buffer = makeBuffer(raw.pointee.width, raw.pointee.height, target.cv_format) else { return nil }
        guard download else {
            return xmc_copy_frame(&scaler, raw, buffer, &target, full ? 1 : 0) >= 0 ? buffer : nil
        }
        var local = av_frame_alloc()
        defer { av_frame_free(&local) }
        guard let local, av_hwframe_transfer_data(local, raw, 0) >= 0 else { return nil }
        return xmc_copy_frame(&scaler, local, buffer, &target, full ? 1 : 0) >= 0 ? buffer : nil
    }

    private func makeBuffer(_ width: Int32, _ height: Int32, _ format: OSType) -> CVPixelBuffer? {
        if pool == nil || poolKey != (width, height, format) {
            pool = nil
            let attributes: [CFString: Any] = [
                kCVPixelBufferWidthKey: width, kCVPixelBufferHeightKey: height,
                kCVPixelBufferPixelFormatTypeKey: format,
                kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any],
                kCVPixelBufferMetalCompatibilityKey: true,
            ]
            CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pool)
            poolKey = (width, height, format)
        }
        guard let pool else { return nil }
        var buffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
        return buffer
    }

    static func color(of f: AVFrame, target: XMCPixelTarget, full: Bool) -> ColorInfo {
        let isSD = f.height <= 576 && f.width <= 1024
        var color = ColorInfo(fullRange: full, bitDepth: Int(target.bit_depth), isRGB: target.is_rgb != 0,
                              chromaShiftX: Int(target.chroma_shift_x), chromaShiftY: Int(target.chroma_shift_y))
        switch f.colorspace {
        case AVCOL_SPC_BT709: color.matrix = .bt709
        case AVCOL_SPC_BT470BG, AVCOL_SPC_SMPTE170M: color.matrix = .bt601
        case AVCOL_SPC_BT2020_NCL, AVCOL_SPC_BT2020_CL: color.matrix = .bt2020
        case AVCOL_SPC_SMPTE240M: color.matrix = .smpte240m
        case AVCOL_SPC_FCC: color.matrix = .fcc
        default: color.matrix = isSD ? .bt601 : .bt709 // untagged: the usual convention
        }
        switch f.color_primaries {
        case AVCOL_PRI_BT470BG, AVCOL_PRI_SMPTE170M, AVCOL_PRI_SMPTE240M: color.primaries = .bt601
        case AVCOL_PRI_BT2020: color.primaries = .bt2020
        case AVCOL_PRI_SMPTE432: color.primaries = .p3
        default: color.primaries = .bt709
        }
        switch f.color_trc {
        case AVCOL_TRC_SMPTE2084: color.transfer = .pq
        case AVCOL_TRC_ARIB_STD_B67: color.transfer = .hlg
        default: color.transfer = .sdr
        }
        switch f.chroma_location {
        case AVCHROMA_LOC_CENTER: (color.chromaSiteX, color.chromaSiteY) = (0.5, 0.5)
        case AVCHROMA_LOC_TOPLEFT: (color.chromaSiteX, color.chromaSiteY) = (0, 0)
        case AVCHROMA_LOC_TOP: (color.chromaSiteX, color.chromaSiteY) = (0.5, 0)
        case AVCHROMA_LOC_BOTTOMLEFT: (color.chromaSiteX, color.chromaSiteY) = (0, 1)
        case AVCHROMA_LOC_BOTTOM: (color.chromaSiteX, color.chromaSiteY) = (0.5, 1)
        default: (color.chromaSiteX, color.chromaSiteY) = (0, 0.5) // left: the MPEG-2/H.264 default
        }
        return color
    }
}

/// Decodes audio to interleaved stereo float on a gap-free timeline that begins exactly at the
/// restart position: early samples are cut, and late or missing ones become silence.
final class AudioDecoder: Decoder {
    /// Timestamps this far off the running sample count are treated as a real gap or overlap.
    private static let gapTolerance = 0.03

    let outputRate: Int
    let channels: Int
    private var resampler: OpaquePointer?
    private var sourceKey: (Int32, Int32, Int32) = (0, 0, 0)
    private var scratch = [Float]()
    private var silence = [Float]()
    private var start = 0.0
    private var timeline: Double? // end of the audio emitted so far, in media time
    private var skip = 0          // output frames still to cut

    init(stream: UnsafeMutablePointer<AVStream>, startTime: Double, outputRate: Int, channels: Int = 2) throws {
        self.outputRate = outputRate
        self.channels = channels
        try super.init(stream: stream, startTime: startTime)
    }

    deinit { swr_free(&resampler) }

    /// Forget everything; the next output begins at `target`.
    func restart(at target: Double) {
        flush()
        swr_free(&resampler)
        start = target
        timeline = nil
        skip = 0
    }

    /// `output` receives interleaved frames and returns false to stop early.
    func decodeSamples(_ packet: Packet?, output: (UnsafePointer<Float>, Int) -> Bool) -> Bool {
        let ok = decode(packet) { raw in handle(raw, output: output) }
        guard ok, packet == nil, resampler != nil else { return ok }
        return convert(nil, output: output) // flush the resampler's tail
    }

    /// Stand in for audio that is missing from the file.
    func fillSilence(_ seconds: Double, output: (UnsafePointer<Float>, Int) -> Bool) -> Bool {
        let frames = Int(seconds * Double(outputRate))
        timeline = (timeline ?? start) + Double(frames) / Double(outputRate)
        return [Float](repeating: 0, count: frames * channels).withUnsafeBufferPointer { output($0.baseAddress!, frames) }
    }

    private func handle(_ raw: UnsafeMutablePointer<AVFrame>, output: (UnsafePointer<Float>, Int) -> Bool) -> Bool {
        let f = raw.pointee
        guard f.nb_samples > 0, f.sample_rate > 0 else { return true }
        let length = Double(f.nb_samples) / Double(f.sample_rate)
        let pts = time(of: raw) ?? timeline ?? start
        if timeline == nil {
            if pts + length <= start { return true } // entirely before the restart position
            if pts < start {
                skip = Int(((start - pts) * Double(outputRate)).rounded())
                timeline = pts
            } else {
                timeline = start
            }
        }

        let key = (f.format, f.sample_rate, f.ch_layout.nb_channels)
        if resampler == nil || sourceKey != key {
            if resampler != nil, !convert(nil, output: output) { return false }
            guard xmc_resampler_for_frame(&resampler, raw, Int32(outputRate), Int32(channels)) >= 0 else { return true }
            sourceKey = key
        }

        let expected = timeline ?? pts
        if pts - expected > Self.gapTolerance {
            var missing = Int((pts - expected) * Double(outputRate))
            if silence.isEmpty { silence = [Float](repeating: 0, count: outputRate / 4 * channels) }
            while missing > 0 { // in slices, so that a restart is noticed quickly
                let n = min(missing, silence.count / channels)
                if !silence.withUnsafeBufferPointer({ output($0.baseAddress!, n) }) { return false }
                missing -= n
            }
            timeline = pts
        } else if expected - pts > Self.gapTolerance {
            return true // overlaps audio already emitted: skip it
        }
        timeline = (timeline ?? pts) + length
        return convert(raw, output: output)
    }

    private func convert(_ raw: UnsafeMutablePointer<AVFrame>?, output: (UnsafePointer<Float>, Int) -> Bool) -> Bool {
        guard let resampler else { return true }
        let capacity = Int(swr_get_out_samples(resampler, raw?.pointee.nb_samples ?? 0)) + 32
        if scratch.count < capacity * channels { scratch = [Float](repeating: 0, count: capacity * channels) }
        return scratch.withUnsafeMutableBufferPointer { buffer in
            let n = Int(xmc_resample(resampler, raw, buffer.baseAddress, Int32(capacity)))
            let cut = min(skip, max(n, 0))
            skip -= cut
            guard n > cut else { return true }
            return output(UnsafePointer(buffer.baseAddress!) + cut * channels, n - cut)
        }
    }
}

/// Changes speed without changing pitch.
final class Tempo {
    private let raw: OpaquePointer

    /// nil when the speed needs no processing (or cannot be processed).
    init?(rate: Int, channels: Int = 2, speed: Double) {
        guard abs(speed - 1) > 0.001, let t = xmc_tempo_create(Int32(rate), Int32(channels), speed) else { return nil }
        raw = t
    }

    deinit { xmc_tempo_free(raw) }

    /// nil input marks the end and flushes what is left.
    func process(_ samples: UnsafePointer<Float>?, _ frames: Int, output: (UnsafePointer<Float>, Int) -> Bool) -> Bool {
        guard xmc_tempo_write(raw, samples, Int32(frames)) >= 0 else { return true }
        var block: UnsafePointer<Float>?
        while true {
            let n = Int(xmc_tempo_read(raw, &block))
            guard n > 0, let block else { return true }
            if !output(block, n) { return false }
        }
    }
}
