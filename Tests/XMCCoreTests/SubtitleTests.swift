import CFFmpeg
import XCTest
@testable import XMCCore

final class SubtitleTests: XCTestCase {
    private let media = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("samples/media")
    private let geometry = SubtitleGeometry(viewWidth: 1280, viewHeight: 720, videoX: 0, videoY: 0, videoWidth: 1280,
                                            videoHeight: 720, sourceWidth: 1280, sourceHeight: 720)

    private func url(_ name: String) throws -> URL {
        let file = media.appendingPathComponent(name)
        try XCTSkipUnless(FileManager.default.fileExists(atPath: file.path), "run scripts/make-samples.sh")
        return file
    }

    /// Every embedded track of a file, completely read.
    private func embedded(_ name: String) throws -> SubtitleStore {
        let store = SubtitleStore(), file = try MediaFile(url: url(name)), buffer = PacketBuffer()
        store.load(file.context, startTime: file.startTime)
        for _ in 0..<2 { // twice, as after a seek: nothing may appear double
            av_seek_frame(file.context, -1, 0, AVSEEK_FLAG_BACKWARD)
            while let packet = av_packet_alloc() {
                guard av_read_frame(file.context, packet) >= 0 else { PacketBuffer.release(packet); break }
                if file.subtitleStreams.contains(packet.pointee.stream_index) { _ = store.handle(packet) } else { PacketBuffer.release(packet) }
            }
        }
        _ = buffer
        return store
    }

    private func script(_ text: String) throws -> SubtitleStore {
        try load("1\n00:00:01,000 --> 00:00:02,000\n\(text)\n", "srt")
    }

    /// The same with styles, which FFmpeg removes from plain subtitles.
    private func styled(_ text: String, border: Int = 1) throws -> SubtitleStore {
        try load("""
        [Script Info]
        ScriptType: v4.00+
        PlayResX: 1280
        PlayResY: 720

        [V4+ Styles]
        Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
        Style: Default,Helvetica,60,&H00FFFFFF,&H00FFFFFF,&H00000000,&H00000000,0,0,0,0,100,100,0,0,\(border),2,0,2,10,10,10,1

        [Events]
        Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
        Dialogue: 0,0:00:01.00,0:00:02.00,Default,,0,0,0,,\(text)
        """, "ass")
    }

