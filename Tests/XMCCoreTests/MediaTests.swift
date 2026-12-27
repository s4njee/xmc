import CAudioRing
import AVFoundation
import CoreVideo
import VideoToolbox
import XCTest
@testable import XMCCore

/// Decodes the generated corpus (scripts/make-samples.sh) without a window or audio device.
final class MediaTests: XCTestCase {
    struct Sample: Decodable {
        let file: String
        let width, height, fps, frames, bitDepth: Int
        let audio, sync: Bool
    }

    static let samples = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appendingPathComponent("../../samples").standardized

    private func url(_ name: String) throws -> URL {
        let url = Self.samples.appendingPathComponent("media/\(name)")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: url.path), "Run scripts/make-samples.sh first")
        return url
    }

    /// Runs the real demuxer against the real packet buffer, decoding one stream.
    private func demux(_ file: MediaFile, _ kind: MediaKind, _ body: (Packet?) -> Bool) {
        let packets = PacketBuffer()
        packets.restart(Restart(generation: 0, audioStream: kind == .audio ? file.audioStream!.pointee.index : -1))
        let group = DispatchGroup()
        DispatchQueue.global().async(group: group) { file.readAll(into: packets) }
        if kind == .audio && file.videoStream != nil {
            DispatchQueue.global().async(group: group) {
                while case .packet(let p) = packets.pop(.video, generation: 0) { PacketBuffer.release(p) }
            }
        }
        reading: while true {
            switch packets.pop(kind, generation: 0) {
            case .packet(let packet):
                let more = body(packet)
                PacketBuffer.release(packet)
                if !more { break reading }
            case .end: _ = body(nil); break reading
            case .starving: continue
            case .restart, .aborted: XCTFail("unexpected event"); break reading
            }
        }
        packets.abort()
        group.wait()
    }

    /// Mean luma of a sparse grid, 0...1.
    private func brightness(_ frame: VideoFrame) -> Double {
        let b = frame.pixelBuffer
        CVPixelBufferLockBaseAddress(b, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(b, .readOnly) }
        let base = CVPixelBufferGetBaseAddressOfPlane(b, 0)!, stride = CVPixelBufferGetBytesPerRowOfPlane(b, 0)
        var sum = 0.0, n = 0.0
        for y in Swift.stride(from: 0, to: frame.height, by: 37) {
            for x in Swift.stride(from: 0, to: frame.width, by: 41) {
                sum += frame.color.bitDepth > 8
                    ? Double(base.load(fromByteOffset: y * stride + x * 2, as: UInt16.self)) / 65535
                    : Double(base.load(fromByteOffset: y * stride + x, as: UInt8.self)) / 255
                n += 1
            }
        }
        return sum / n
    }

    private func checkSample(_ name: String, hardware: Bool = false) throws {
        let all = try JSONDecoder().decode([Sample].self, from: Data(contentsOf: Self.samples.appendingPathComponent("manifest.json")))
        let sample = try XCTUnwrap(all.first { $0.file == name })
        let path = try url(name)

        var file = try MediaFile(url: path)
        let info = try XCTUnwrap(file.info.video)
        XCTAssertEqual([info.width, info.height], [sample.width, sample.height])
        XCTAssertEqual(info.frameRate, Double(sample.fps), accuracy: 0.01)
        XCTAssertEqual(file.info.audio != nil, sample.audio)

        let video = try VideoDecoder(stream: file.videoStream!, startTime: file.startTime, info: info, hardware: hardware)
        var count = 0, last = -1.0, flashes = [Double]()
        demux(file, .video) { packet in
            video.decodeFrames(packet) { frame in
                XCTAssertEqual([frame.width, frame.height, frame.color.bitDepth], [sample.width, sample.height, sample.bitDepth])
                XCTAssertNotNil(CVPixelBufferGetIOSurface(frame.pixelBuffer))
                XCTAssertEqual(frame.isHardware, hardware)
                XCTAssertGreaterThan(frame.pts, last)
                last = frame.pts
                count += 1
                if self.brightness(frame) > 0.85 { flashes.append(frame.pts) }
                return true
            }
        }
        XCTAssertEqual(count, sample.frames)
        XCTAssertEqual(video.errorCount, 0)
        XCTAssertEqual(flashes.count, 10)
        for (second, pts) in flashes.enumerated() { XCTAssertEqual(pts, Double(second), accuracy: 0.002) }

        guard sample.audio, !hardware else { return }
        file = try MediaFile(url: path)
        let rate = 48_000
        let audio = try AudioDecoder(stream: file.audioStream!, startTime: file.startTime, outputRate: rate)
        audio.restart(at: 0)
        var position = 0, lastLoud = -rate, beeps = [Double]()
        demux(file, .audio) { packet in
            audio.decodeSamples(packet) { data, frames in
                for i in 0..<frames where abs(data[i * 2]) > 0.1 {
                    // Gaps over a quarter second separate one beep from the next.
                    if position + i - lastLoud > rate / 4 { beeps.append(Double(position + i) / Double(rate)) }
                    lastLoud = position + i
                }
                position += frames
                return true
            }
        }
        // Each beep lands within 5 ms of the flash of the same second (codecs smear the onset slightly).
        XCTAssertFalse(beeps.isEmpty)
        for beep in beeps { XCTAssertEqual(beep, beep.rounded(), accuracy: 0.005, "beeps: \(beeps)") }
    }

    func testH264() throws { try checkSample("h264_aac_24.mp4") }
    func testHEVC10bit4K() throws { try checkSample("hevc10_eac3_60.mkv") }
    func testProRes422() throws { try checkSample("prores422_pcm_25.mov") }
    func testVP9OddSize() throws { try checkSample("vp9_opus_odd_30.webm") }
    func testAV1Surround() throws { try checkSample("av1_flac51_24.mkv") }
    func testNoAudioTrack() throws { try checkSample("h264_silent_50.mp4") }
    func testAudioShorterThanVideo() throws { try checkSample("short_audio.mp4") }
    func testAudioStartingLate() throws { try checkSample("late_audio.mkv") }

    // Every Apple Silicon Mac decodes these four in hardware (ProRes from M1 Pro up).
    func testHardwareH264() throws { try checkSample("h264_aac_24.mp4", hardware: true) }
    func testHardwareHEVC10bit4K() throws { try checkSample("hevc10_eac3_60.mkv", hardware: true) }
    func testHardwareProRes422() throws {
        try XCTSkipUnless(VTIsHardwareDecodeSupported(kCMVideoCodecType_AppleProRes422))
        try checkSample("prores422_pcm_25.mov", hardware: true)
    }

    func testUnsupportedCodecFallsBackToSoftware() throws {
        try XCTSkipIf(VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1), "This Mac decodes AV1 in hardware")
        let file = try MediaFile(url: url("av1_flac51_24.mkv"))
        let video = try VideoDecoder(stream: file.videoStream!, startTime: file.startTime, info: file.info.video!, hardware: true)
        var count = 0
        demux(file, .video) { video.decodeFrames($0) { XCTAssertFalse($0.isHardware); count += 1; return true } }
        XCTAssertEqual(count, 240)
    }

    func testHardwareFailingMidStreamLosesNoFrames() throws {
        // Packet 251 is just after a keyframe (x264 places them every 250 frames).
        for failAt in [1, 100, 251, 299] {
            let file = try MediaFile(url: url("short_audio.mp4"))
            let video = try VideoDecoder(stream: file.videoStream!, startTime: file.startTime, info: file.info.video!, hardware: true)
            var packets = 0, times = [Double](), software = 0
            demux(file, .video) { packet in
                packets += 1
                if packets == failAt { video.simulateHardwareFailure = true }
                return video.decodeFrames(packet) { frame in
                    times.append(frame.pts)
                    if !frame.isHardware { software += 1 }
                    return true
                }
            }
            XCTAssertTrue(video.fellBack, "failing at \(failAt)")
            XCTAssertGreaterThan(software, 0)
            XCTAssertEqual(times.count, 300, "failing at \(failAt)")
            for (i, t) in times.enumerated() { XCTAssertEqual(t, Double(i) / 30, accuracy: 0.001) }
        }
    }

    /// Each speaker gets its own channel: 7.1 tones of 200, 300 ... 900 Hz, through the decoder,
    /// the ring and the audio engine.
    func testMultichannelAudioReachesTheRightSpeakers() throws {
        for (channels, speed) in [(8, 1.0), (8, 1.5), (6, 1.0)] {
            let file = try MediaFile(url: url("channels71.wav")), rate = 48_000
            let output = try XCTUnwrap(AudioOutput(sampleRate: rate, channels: channels, volume: 1, offline: true, onLatency: { _ in }))
            let audio = try AudioDecoder(stream: file.audioStream!, startTime: file.startTime, outputRate: rate, channels: channels)
            audio.restart(at: 0)
            let tempo = Tempo(rate: rate, channels: channels, speed: speed)
            xmc_ring_reset(output.ring.raw, 0, 1)
            func write(_ data: UnsafePointer<Float>, _ n: Int) -> Bool { Int(xmc_ring_write(output.ring.raw, data, Int32(n))) == n }
            demux(file, .audio) { packet in
                audio.decodeSamples(packet) { data, n in tempo.map { $0.process(data, n, output: write) } ?? write(data, n) }
            }
            try output.engine.start()
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: output.engine.manualRenderingFormat, frameCapacity: 4096))
            for _ in 0..<3 { XCTAssertEqual(try output.engine.renderOffline(4096, to: buffer), .success) }
            // Strength of each tone in each channel.
            func level(_ channel: Int, _ hz: Double) -> Double {
                var re = 0.0, im = 0.0
                for i in 0..<3840 { // whole periods of every tone
                    let v = Double(buffer.floatChannelData![channel][i]), a = 2 * .pi * hz * Double(i) / Double(rate)
                    re += v * cos(a); im += v * sin(a)
                }
                return 2 / 3840 * (re * re + im * im).squareRoot()
            }
            for channel in 0..<channels {
                let levels = (0..<8).map { level(channel, 200 + 100 * Double($0)) }
                XCTAssertEqual(levels.firstIndex(of: levels.max()!), channel, "\(channels) ch at \(speed)x: \(levels)")
                if channels == 8 { XCTAssertEqual(levels[channel], 0.1, accuracy: 0.02) }
            }
        }
    }

    func testInterlacedVideoComesOutAtFieldRateWithoutCombing() throws {
        for hardware in [false, true] {
            let file = try MediaFile(url: url("mpeg2_1080i25.ts"))
            let video = try VideoDecoder(stream: file.videoStream!, startTime: file.startTime, info: file.info.video!, hardware: hardware)
            var times = [Double](), combed = 0
            demux(file, .video) { packet in
                video.decodeFrames(packet) { frame in
                    times.append(frame.pts)
                    if self.isCombed(frame) { combed += 1 }
                    return true
                }
            }
            XCTAssertEqual(Double(times.count), 500, accuracy: 4) // 25 frames, 50 fields a second
            for (a, b) in zip(times, times.dropFirst()) { XCTAssertEqual(b - a, 0.02, accuracy: 0.002) }
            XCTAssertLessThan(combed, 10)
        }
    }

    /// Combing makes neighbouring lines differ far more than lines two apart.
    private func isCombed(_ frame: VideoFrame) -> Bool {
        let b = frame.pixelBuffer
        CVPixelBufferLockBaseAddress(b, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(b, .readOnly) }
        let base = CVPixelBufferGetBaseAddressOfPlane(b, 0)!.assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRowOfPlane(b, 0)
        var near = 0, far = 0
        for y in Swift.stride(from: 100, to: frame.height - 100, by: 7) {
            for x in Swift.stride(from: 100, to: frame.width - 100, by: 11) {
                let v = Int(base[y * stride + x])
                near += abs(v - Int(base[(y + 1) * stride + x]))
                far += abs(v - Int(base[(y + 2) * stride + x]))
            }
        }
        return near > far * 3 / 2 + 1000
    }

    func testChaptersAndTitle() throws {
        let info = try MediaFile(url: url("chapters.mkv")).info
        XCTAssertEqual(info.title, "Chapter test")
        XCTAssertEqual(info.chapters, [.init(start: 0, title: "Opening"), .init(start: 4, title: "Ending")])
    }

    /// Previews must appear within 150 ms once the file is open. Timing is not checked on GitHub:
    /// its virtual Macs take 2 seconds for each VP9 preview, for a reason we have not found.
    func testPreviewFramesAreFastAndNearTheRequestedTime() throws {
        let limit = ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == nil ? 0.15 : 10
        for (name, keyframeDistance) in [("hevc10_eac3_60.mkv", 4.5), ("vp9_opus_odd_30.webm", 9), ("h264_aac_24.mp4", 8.1), ("av1_flac51_24.mkv", 7)] {
            let grabber = FrameGrabber(url: try url(name))
            _ = grabber.grab(0)
            for time in [9.0, 1.0, 5.0] {
                let start = Date(), frame = try XCTUnwrap(grabber.grab(time), "\(name) at \(time)")
                XCTAssertLessThan(Date().timeIntervalSince(start), limit, "\(name) at \(time)")
                XCTAssertLessThanOrEqual(frame.pts, time + 0.05)
                XCTAssertGreaterThan(frame.pts, time - keyframeDistance)
            }
        }
    }

    func testRotationIsReadFromTheFile() throws {
        let video = try XCTUnwrap(MediaFile(url: url("rotated90.mp4")).info.video)
        XCTAssertEqual(video.rotation, 90)
        XCTAssertFalse(video.isMirrored)
        XCTAssertEqual(video.displaySize.width, 720)
        XCTAssertEqual(video.displaySize.height, 1280)
    }

    /// Beep times, in media seconds, when audio starts at `start` and runs at `speed`.
    private func beeps(_ name: String, from start: Double, speed: Double) throws -> [Double] {
        let file = try MediaFile(url: url(name)), rate = 48_000
        let audio = try AudioDecoder(stream: file.audioStream!, startTime: file.startTime, outputRate: rate)
        audio.restart(at: start)
        let tempo = Tempo(rate: rate, speed: speed)
        var position = 0, lastLoud = -rate, found = [Double]()
        func scan(_ data: UnsafePointer<Float>, _ frames: Int) -> Bool {
            for i in 0..<frames where abs(data[i * 2]) > 0.1 {
                if position + i - lastLoud > rate / 10 { found.append(start + Double(position + i) / Double(rate) * speed) }
                lastLoud = position + i
            }
            position += frames
            return true
        }
        demux(file, .audio) { packet in
            let more = audio.decodeSamples(packet) { data, n in tempo.map { $0.process(data, n, output: scan) } ?? scan(data, n) }
            if packet == nil { _ = tempo?.process(nil, 0, output: scan) }
            return more
        }
        return found
    }

    func testAudioStartsExactlyAtTheSeekPosition() throws {
        for name in ["h264_aac_24.mp4", "hevc10_eac3_60.mkv", "vp9_opus_odd_30.webm", "late_audio.mkv"] {
            for start in [0.5, 2.7, 6.313] {
                let found = try beeps(name, from: start, speed: 1)
                XCTAssertGreaterThan(found.count, 2)
                for beep in found { XCTAssertEqual(beep, beep.rounded(), accuracy: 0.005, "\(name) from \(start): \(found)") }
            }
        }
    }

    func testAudioStaysInTimeAtEverySpeed() throws {
        for speed in [0.25, 0.5, 0.75, 1.25, 1.5, 2, 3, 4] {
            let found = try beeps("h264_aac_24.mp4", from: 0.5, speed: speed)
            XCTAssertEqual(found.count, 9, "\(speed)x: \(found)")
            for beep in found {
                // Within 45 ms as heard, or within one 24 fps frame when slow motion stretches everything.
                let error = abs(beep - beep.rounded())
                XCTAssertTrue(error / speed < 0.045 || error < 1.0 / 24, "\(speed)x: \(found)")
            }
        }
    }

    func testAudioOnlyFile() throws {
        let file = try MediaFile(url: url("audio_only.m4a"))
        XCTAssertNil(file.info.video)
        XCTAssertEqual(file.info.audio?.codec, "aac")
    }

    func testGarbageFailsToOpen() throws {
        let path = try url("garbage.mp4")
        XCTAssertThrowsError(try MediaFile(url: path))
        XCTAssertThrowsError(try MediaFile(url: path.appendingPathExtension("missing")))
    }

    func testTruncatedFilePlaysWhatIsThere() throws {
        let file = try MediaFile(url: url("truncated.mkv"))
        let video = try VideoDecoder(stream: file.videoStream!, startTime: file.startTime, info: file.info.video!)
        var count = 0
        demux(file, .video) { video.decodeFrames($0) { _ in count += 1; return true } }
        XCTAssertGreaterThan(count, 5)
        XCTAssertLessThan(count, 240)
    }
}
