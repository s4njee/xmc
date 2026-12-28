import CFFmpeg
import CoreVideo
import IOSurface
import XCTest
@testable import XMCCore

/// The service's code in this process: everything but the sandbox and the separate memory.
private final class Host: NSObject, NSXPCListenerDelegate {
    static let shared = Host()
    private let listener = NSXPCListener.anonymous()
    private let host: DecodingHost
    private let lock = NSLock()
    private var connections: [NSXPCConnection] = []
    let isolation: IsolatedDecoding
    var onIdle: () -> Void {
        get { host.onIdle }
        set { host.onIdle = newValue }
    }

    private override init() {
        host = DecodingHost(listener)
        isolation = IsolatedDecoding(listener.endpoint)
        super.init()
        listener.delegate = self
        host.run()
    }
    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        lock.withLock { connections.append(connection) }
        return host.listener(listener, shouldAcceptNewConnection: connection)
    }
    /// What the app sees when the service crashes. Returns how many connections there had been.
    @discardableResult func crash() -> Int {
        let all = lock.withLock { () -> [NSXPCConnection] in defer { connections = [] }; return connections }
        all.forEach { $0.invalidate() }
        return all.count
    }
}

// Everything that works in the app has to work through the service as well.
final class IsolatedPlayerTests: PlayerTests {
    override func setUp() { super.setUp(); IsolatedDecoding.standard = Host.shared.isolation }
    override func tearDown() { IsolatedDecoding.standard = nil; super.tearDown() }
}
final class IsolatedConformanceTests: ConformanceTests {
    override func setUp() { super.setUp(); IsolatedDecoding.standard = Host.shared.isolation }
    override func tearDown() { IsolatedDecoding.standard = nil; super.tearDown() }
}

/// Writes down everything a pipeline delivers.
private final class Recorder: PipelineClient, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var pictures: [String] = [], samples = Data(), problems: [String] = []
    private let limit: Int
    let videoDone = DispatchSemaphore(value: 0), audioDone = DispatchSemaphore(value: 0)
    init(limit: Int) { self.limit = limit }

    static func fingerprint(_ frame: VideoFrame) -> String {
        let buffer = frame.pixelBuffer
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        var hasher = Hasher()
        let format = CVPixelBufferGetPixelFormatType(buffer), planes = CVPixelBufferGetPlaneCount(buffer)
        let is16 = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0) >= CVPixelBufferGetWidth(buffer) * 2 && planes == 2
        for plane in 0..<max(1, planes) {
            let base = planes == 0 ? CVPixelBufferGetBaseAddress(buffer)! : CVPixelBufferGetBaseAddressOfPlane(buffer, plane)!
            let stride = planes == 0 ? CVPixelBufferGetBytesPerRow(buffer) : CVPixelBufferGetBytesPerRowOfPlane(buffer, plane)
            let width = planes == 0 ? CVPixelBufferGetWidth(buffer) * 4 : CVPixelBufferGetWidthOfPlane(buffer, plane) * (plane + 1) * (is16 ? 2 : 1)
            let height = planes == 0 ? CVPixelBufferGetHeight(buffer) : CVPixelBufferGetHeightOfPlane(buffer, plane)
            for y in 0..<height {
                hasher.combine(bytes: UnsafeRawBufferPointer(start: base + y * stride, count: width))
            }
        }
        let vision = frame.dolbyVision.map { withUnsafeBytes(of: $0) { Data($0).hashValue } }
        return "\(frame.pts) \(frame.duration) \(format) \(frame.width)x\(frame.height) \(frame.color) \(frame.pixelAspect) \(frame.rotation) \(frame.isMirrored) \(frame.peak) \(frame.isHardware) \(vision ?? 0) \(hasher.finalize())"
    }

    func video(_ frame: VideoFrame, decodeSeconds: Double, generation: Int) -> Bool {
        let line = Self.fingerprint(frame)
        return lock.withLock {
            guard pictures.count < limit else { return false }
            pictures.append(line)
            if pictures.count == limit { videoDone.signal() }
            return pictures.count < limit
        }
    }
    func audio(_ new: UnsafePointer<Float>, _ count: Int, generation: Int) -> Bool {
        lock.withLock { samples.append(UnsafeRawPointer(new).assumingMemoryBound(to: UInt8.self), count: count * 8) }
        return true
    }
    func videoEnded(generation: Int, error: MediaError?) {
        if let error { lock.withLock { problems.append(error.message) } }
        videoDone.signal()
    }
    func needsEarlierStart(generation: Int) {}
    func audioRestarted(_ request: Restart, silent: Bool) {}
    func audioEnded(generation: Int) { audioDone.signal() }
    func subtitlesChanged() {}
}

