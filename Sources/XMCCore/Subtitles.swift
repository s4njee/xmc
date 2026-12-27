import CAss
import CFFmpeg
import Foundation

public struct SubtitleTrack: Sendable, Equatable, Identifiable, Codable {
    /// The stream index, or 1000 and up for separate files.
    public let id: Int32
    public let codec: String
    public let language: String?
    public let title: String?
    public let isDefault: Bool
    public let isForced: Bool
    /// Pictures (Blu-ray, DVD) instead of text: they cannot be restyled.
    public let isBitmap: Bool
    public internal(set) var file: URL?
}

public struct SubtitleStyle: Equatable, Sendable, Codable {
    /// Seconds; positive values show subtitles later.
    public var delay = 0.0
    public var scale = 1.0
    /// 0 is the bottom of the picture, 1 the top.
    public var position = 0.0
    public var font = "Helvetica Neue"
    /// Apply size and font to styled (ASS) subtitles as well.
    public var overridesStyles = false
    public init() {}
}

/// Where the picture is, in view pixels. It can stick out of the view when zoomed.
public struct SubtitleGeometry: Equatable, Sendable, Codable {
    public var viewWidth, viewHeight: Int
    public var videoX, videoY, videoWidth, videoHeight: Int
    /// Size of the video in its own pixels, as displayed.
    public var sourceWidth, sourceHeight: Int
    /// Space at the bottom of the view that subtitles should stay out of.
    public var bottomInset = 0

    public init(viewWidth: Int, viewHeight: Int, videoX: Int, videoY: Int, videoWidth: Int, videoHeight: Int,
                sourceWidth: Int, sourceHeight: Int, bottomInset: Int = 0) {
        (self.viewWidth, self.viewHeight) = (viewWidth, viewHeight)
        (self.videoX, self.videoY, self.videoWidth, self.videoHeight) = (videoX, videoY, videoWidth, videoHeight)
        (self.sourceWidth, self.sourceHeight) = (sourceWidth, sourceHeight)
        self.bottomInset = bottomInset
    }
}

/// One picture to blend over the video.
public final class SubtitleImage: @unchecked Sendable {
    /// Premultiplied BGRA, no padding between rows.
    public let pixels: [UInt8]
    public let width, height: Int
    /// Destination in view pixels.
    public let x, y, displayWidth, displayHeight: Double

    public init(pixels: [UInt8], width: Int, height: Int, x: Double, y: Double, displayWidth: Double, displayHeight: Double) {
        self.pixels = pixels
        (self.width, self.height) = (width, height)
        (self.x, self.y, self.displayWidth, self.displayHeight) = (x, y, displayWidth, displayHeight)
    }
}

/// All subtitle tracks of a file. Every embedded track is read all the time (they are tiny), so
/// switching needs no restart. Safe to call from any thread.
public final class SubtitleStore: @unchecked Sendable {
    /// Style for formats without their own. Sizes are relative to a 288-line picture, which is
    /// what FFmpeg's converted markup expects.
    private static let plainHeader = """
    [Script Info]
    ScriptType: v4.00+
    PlayResX: 384
    PlayResY: 288
    ScaledBorderAndShadow: yes
    WrapStyle: 0

    [V4+ Styles]
    Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
    Style: Default,Helvetica Neue,17,&H00FFFFFF,&H00FFFFFF,&H00000000,&H80000000,-1,0,0,0,100,100,0,0,1,1.1,0.4,2,12,12,12,1

    [Events]
    Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text

    """

    private struct Cue {
        var start, end: Double
        let image: (pixels: [UInt8], x: Int, y: Int, width: Int, height: Int)?
        let canvasWidth, canvasHeight: Int
    }

    private final class Entry {
        let track: SubtitleTrack
        var decoder: UnsafeMutablePointer<AVCodecContext>?
        let timeBase, startTime: Double
        /// Text subtitles.
        var script: UnsafeMutablePointer<ASS_Track>?
        var hasOwnStyles = false
        var emoji = EmojiTable()
        var seen = Set<Int>()
        /// Bitmap subtitles: packets are kept and decoded only around the current time.
        var packets: [(time: Double, packet: Packet)] = []
        var bytes = 0
        var cursor = 0
        var cues: [Cue] = []
        var decodedTo = -Double.infinity