    private func load(_ text: String, _ kind: String) throws -> SubtitleStore {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("xmc-\(UUID().uuidString).\(kind)")
        try Data(text.utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let store = SubtitleStore()
        store.select(try store.load(file: file, language: nil).id)
        return store
    }

    func testTextAppearsAndDisappearsOnTheExactFrame() throws {
        let store = try embedded("subs.mkv")
        XCTAssertEqual(store.tracks.map(\.codec), ["subrip", "ass", "hdmv_pgs_subtitle"])
        XCTAssertEqual(store.tracks.map(\.language), ["eng", "jpn", "fre"])
        XCTAssertNil(store.image(at: 1.5, geometry), "nothing is selected yet")
        store.select(1)
        for frame in 0..<500 {
            let time = Double(frame) / 50
            let expected = (time >= 1 && time < 2) || (time >= 4 && time < 5.5)
            XCTAssertEqual(store.image(at: time, geometry) != nil, expected, "at \(time)")
        }
        // Bottom centre, inside the picture.
        let image = try XCTUnwrap(store.image(at: 1.5, geometry))
        XCTAssertEqual(image.x + image.displayWidth / 2, 640, accuracy: 6)
        XCTAssertGreaterThan(image.y, 600)
        XCTAssertLessThan(image.y + image.displayHeight, 720)
    }

    func testDelaySizeAndPosition() throws {
        let store = try embedded("subs.mkv")
        store.select(1)
        let normal = try XCTUnwrap(store.image(at: 1.5, geometry))
        store.style.delay = 0.5
        XCTAssertNil(store.image(at: 1.25, geometry))
        XCTAssertNotNil(store.image(at: 2.25, geometry))
        store.style = SubtitleStyle()
        store.style.scale = 2
        XCTAssertEqual(try XCTUnwrap(store.image(at: 1.5, geometry)).displayHeight, normal.displayHeight * 2, accuracy: 8)
        store.style = SubtitleStyle()
        store.style.position = 0.5
        XCTAssertLessThan(try XCTUnwrap(store.image(at: 1.5, geometry)).y, normal.y - 200)
        store.style = SubtitleStyle()
        var raised = geometry
        raised.bottomInset = 100
        let above = try XCTUnwrap(store.image(at: 1.5, raised))
        XCTAssertLessThanOrEqual(above.y + above.displayHeight, 620)
    }

    func testStyledSubtitlesKeepPositionAndColour() throws {
        let store = try embedded("subs.mkv")
        store.select(2)
        // A red 100x50 rectangle drawn at (320, 180) of a 1280x720 script.
        let image = try XCTUnwrap(store.image(at: 1.5, geometry))
        let box = visible(image)
        XCTAssertEqual(box.x, 320, accuracy: 1)
        XCTAssertEqual(box.y, 180, accuracy: 1)
        XCTAssertEqual(box.width, 100, accuracy: 1)
        XCTAssertEqual(box.height, 50, accuracy: 1)
        let centre = (Int(205 - image.y) * image.width + Int(370 - image.x)) * 4
        XCTAssertEqual(Array(image.pixels[centre..<centre + 4]), [0, 0, 255, 255])

        // Same drawing at twice the size with letterboxing: it follows the picture.
        let large = SubtitleGeometry(viewWidth: 2560, viewHeight: 1640, videoX: 0, videoY: 100, videoWidth: 2560,
                                     videoHeight: 1440, sourceWidth: 1280, sourceHeight: 720)
        let scaled = visible(try XCTUnwrap(store.image(at: 1.5, large)))
        XCTAssertEqual(scaled.x, 640, accuracy: 1)
        XCTAssertEqual(scaled.y, 460, accuracy: 1)
        XCTAssertEqual(scaled.width, 200, accuracy: 1)
    }

    func testEmbeddedFontIsUsed() throws {
        let store = try embedded("subs.mkv")
        store.select(2)
        let embedded = try XCTUnwrap(store.image(at: 3.5, geometry)), helvetica = try XCTUnwrap(store.image(at: 5.5, geometry))
        // The same word in the attached handwriting font is much wider.
        XCTAssertGreaterThan(embedded.displayWidth, helvetica.displayWidth * 1.1)
    }

    func testBluRaySubtitlesShowInTheRightPlace() throws {
        let store = try embedded("subs.mkv")
        store.select(3)
        for frame in 0..<500 {
            let time = Double(frame) / 50
            let expected = (time >= 1 && time < 3) || (time >= 5 && time < 6)
            XCTAssertEqual(store.image(at: time, geometry) != nil, expected, "at \(time)")
        }
        // 400x60 at (760, 900) of 1920x1080, on a 1280x720 picture. Going back in time as well.
        for (time, colour) in [(5.5, [0, 255, 0]), (2.0, [0, 0, 255])] {
            let image = try XCTUnwrap(store.image(at: time, geometry))
            XCTAssertEqual(image.x, 760 / 1.5, accuracy: 0.01)
            XCTAssertEqual(image.y, 600, accuracy: 0.01)
            XCTAssertEqual(image.displayWidth, 400 / 1.5, accuracy: 0.01)
            for (value, wanted) in zip(image.pixels[0..<3], colour) { XCTAssertEqual(Double(value), Double(wanted), accuracy: 40) }
        }
        // A rip with its black bars removed is 1920x800: the canvas is centred on it, and what
        // would fall outside the window is moved back in.
        let cropped = SubtitleGeometry(viewWidth: 1920, viewHeight: 800, videoX: 0, videoY: 0, videoWidth: 1920,
                                       videoHeight: 800, sourceWidth: 1920, sourceHeight: 800)
        let moved = try XCTUnwrap(store.image(at: 2, cropped))
        XCTAssertEqual(moved.y, 740, accuracy: 0.01)
        XCTAssertEqual(moved.displayHeight, 60, accuracy: 0.01)
    }

    /// If a font lacks a character, every such character looks the same: an empty box. So two
    /// different characters from one script must give different pictures.
    func testOtherScriptsFallBackToSystemFonts() throws {
        for (name, a, b) in [("Chinese", "漢", "語"), ("Japanese", "あ", "ぬ"), ("Korean", "한", "글"), ("Arabic", "س", "م"),
                             ("Hebrew", "א", "ש"), ("Thai", "ก", "ฮ"), ("Hindi", "क", "ह"), ("Greek", "Ω", "Ψ")] {
            let first = try script(a).image(at: 1.5, geometry), second = try script(b).image(at: 1.5, geometry)
            XCTAssertNotNil(first, name)
            XCTAssertNotNil(second, name)
            XCTAssertNotEqual(first?.pixels, second?.pixels, "\(name) shows placeholder boxes")
        }
    }

    /// Emoji are drawn by the system over a square that libass has laid out.
    func testEmojiAreDrawnInColour() throws {
        var pictures: [[UInt8]] = []
        // One character each, also those joined from several: a family, a flag, a skin tone, a key.
        for emoji in ["😀", "🚀", "❤️", "👨‍👩‍👧", "🇫🇷", "👍🏽", "1️⃣"] {
            let image = try XCTUnwrap(script(emoji).image(at: 1.5, geometry)), box = visible(image)
            XCTAssertGreaterThan(coloured(image), 60, "\(emoji) has no colour")
            XCTAssertEqual(box.x + box.width / 2, 640, accuracy: 4, "\(emoji) is not centred")
            XCTAssertEqual(max(box.width, box.height), 40, accuracy: 5, "\(emoji) has the wrong size") // the line height is 17/288 of 720, so 42
            XCTAssertLessThan(box.width, 60, "\(emoji) is drawn as more than one character")
            pictures.append(image.pixels)
        }
        if let folder = ProcessInfo.processInfo.environment["XMC_SAVE"] { // to look at them
            for (i, text) in ["Nice 😀😀 work 🚀 — “I ❤️ it” 👨‍👩‍👧", "{\\i1}Slanted 👍🏽 and {\\c&H00FFFF&}yellow 🇫🇷 still"].enumerated() {
                let image = try XCTUnwrap((i == 0 ? script(text) : styled(text)).image(at: 1.5, geometry))
                try Data(image.pixels).write(to: URL(fileURLWithPath: "\(folder)/\(i)-\(image.width)x\(image.height).bgra"))
            }
        }
        for i in 1..<pictures.count { XCTAssertNotEqual(pictures[i], pictures[i - 1]) }
        XCTAssertEqual(coloured(try XCTUnwrap(script("Hello").image(at: 1.5, geometry))), 0)
        // Two in a row stay two.
        let one = visible(try XCTUnwrap(script("😀").image(at: 1.5, geometry))), two = visible(try XCTUnwrap(script("😀😀").image(at: 1.5, geometry)))
        XCTAssertEqual(two.width, one.width * 2, accuracy: one.width * 0.35)
        XCTAssertEqual(two.height, one.height, accuracy: 3)
    }

    func testEmojiLeaveTheTextAroundThemAlone() throws {
        // The same line with a block where the emoji goes: everything after it must be identical.
        for (style, font) in [("", ""), ("{\\fnCourier New\\c&H00FF00&}", "Courier New"), ("{\\1c&HFF0000&\\t(0,100,\\1c&H00FFFF&\\fscx120)}", ""),
                              ("{\\fnCourier New\\c&H0000FF&\\r\\3c&HFF00FF&}", ""), ("{\\i1\\bord5}", "")] {
            let place = "{\\an6\\pos(900,300)}"
            let a = try XCTUnwrap(styled("\(place)\(style){\\fnHiragino Sans}█{\\fn\(font)}Word").image(at: 1.5, geometry))
            let b = try XCTUnwrap(styled("\(place)\(style)😀Word").image(at: 1.5, geometry))
            let word = visible(try XCTUnwrap(styled("\(place)\(style)Word").image(at: 1.5, geometry)))
            XCTAssertGreaterThan(visible(b).width, word.width + 40, style)
            var seen = 0
            for y in Int(word.y) - 5..<Int(word.y + word.height) + 5 { for x in Int(word.x + word.width * 0.2)..<Int(word.x + word.width) + 5 {
                let p = pixel(a, Double(x), Double(y))
                seen += p[3] > 200 ? 1 : 0
                guard p == pixel(b, Double(x), Double(y)) else { return XCTFail("\(style) differs at \(x), \(y)") }
            } }
            XCTAssertGreaterThan(seen, 500, style)
            XCTAssertGreaterThan(coloured(b), 300, style)
        }
        // A box behind the text continues behind the emoji.
        let boxed = try XCTUnwrap(styled("A😀B", border: 3).image(at: 1.5, geometry)), area = visible(boxed)
        for x in stride(from: area.x + 2, to: area.x + area.width - 2, by: 1) { XCTAssertEqual(pixel(boxed, x, area.y + 2)[3], 255) }
        // The marker colour itself is never seen.
        let image = try XCTUnwrap(script("Hi 😀 there").image(at: 1.5, geometry))
        for i in stride(from: 0, to: image.pixels.count, by: 4) where image.pixels[i + 3] == 255 {
            XCTAssertFalse(image.pixels[i + 2] == 0xA7 && image.pixels[i + 1] == 0x50 && image.pixels[i] < 4)
        }
    }

    private func pixel(_ image: SubtitleImage, _ x: Double, _ y: Double) -> [UInt8] {
        let column = Int(x - image.x), row = Int(y - image.y)
        guard (0..<image.width).contains(column), (0..<image.height).contains(row) else { return [0, 0, 0, 0] }
        let at = (row * image.width + column) * 4
        return Array(image.pixels[at..<at + 4])
    }

    /// Pixels that are clearly not grey.
    private func coloured(_ image: SubtitleImage) -> Int {
        stride(from: 0, to: image.pixels.count, by: 4).filter {
            let p = image.pixels[$0..<$0 + 3]
            return Int(p.max()!) - Int(p.min()!) > 60
        }.count
    }

    /// Bounds of the pixels that are actually visible; libass pads its bitmaps.
    private func visible(_ image: SubtitleImage) -> (x: Double, y: Double, width: Double, height: Double) {
        var x0 = Int.max, y0 = Int.max, x1 = -1, y1 = -1
        for y in 0..<image.height { for x in 0..<image.width where image.pixels[(y * image.width + x) * 4 + 3] > 127 {
            x0 = min(x0, x); x1 = max(x1, x); y0 = min(y0, y); y1 = max(y1, y)
        } }
        return (image.x + Double(x0), image.y + Double(y0), Double(x1 - x0 + 1), Double(y1 - y0 + 1))
    }

    func testFilesNextToTheVideoAreFound() throws {
        let found = SubtitleFiles.matching(try url("movie.mp4"))
        XCTAssertEqual(found.map(\.url.lastPathComponent), ["movie.en.srt", "movie.fr.srt"])
        XCTAssertEqual(found.map(\.language), ["en", "fr"])
        XCTAssertEqual(SubtitleFiles.language(in: ["forced", "pt-BR"]), "pt-BR")
        XCTAssertNil(SubtitleFiles.language(in: ["commentary", "xq"]))

        var options = Player.Options()
        options.volume = 0
        options.subtitleLanguages = ["fra"]
        let p = Player(url: try url("movie.mp4"), options: options)
        defer { p.close() }
        p.pause()
        p.open()
        for _ in 0..<500 where p.currentState != .paused { usleep(10_000) }
        XCTAssertEqual(p.subtitles.tracks.count, 2)
        XCTAssertEqual(p.subtitles.selectedTrack?.language, "fr", "fra and fr are the same language")
        // Latin-1 text has to come out as the same picture as its UTF-8 equivalent.
        XCTAssertEqual(p.subtitles.image(at: 1.5, geometry)?.pixels, try script("Ça va très bien").image(at: 1.5, geometry)?.pixels)
    }

    /// The line runs from 4 to 5.5 s, and the seek lands on the keyframe at 5 s.
    func testSubtitleThatBeganBeforeTheKeyframeIsShownAfterASeek() throws {
        var options = Player.Options()
        options.volume = 0
        options.startTime = 5.2 // as when resuming: nothing earlier has been read
        let p = Player(url: try url("subs.mkv"), options: options)
        defer { p.close() }
        p.open()
        for _ in 0..<500 where p.currentState != .playing { usleep(10_000) }
        p.selectSubtitle(1)
        for _ in 0..<200 where p.subtitles.image(at: 5.3, geometry) == nil { usleep(10_000) }
        XCTAssertNotNil(p.subtitles.image(at: 5.3, geometry))
        XCTAssertNil(p.subtitles.image(at: 5.6, geometry))
        for _ in 0..<20 { p.seek(to: .random(in: 0...9)) } // a newer seek ends the reading for an older one
        p.seek(to: 1.5)
        for _ in 0..<200 where p.subtitles.image(at: 1.5, geometry) == nil { usleep(10_000) }
        XCTAssertNotNil(p.subtitles.image(at: 1.5, geometry))
    }

    func testEmbeddedTracksSwitchDuringPlaybackWithoutARestart() throws {
        var options = Player.Options()
        options.volume = 0
        let p = Player(url: try url("subs.mkv"), options: options)
        defer { p.close() }
        p.open()
        for _ in 0..<500 where p.currentState != .playing { usleep(10_000) }
        XCTAssertNil(p.subtitles.selectedTrack, "no track is marked default or forced")
        for _ in 0..<300 where p.currentTime < 1.2 { usleep(10_000) }
        for id: Int32 in [1, 2, 3] {
            p.selectSubtitle(id)
            XCTAssertEqual(p.currentState, .playing)
            XCTAssertNotNil(p.subtitles.image(at: 1.5, geometry), "track \(id)")
        }
    }
}