final class IsolationTests: XCTestCase {
    private let media = MediaTests.samples.appendingPathComponent("media")
    private var isolation: IsolatedDecoding { Host.shared.isolation }

    private func file(_ name: String) throws -> URL {
        let url = media.appendingPathComponent(name)
        try XCTSkipUnless(FileManager.default.fileExists(atPath: url.path), "Run scripts/make-samples.sh first")
        return url
    }

    private func record(_ url: URL, limit: Int, isolated: Bool) throws -> (Recorder, MediaInfo) {
        let recorder = Recorder(limit: limit), remote = RemoteSubtitles()
        let pipeline: MediaPipeline = isolated
            ? RemotePipeline(url: url, isolation: isolation, subtitles: remote, client: recorder, onLost: { _ in XCTFail("lost") })
            : LocalPipeline(source: MediaSource(url: url), subtitles: SubtitleStore(), client: recorder)
        var options = PipelineOptions()
        (options.channels, options.outputRate) = (2, 48_000)
        let opened = try pipeline.open(options)
        var restart = Restart(generation: 1)
        restart.audioStream = opened.audioStream
        pipeline.restart(restart)
        if opened.hasVideo, limit > 0 { XCTAssertEqual(recorder.videoDone.wait(timeout: .now() + 30), .success, url.lastPathComponent) }
        if opened.audioStream >= 0, limit == 0 { XCTAssertEqual(recorder.audioDone.wait(timeout: .now() + 30), .success, url.lastPathComponent) }
        pipeline.close()
        return (recorder, opened.info)
    }

    /// 8 and 10 bits, 4:2:0 to 4:4:4, RGB, HDR, rotation, sizes that are no multiple of 16.
    func testNothingIsLostOnTheWay() throws {
        for name in ["h264_aac_24.mp4", "hevc10_eac3_60.mkv", "h264_444_10.mkv", "hevc12_422.mkv", "ffv1_rgb.mkv", "rotated90.mp4",
                     "vp9_opus_odd_30.webm", "av1_flac51_24.mkv", "anamorphic.mpg"] {
            let url = try file(name)
            let (here, info) = try record(url, limit: .max, isolated: false), (there, info2) = try record(url, limit: .max, isolated: true)
            XCTAssertEqual(here.pictures.count, there.pictures.count, name)
            XCTAssertNil(zip(here.pictures, there.pictures).first { $0 != $1 }, name)
            XCTAssertEqual(here.problems, there.problems, name)
            XCTAssertEqual("\(info)", "\(info2)", name)
        }
    }

    /// Only files without pictures: here nothing slows the sound down, as a device would, so it
    /// overtakes the video decoder and gets its gaps filled with silence, each time differently.
    func testSoundArrivesUnchanged() throws {
        for name in ["song.mp3", "song.flac", "audio_only.m4a", "channels71.wav"] {
            let url = try file(name)
            let here = try record(url, limit: 0, isolated: false).0.samples, there = try record(url, limit: 0, isolated: true).0.samples
            XCTAssertGreaterThan(here.count, 100_000, name)
            XCTAssertEqual(here.count, there.count, name)
            XCTAssertTrue(here == there, name)
        }
    }

    func testDolbyVisionArrivesUnchanged() throws {
        guard let path = ProcessInfo.processInfo.environment["XMC_DV8_CLIP"] else { throw XCTSkip("XMC_DV8_CLIP is not set") }
        let url = URL(fileURLWithPath: path)
        let here = try record(url, limit: 30, isolated: false).0, there = try record(url, limit: 30, isolated: true).0
        XCTAssertEqual(here.pictures.count, 30)
        XCTAssertEqual(here.pictures, there.pictures)
        // The player uses the data only where the picture is wrong without it, unlike this film's.
        let file = try MediaFile(url: url), video = try VideoDecoder(stream: file.videoStream!, startTime: file.startTime, info: file.info.video!)
        video.appliesDolbyVision = true
        var seen = 0
        while seen < 10, let packet = av_packet_alloc() {
            defer { PacketBuffer.release(packet) }
            guard av_read_frame(file.context, packet) >= 0 else { break }
            guard packet.pointee.stream_index == file.videoStream!.pointee.index else { continue }
            _ = video.decodeFrames(packet) { frame in
                guard frame.dolbyVision != nil, let surface = CVPixelBufferGetIOSurface(frame.pixelBuffer)?.takeUnretainedValue() else { return true }
                let sent = Wire.decode(FrameDescription.self, Wire.encode(FrameDescription(frame)))?.frame(unsafeBitCast(surface, to: IOSurface.self))
                XCTAssertEqual(sent.map(Recorder.fingerprint), Recorder.fingerprint(frame))
                seen += 1
                return true
            }
        }
        XCTAssertGreaterThanOrEqual(seen, 10)
    }