        init(track: SubtitleTrack, stream: UnsafeMutablePointer<AVStream>, startTime: Double) {
            self.track = track
            self.startTime = startTime
            timeBase = av_q2d(stream.pointee.time_base)
            guard let codec = avcodec_find_decoder(stream.pointee.codecpar.pointee.codec_id),
                  let context = avcodec_alloc_context3(codec) else { return }
            decoder = context
            avcodec_parameters_to_context(context, stream.pointee.codecpar)
            context.pointee.pkt_timebase = stream.pointee.time_base
            if avcodec_open2(context, codec, nil) < 0 { avcodec_free_context(&decoder) }
        }

        deinit {
            avcodec_free_context(&decoder)
            if let script { ass_free_track(script) }
            packets.forEach { PacketBuffer.release($0.packet) }
        }
    }

    private let lock = NSLock()
    private let prefetch = DispatchQueue(label: "xmc.subtitles", qos: .userInteractive)
    private let library: OpaquePointer?
    private var renderer: OpaquePointer?
    private var entries: [Entry] = []
    private var selected: Entry?
    private var nextExternal: Int32 = 1000
    private var currentStyle = SubtitleStyle()

    private struct Key: Equatable { var milliseconds: Int64; var geometry: SubtitleGeometry; var revision: Int }
    private var revision = 0 // goes up whenever a cached picture may be wrong
    private var cache: [(key: Key, image: SubtitleImage?)] = []
    private var lastText: SubtitleImage?
    private var lastCue: (start: Double, geometry: SubtitleGeometry, revision: Int, image: SubtitleImage?)?
    private var configured: (geometry: SubtitleGeometry, revision: Int)?

    /// Set when a sandboxed service has the subtitles and draws them; this is then only a front.
    let remote: RemoteSubtitles?

    init(remote: RemoteSubtitles? = nil) {
        self.remote = remote
        library = remote == nil ? xmc_ass_library_create() : nil
        if let library { ass_set_extract_fonts(library, 1) }
    }

    deinit {
        entries.removeAll()
        selected = nil
        if let renderer { ass_renderer_done(renderer) }
        if let library { ass_library_done(library) }
    }

    // MARK: Tracks

    public var tracks: [SubtitleTrack] { remote?.tracks ?? lock.withLock { entries.map(\.track) } }
    public var selectedTrack: SubtitleTrack? {
        if let remote { return remote.selectedTrack }
        return lock.withLock { selected?.track }
    }

    public var style: SubtitleStyle {
        get { remote?.style ?? lock.withLock { currentStyle } }
        set {
            if let remote { return remote.style = newValue }
            lock.withLock {
                currentStyle = newValue
                entries.forEach(applyFont)
                changed()
            }
        }
    }

    /// nil turns subtitles off.
    func select(_ id: Int32?) {
        if let remote { return remote.select(id) }
        lock.withLock {
            selected = entries.first { $0.track.id == id }
            changed()
        }
    }

    private func changed() {
        revision += 1
        cache.removeAll()
    }

    /// Register the embedded tracks and fonts of an open file.
    func load(_ context: UnsafeMutablePointer<AVFormatContext>, startTime: Double) {
        lock.withLock {
            for i in 0..<Int(context.pointee.nb_streams) {
                guard let stream = context.pointee.streams[i] else { continue }
                switch stream.pointee.codecpar.pointee.codec_type {
                case AVMEDIA_TYPE_ATTACHMENT: addFont(stream)
                case AVMEDIA_TYPE_SUBTITLE: add(stream, id: Int32(i), startTime: startTime, file: nil, language: nil)
                default: break
                }
            }
        }
    }

    /// Read a whole subtitle file. Returns the first new track.
    func load(file url: URL, language: String?) throws -> SubtitleTrack {
        if let remote { return try remote.load(url, language) }
        var ctx: UnsafeMutablePointer<AVFormatContext>?
        var options: OpaquePointer?
        defer { av_dict_free(&options) }
        var source = "file:" + url.path
        if let converted = Self.utf8Copy(of: url) {
            source = "data:text/plain;base64," + converted.base64EncodedString()
        }
        let ret = avformat_open_input(&ctx, source, nil, &options)
        guard ret >= 0, let context = ctx else { throw MediaError("Could not open \(url.lastPathComponent)", code: ret) }
        defer { avformat_close_input(&ctx) }
        avformat_find_stream_info(context, nil)

        var added: [Int32: Entry] = [:]
        lock.withLock {
            for i in 0..<Int(context.pointee.nb_streams) {
                guard let stream = context.pointee.streams[i], stream.pointee.codecpar.pointee.codec_type == AVMEDIA_TYPE_SUBTITLE else { continue }
                if let entry = add(stream, id: nextExternal, startTime: 0, file: url, language: language) {
                    added[Int32(i)] = entry
                    nextExternal += 1
                }
            }
        }
        guard let first = added.min(by: { $0.key < $1.key })?.value else {
            throw MediaError("\(url.lastPathComponent) contains no subtitles")
        }
        while let packet = av_packet_alloc() {
            guard av_read_frame(context, packet) >= 0 else { PacketBuffer.release(packet); break }
            if let entry = added[packet.pointee.stream_index] { lock.withLock { store(packet, in: entry, limit: .max) } }
            else { PacketBuffer.release(packet) }
        }
        return first.track
    }

    /// Text files are not always UTF-8; returns a converted copy when this one is not.
    private static func utf8Copy(of url: URL) -> Data? {
        guard ["srt", "ass", "ssa", "vtt", "txt", "sub", "smi"].contains(url.pathExtension.lowercased()),
              let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size < 20 << 20,
              let data = try? Data(contentsOf: url), String(data: data, encoding: .utf8) == nil,
              !data.starts(with: [0, 0, 1, 0xBA]) // a VobSub .sub file is binary
        else { return nil }
        var text: NSString?
        NSString.stringEncoding(for: data, encodingOptions: [.allowLossyKey: false], convertedString: &text, usedLossyConversion: nil)
        return (text as String? ?? String(data: data, encoding: .windowsCP1252))?.data(using: .utf8)
    }

    @discardableResult
    private func add(_ stream: UnsafeMutablePointer<AVStream>, id: Int32, startTime: Double, file: URL?, language: String?) -> Entry? {
        let parameters = stream.pointee.codecpar.pointee
        func tag(_ name: String) -> String? {
            av_dict_get(stream.pointee.metadata, name, nil, 0).flatMap { $0.pointee.value }.map { String(cString: $0) }.flatMap { $0.isEmpty ? nil : $0 }
        }
        let properties = avcodec_descriptor_get(parameters.codec_id)?.pointee.props ?? 0
        let track = SubtitleTrack(
            id: id, codec: String(cString: avcodec_get_name(parameters.codec_id)),
            language: tag("language") ?? language, title: tag("title"),
            isDefault: stream.pointee.disposition & AV_DISPOSITION_DEFAULT != 0,
            isForced: stream.pointee.disposition & AV_DISPOSITION_FORCED != 0,
            isBitmap: properties & AV_CODEC_PROP_BITMAP_SUB != 0, file: file)
        let entry = Entry(track: track, stream: stream, startTime: startTime)
        guard let decoder = entry.decoder else { return nil }
        if !track.isBitmap {
            guard let library, let script = ass_new_track(library) else { return nil }
            entry.script = script
            entry.hasOwnStyles = parameters.codec_id == AV_CODEC_ID_ASS || parameters.codec_id == AV_CODEC_ID_SSA
            if entry.hasOwnStyles, let header = decoder.pointee.subtitle_header {
                ass_process_codec_private(script, UnsafeRawPointer(header).assumingMemoryBound(to: CChar.self), decoder.pointee.subtitle_header_size)
            } else {
                Self.plainHeader.withCString { ass_process_codec_private(script, $0, Int32(strlen($0))) }
            }
            ass_set_check_readorder(script, 0) // `store` filters repeats itself
            applyFont(entry)
        }
        entries.append(entry)
        return entry
    }