    func testPreviewsAreTheSame() throws {
        let url = try file("h264_aac_24.mp4"), here = FrameGrabber(url: url), there = FrameGrabber(url: url, isolation: isolation)
        for time in [0.5, 3, 1.2] {
            let a = try XCTUnwrap(here.grab(time)), b = try XCTUnwrap(there.grab(time))
            XCTAssertEqual(Recorder.fingerprint(a), Recorder.fingerprint(b))
        }
        Host.shared.crash()
        _ = there.grab(1) // may fail, but the next one works again
        XCTAssertNotNil(there.grab(1))
    }

    private func wait(_ player: Player, _ seconds: Double = 15, _ done: (Player.State) -> Bool) -> Bool {
        let end = Date(timeIntervalSinceNow: seconds)
        while Date() < end { if done(player.currentState) { return true }; usleep(10_000) }
        return false
    }

    private func player(_ name: String) throws -> Player {
        var options = Player.Options()
        (options.volume, options.isolation) = (0, isolation)
        return Player(url: try file(name), options: options)
    }

    func testPlaybackContinuesAfterACrash() throws {
        let p = try player("h264_aac_24.mp4")
        defer { p.close() }
        p.open()
        XCTAssertTrue(wait(p) { $0 == .playing })
        _ = try p.subtitles.load(file: file("movie.en.srt"), language: "en")
        let track = try XCTUnwrap(p.subtitles.tracks.first)
        p.subtitles.select(track.id)
        usleep(1_000_000)
        let before = p.clock.time()
        XCTAssertGreaterThan(Host.shared.crash(), 0)
        XCTAssertTrue(wait(p) { $0 != .playing })
        XCTAssertTrue(wait(p) { $0 == .playing })
        XCTAssertEqual(p.clock.time(), before, accuracy: 0.6)
        usleep(500_000)
        XCTAssertGreaterThan(p.clock.time(), before + 0.2)
        // The subtitles the user had added and chosen are there again.
        XCTAssertEqual(p.subtitles.selectedTrack, track)
        // Again so soon: it is this file.
        Host.shared.crash()
        XCTAssertTrue(wait(p) { if case .failed = $0 { return true }; return false })
    }

    func testACrashWhilePausedKeepsThePictureAndSeeks() throws {
        let p = try player("h264_aac_24.mp4")
        defer { p.close() }
        p.open()
        XCTAssertTrue(wait(p) { $0 == .playing })
        p.pause()
        XCTAssertTrue(wait(p) { $0 == .paused })
        Host.shared.crash()
        p.seek(to: 3, exact: true) // while it recovers
        XCTAssertTrue(wait(p) { $0 == .paused && abs(p.currentTime - 3) < 0.05 })
        usleep(300_000)
        XCTAssertEqual(p.currentState, .paused)
        p.play()
        XCTAssertTrue(wait(p) { $0 == .playing })
    }

    func testCrashesAtAnyMomentNeverHang() throws {
        for delay in stride(from: 0, through: 200_000, by: 20_000) {
            let p = try player("av1_flac51_24.mkv")
            p.open()
            usleep(UInt32(delay))
            Host.shared.crash()
            XCTAssertTrue(wait(p) { if case .failed = $0 { return true }; return $0 == .playing }, "\(delay)")
            Host.shared.crash()
            let start = Date()
            p.close()
            XCTAssertLessThan(Date().timeIntervalSince(start), 3)
        }
    }

    /// The loss can be noticed before the player hears that the file is open.
    func testACrashRightAfterOpeningIsNotMissed() throws {
        for again in [false, true] {
            for _ in 0..<15 {
                let p = try player("h264_aac_24.mp4")
                defer { RemotePipeline.didOpen = {}; p.close() }
                if again {
                    p.open()
                    XCTAssertTrue(wait(p) { $0 == .playing })
                }
                var crashed = false
                RemotePipeline.didOpen = {
                    if crashed { return }
                    crashed = true
                    Host.shared.crash()
                    usleep(20_000)
                }
                if again { Host.shared.crash() } else { p.open() }
                usleep(100_000)
                XCTAssertTrue(wait(p, 5) { $0 == .playing }, "again: \(again)")
                XCTAssertTrue(crashed)
                let now = p.clock.time()
                usleep(200_000)
                guard p.clock.time() > now else { return XCTFail("stands still, again: \(again)") }
            }
        }
    }