    private func applyFont(_ entry: Entry) {
        guard let script = entry.script, !entry.hasOwnStyles || currentStyle.overridesStyles else { return }
        xmc_ass_set_font(script, currentStyle.font)
    }

    private func addFont(_ stream: UnsafeMutablePointer<AVStream>) {
        let p = stream.pointee.codecpar.pointee
        guard let library, let data = p.extradata, p.extradata_size > 0 else { return }
        let name = av_dict_get(stream.pointee.metadata, "filename", nil, 0).flatMap { $0.pointee.value }.map { String(cString: $0) } ?? "font"
        let isFont = p.codec_id == AV_CODEC_ID_TTF || p.codec_id == AV_CODEC_ID_OTF
            || ["ttf", "otf", "ttc"].contains((name as NSString).pathExtension.lowercased())
        if isFont { ass_add_font(library, name, UnsafeRawPointer(data).assumingMemoryBound(to: CChar.self), p.extradata_size) }
    }

    // MARK: Packets

    /// Takes ownership of a packet from the demuxer. Returns whether the picture may change.
    func handle(_ packet: Packet) -> Bool {
        lock.withLock {
            guard let entry = entries.first(where: { $0.track.id == packet.pointee.stream_index && $0.track.file == nil }) else {
                PacketBuffer.release(packet)
                return false
            }
            store(packet, in: entry, limit: 32 << 20)
            return entry === selected
        }
    }

    private func store(_ packet: Packet, in entry: Entry, limit: Int) {
        guard packet.pointee.pts != XMC_NOPTS else { return PacketBuffer.release(packet) }
        if entry.track.isBitmap {
            let time = Double(packet.pointee.pts) * entry.timeBase - entry.startTime
            // After a seek the same packets come by again.
            let at = entry.packets.partitionIndex { $0.time < time }
            if at < entry.packets.count, entry.packets[at].time == time { return PacketBuffer.release(packet) }
            entry.packets.insert((time, packet), at: at)
            entry.bytes += Int(packet.pointee.size)
            if at < entry.cursor { entry.decodedTo = .infinity } // an earlier packet appeared: decode again
            while entry.bytes > limit, entry.packets.count > 1 {
                // Drop whichever end is further from what is on screen.
                let now = entry.decodedTo.isFinite ? entry.decodedTo : time
                let front = now - entry.packets[0].time > entry.packets.last!.time - now
                let gone = front ? entry.packets.removeFirst() : entry.packets.removeLast()
                if front { entry.cursor = max(0, entry.cursor - 1) }
                entry.bytes -= Int(gone.packet.pointee.size)
                PacketBuffer.release(gone.packet)
            }
        } else {
            decodeText(packet, entry)
            PacketBuffer.release(packet)
        }
        if entry === selected { changed() }
    }

    private func decode(_ packet: Packet, _ entry: Entry, _ body: (AVSubtitle) -> Void) {
        guard let decoder = entry.decoder else { return }
        var subtitle = AVSubtitle(), got: Int32 = 0
        guard avcodec_decode_subtitle2(decoder, &subtitle, &got, packet) >= 0, got != 0 else { return }
        body(subtitle)
        avsubtitle_free(&subtitle)
    }

    private func decodeText(_ packet: Packet, _ entry: Entry) {
        guard let script = entry.script else { return }
        let start = Double(packet.pointee.pts) * entry.timeBase - entry.startTime
        decode(packet, entry) { subtitle in
            var length = Double(packet.pointee.duration) * entry.timeBase
            if length <= 0, subtitle.end_display_time != UInt32.max { length = Double(subtitle.end_display_time) / 1000 }
            if length <= 0 { length = 5 }
            for i in 0..<Int(subtitle.num_rects) {
                guard let text = subtitle.rects[i]?.pointee.ass else { continue }
                // "ReadOrder,Layer,Style,...": the counter restarts after a seek, so ignore it
                // when recognising an event that was read before.
                let event = String(cString: text)
                let content = event.drop { $0 != "," }
                let from = (start * 1000).rounded(), lasts = (length * 1000).rounded()
                var hasher = Hasher()
                hasher.combine(content); hasher.combine(from); hasher.combine(lasts)
                guard entry.seen.insert(hasher.finalize()).inserted else { continue }
                var line = Array(("\(entry.seen.count)" + Self.markEmoji(content, entry, script)).utf8CString)
                ass_process_chunk(script, &line, Int32(line.count - 1), Int64(from), Int64(lasts))
            }
        }
    }

    /// `content` is ",Layer,Style,Name,MarginL,MarginR,MarginV,Effect,Text".
    private static func markEmoji(_ content: Substring, _ entry: Entry, _ script: UnsafeMutablePointer<ASS_Track>) -> String {
        let fields = content.split(separator: ",", maxSplits: 8, omittingEmptySubsequences: false)
        guard fields.count == 9 else { return String(content) }
        var hasBox = false
        for i in 0..<Int(script.pointee.n_styles) where script.pointee.styles[i].Name.map({ String(cString: $0) == fields[2] }) == true {
            hasBox = script.pointee.styles[i].BorderStyle >= 3
        }
        return fields[..<8].joined(separator: ",") + "," + entry.emoji.replace(in: fields[8], hasBox: hasBox)
    }

    // MARK: Drawing

    /// The picture for the video frame at `time`, or nil when there is nothing to show.
    public func image(at time: Double, _ geometry: SubtitleGeometry) -> SubtitleImage? {
        if let remote { return remote.image(at: time, geometry) }
        return lock.withLock {
            guard let entry = selected, geometry.viewWidth > 0, geometry.viewHeight > 0 else { return nil }
            let at = time - currentStyle.delay
            let key = Key(milliseconds: Int64((at * 1000).rounded()), geometry: geometry, revision: revision)
            if let hit = cache.first(where: { $0.key == key }) { return hit.image }
            let image = entry.track.isBitmap ? bitmap(entry, at, geometry) : text(entry, key)
            cache.append((key, image))
            if cache.count > 3 { cache.removeFirst() }
            return image
        }
    }

    /// Draw a coming picture ahead of time, off the display thread.
    public func prepare(_ time: Double, _ geometry: SubtitleGeometry) {
        if let remote { return remote.prepare(time, geometry) }
        guard selectedTrack != nil else { return }
        prefetch.async { [weak self] in _ = self?.image(at: time, geometry) }
    }

    private func text(_ entry: Entry, _ key: Key) -> SubtitleImage? {
        guard let library, let script = entry.script else { return nil }
        if renderer == nil {
            guard let new = ass_renderer_init(library) else { return nil }
            ass_set_fonts(new, nil, "Helvetica Neue", Int32(ASS_FONTPROVIDER_AUTODETECT.rawValue), nil, 1)
            renderer = new
        }
        guard let renderer else { return nil }
        let g = key.geometry
        let fresh = configured?.geometry != g || configured?.revision != key.revision
        if fresh {
            configured = (g, key.revision)
            ass_set_frame_size(renderer, Int32(g.viewWidth), Int32(g.viewHeight))
            ass_set_storage_size(renderer, Int32(g.sourceWidth), Int32(g.sourceHeight))
            ass_set_margins(renderer, Int32(g.videoY), Int32(g.viewHeight - g.videoY - g.videoHeight),
                            Int32(g.videoX), Int32(g.viewWidth - g.videoX - g.videoWidth))
            // Plain subtitles may use the black bars; styled ones belong at fixed spots in the picture.
            ass_set_use_margins(renderer, entry.hasOwnStyles ? 0 : 1)
            ass_set_font_scale(renderer, !entry.hasOwnStyles || currentStyle.overridesStyles ? currentStyle.scale : 1)
            let raised = currentStyle.position * 100 + Double(g.bottomInset) / Double(g.viewHeight) * 100
            ass_set_line_position(renderer, min(max(raised, 0), 100))
        }
        var change: Int32 = 0
        let images = ass_render_frame(renderer, script, key.milliseconds, &change)
        if change == 0 && !fresh { return lastText }
        var x: Int32 = 0, y: Int32 = 0, w: Int32 = 0, h: Int32 = 0
        lastText = nil
        if xmc_ass_bounds(images, &x, &y, &w, &h) != 0 {
            let places = entry.emoji.places(in: images)
            // A square that was cut off or turned can be smaller than its emoji.
            var area = CGRect(x: Int(x), y: Int(y), width: Int(w), height: Int(h))
            for place in places { area = area.union(EmojiTable.frame(place).insetBy(dx: -1, dy: -1)) }
            area = area.integral
            (x, y, w, h) = (Int32(area.minX), Int32(area.minY), Int32(area.width), Int32(area.height))
            var pixels = [UInt8](repeating: 0, count: Int(w) * Int(h) * 4)
            xmc_ass_blend(images, &pixels, w * 4, x, y, EmojiTable.marker, places.isEmpty ? 0 : EmojiTable.mask)
            entry.emoji.draw(places, &pixels, x: Int(x), y: Int(y), width: Int(w), height: Int(h))
            lastText = SubtitleImage(pixels: pixels, width: Int(w), height: Int(h), x: Double(x), y: Double(y),
                                     displayWidth: Double(w), displayHeight: Double(h))
        }
        return lastText
    }