    /// The service ends itself then. Previews alone must not keep it for the next film.
    func testTheServiceIsDoneWhenItsFilmCloses() throws {
        let done = DispatchSemaphore(value: 0)
        Host.shared.onIdle = { done.signal() }
        defer { Host.shared.onIdle = {} }
        let p = try player("h264_aac_24.mp4"), previews = FrameGrabber(url: p.url, isolation: isolation)
        p.open()
        XCTAssertTrue(wait(p) { $0 == .playing })
        XCTAssertNotNil(previews.grab(1))
        XCTAssertEqual(done.wait(timeout: .now()), .timedOut)
        p.close()
        XCTAssertEqual(done.wait(timeout: .now()), .success, "before `close` returns")
    }

    func testSubtitlesLookTheSame() throws {
        let geometry = SubtitleGeometry(viewWidth: 1280, viewHeight: 720, videoX: 0, videoY: 0, videoWidth: 1280, videoHeight: 720, sourceWidth: 1280, sourceHeight: 720)
        let p = try player("movie.mp4"), here = SubtitleStore(), srt = try file("movie.en.srt")
        defer { p.close() }
        p.open()
        XCTAssertTrue(wait(p) { $0 == .playing })
        here.select(try here.load(file: srt, language: nil).id)
        p.subtitles.select(try p.subtitles.load(file: srt, language: nil).id)
        XCTAssertEqual(p.subtitles.selectedTrack?.file, srt)
        var seen = 0
        for style in [SubtitleStyle(), { var s = SubtitleStyle(); s.scale = 1.5; return s }()] {
            (here.style, p.subtitles.style) = (style, style)
            for time in stride(from: 0.0, to: 8, by: 0.5) {
                let a = here.image(at: time, geometry)
                _ = p.subtitles.image(at: time, geometry)
                usleep(100_000) // a late one is there by now
                let b = p.subtitles.image(at: time, geometry)
                XCTAssertEqual(a?.pixels, b?.pixels, "\(time)")
                XCTAssertEqual([a?.x, a?.y, a?.displayWidth, a?.displayHeight], [b?.x, b?.y, b?.displayWidth, b?.displayHeight])
                seen += a == nil ? 0 : 1
            }
        }
        XCTAssertGreaterThan(seen, 4)
    }

    /// A service taken over by a file can send anything.
    func testForgedPicturesAreRefused() throws {
        func surface(_ width: Int, _ height: Int, _ format: OSType) -> IOSurface {
            IOSurface(properties: [.width: width, .height: height, .bytesPerElement: 4, .pixelFormat: format])!
        }
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, 64, 64, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
        let pixels = try XCTUnwrap(buffer)
        let real = unsafeBitCast(try XCTUnwrap(CVPixelBufferGetIOSurface(pixels)?.takeUnretainedValue()), to: IOSurface.self)
        let good = FrameDescription(VideoFrame(pixelBuffer: pixels, pts: 0, duration: 0.04, color: ColorInfo(), pixelAspect: 1, isHardware: false))
        XCTAssertNotNil(good.frame(real))
        func refuse(_ line: UInt = #line, _ change: (inout FrameDescription) -> Void) {
            var bad = good
            change(&bad)
            XCTAssertNil(bad.frame(real), line: line)
        }
        refuse { $0.width = 1 << 30 }
        refuse { $0.height = -64 }
        refuse { $0.pts = .nan }
        refuse { $0.duration = -.infinity }
        refuse { $0.peak = 0 }
        refuse { $0.rotation = 45 }
        refuse { $0.pixelAspect = 0 }
        refuse { $0.color.bitDepth = 200 }
        refuse { $0.color.isRGB = true }
        refuse { $0.dolbyVision = Data(count: 3) }
        refuse { $0.dolbyVision = Data(repeating: 0xFF, count: MemoryLayout<XMCDolbyVision>.size) }
        XCTAssertNil(good.frame(surface(64, 64, kCVPixelFormatType_32BGRA)))
        XCTAssertNil(good.frame(surface(64, 64, 0x3132_3334)))
        XCTAssertNil(Wire.decode(FrameDescription.self, Data([1, 2, 3])))
    }
}