    private func bitmap(_ entry: Entry, _ time: Double, _ g: SubtitleGeometry) -> SubtitleImage? {
        if time < entry.decodedTo - 0.0005 || time > entry.decodedTo + 60 {
            // Jumped: start again a little earlier, because pictures can build on previous ones.
            if let decoder = entry.decoder { avcodec_flush_buffers(decoder) }
            entry.cues.removeAll()
            entry.cursor = max(0, entry.packets.partitionIndex { $0.time <= time } - 8)
        }
        entry.decodedTo = time
        while entry.cursor < entry.packets.count, entry.packets[entry.cursor].time <= time + 0.0005 {
            decodeBitmap(entry.packets[entry.cursor], entry)
            entry.cursor += 1
        }
        guard let cue = entry.cues.last(where: { $0.start <= time + 0.0005 && time + 0.0005 < $0.end }), let image = cue.image else { return nil }
        if let last = lastCue, last.start == cue.start, last.geometry == g, last.revision == revision { return last.image }

        let canvasWidth = cue.canvasWidth > 0 ? cue.canvasWidth : g.sourceWidth
        let canvasHeight = cue.canvasHeight > 0 ? cue.canvasHeight : g.sourceHeight
        let scaleX = Double(g.videoWidth) / Double(canvasWidth)
        // DVD canvases are stretched together with the picture. Blu-ray ones have square pixels
        // and may be taller than a rip whose black bars were cut off.
        let stretches = entry.track.codec != "hdmv_pgs_subtitle"
        let scaleY = stretches ? Double(g.videoHeight) / Double(canvasHeight) : scaleX
        let top = Double(g.videoY) + (Double(g.videoHeight) - Double(canvasHeight) * scaleY) / 2
        let height = Double(image.height) * scaleY
        var y = top + Double(image.y) * scaleY
        y -= currentStyle.position * Double(g.viewHeight)
        y = max(0, min(y, Double(g.viewHeight - g.bottomInset) - height))
        let result = SubtitleImage(pixels: image.pixels, width: image.width, height: image.height,
                                   x: Double(g.videoX) + Double(image.x) * scaleX, y: y,
                                   displayWidth: Double(image.width) * scaleX, displayHeight: height)
        lastCue = (cue.start, g, revision, result)
        return result
    }

    private func decodeBitmap(_ item: (time: Double, packet: Packet), _ entry: Entry) {
        decode(item.packet, entry) { subtitle in
            let start = item.time + Double(subtitle.start_display_time) / 1000
            var end = Double.infinity
            if subtitle.end_display_time != UInt32.max, subtitle.end_display_time > subtitle.start_display_time {
                end = item.time + Double(subtitle.end_display_time) / 1000
            }
            for i in entry.cues.indices { entry.cues[i].end = min(entry.cues[i].end, start) }
            entry.cues.append(Cue(start: start, end: end, image: Self.compose(subtitle),
                                  canvasWidth: Int(entry.decoder?.pointee.width ?? 0), canvasHeight: Int(entry.decoder?.pointee.height ?? 0)))
            if entry.cues.count > 4 { entry.cues.removeFirst() }
        }
    }

    /// All parts of a bitmap subtitle in one premultiplied BGRA picture.
    private static func compose(_ subtitle: AVSubtitle) -> (pixels: [UInt8], x: Int, y: Int, width: Int, height: Int)? {
        var rects: [AVSubtitleRect] = []
        for i in 0..<Int(subtitle.num_rects) {
            guard let r = subtitle.rects[i]?.pointee, r.type == SUBTITLE_BITMAP, r.w > 0, r.h > 0 else { continue }
            if r.data.0 != nil, r.data.1 != nil { rects.append(r) }
        }
        guard let left = rects.map({ Int($0.x) }).min(), let top = rects.map({ Int($0.y) }).min() else { return nil }
        let right: Int = rects.map { Int($0.x + $0.w) }.max()!, bottom: Int = rects.map { Int($0.y + $0.h) }.max()!
        let width: Int = right - left, height: Int = bottom - top
        guard width <= 8192, height <= 8192 else { return nil }
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        for r in rects {
            var palette = [UInt32](repeating: 0, count: 256)
            memcpy(&palette, r.data.1!, min(Int(r.nb_colors), 256) * 4)
            let premultiplied = palette.map { c -> (UInt8, UInt8, UInt8, UInt8) in
                let a = c >> 24
                func part(_ shift: UInt32) -> UInt8 { UInt8(((c >> shift & 255) * a + 127) / 255) }
                return (part(0), part(8), part(16), UInt8(a))
            }
            for row in 0..<Int(r.h) {
                let source = r.data.0! + row * Int(r.linesize.0)
                let line: Int = Int(r.y) - top + row, start: Int = Int(r.x) - left
                var at: Int = (line * width + start) * 4
                for column in 0..<Int(r.w) {
                    let p = premultiplied[Int(source[column])]
                    (pixels[at], pixels[at + 1], pixels[at + 2], pixels[at + 3]) = p
                    at += 4
                }
            }
        }
        return (pixels, left, top, width, height)
    }
}

private extension Array {
    /// Index of the first element for which `isBefore` is false; the array must be partitioned.
    func partitionIndex(_ isBefore: (Element) -> Bool) -> Int {
        var low = 0, high = count
        while low < high {
            let mid = (low + high) / 2
            if isBefore(self[mid]) { low = mid + 1 } else { high = mid }
        }
        return low
    }
}

/// Subtitle files that belong to a video: `movie.srt`, `movie.en.srt`, `movie.en.forced.ass`.
enum SubtitleFiles {
    static let extensions: Set<String> = ["srt", "ass", "ssa", "vtt", "sup", "idx", "sub"]

    static func matching(_ video: URL) -> [(url: URL, language: String?)] {
        let base = video.deletingPathExtension().lastPathComponent
        let files = (try? FileManager.default.contentsOfDirectory(at: video.deletingLastPathComponent(), includingPropertiesForKeys: nil)) ?? []
        let names = Set(files.map(\.lastPathComponent))
        return files.sorted { $0.lastPathComponent < $1.lastPathComponent }.compactMap { file in
            guard extensions.contains(file.pathExtension.lowercased()) else { return nil }
            let name = file.deletingPathExtension().lastPathComponent
            // A VobSub pair is opened through its .idx.
            if file.pathExtension.lowercased() == "sub", names.contains(name + ".idx") { return nil }
            if name == base { return (file, nil) }
            guard name.hasPrefix(base + ".") else { return nil }
            return (file, language(in: name.dropFirst(base.count + 1).split(separator: ".").map(String.init)))
        }
    }

    static func language(in parts: [String]) -> String? {
        parts.first { part in
            let code = part.split(whereSeparator: { "-_".contains($0) }).first.map { $0.lowercased() } ?? ""
            return (2...3).contains(code.count) && Locale.Language(identifier: code).languageCode?.isISOLanguage == true
        }
    }
}
