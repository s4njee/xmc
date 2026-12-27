import XCTest
@testable import XMCCore

/// Plays every clip in samples/media through the whole player: start, run, seek, run on, end.
class ConformanceTests: XCTestCase {
    private let media = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("samples/media")
    private static let broken: Set<String> = ["garbage.mp4"]
    /// Too little data to run for long, or a time line that cannot be known.
    private static let startOnly: Set<String> = ["truncated.mkv", "discontinuity.ts"]
    private static let notPlayable: Set<String> = ["srt"]

    private struct Outcome { let name: String; var problems: [String] = [] }

    private func wait(_ p: Player, _ seconds: Double = 15, until done: (Player.State) -> Bool) -> Player.State {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end { let s = p.currentState; if done(s) { return s }; usleep(5_000) }
        return p.currentState
    }

    private func play(_ file: URL) -> Outcome {
        var result = Outcome(name: file.lastPathComponent)
        var options = Player.Options()
        options.volume = 0
        let p = Player(url: file, options: options)
        defer { p.close() }
        p.open()
        let first = wait(p) { ![.idle, .opening, .seeking].contains($0) }
        if Self.broken.contains(result.name) {
            if case .failed = first {} else { result.problems.append("should have failed, is \(first)") }
            return result
        }
        guard first == .playing else { result.problems.append("did not start: \(first)"); return result }
        if Self.startOnly.contains(result.name) {
            if wait(p, until: { $0 == .ended }) != .ended { result.problems.append("never ended") }
            return result
        }
        let info = p.info!, start = p.clock.time(), began = Date()
        usleep(1_500_000)
        let ran = (p.clock.time() - start) / Date().timeIntervalSince(began)
        if abs(ran - 1) > 0.15 { result.problems.append(String(format: "ran at %.2fx", ran)) }
        guard info.duration > 0 else { result.problems.append("no duration"); return result }
        let target = info.duration * 0.6
        p.seek(to: target)
        let after = wait(p) { $0 == .playing || $0 == .ended }
        if after != .playing && after != .ended { result.problems.append("stuck after seeking: \(after)") }
        if info.video != nil, after == .playing {
            usleep(200_000)
            guard let shown = p.frames.peek()?.pts else { result.problems.append("no picture after seeking"); return result }
            if abs(shown - target) > 1.5 { result.problems.append(String(format: "picture at %.2f after seeking to %.2f", shown, target)) }
        }
        p.seek(to: max(0, info.duration - 0.7))
        let last = wait(p) { $0 == .ended }
        if last != .ended { result.problems.append("never ended: \(last) at \(p.currentTime) of \(info.duration)") }
        return result
    }

    func testEveryClipPlaysSeeksAndEnds() throws {
        let files = try FileManager.default.contentsOfDirectory(at: media, includingPropertiesForKeys: nil)
            .filter { !$0.lastPathComponent.hasPrefix(".") && !Self.notPlayable.contains($0.pathExtension) }.sorted { $0.path < $1.path }
        try XCTSkipIf(files.isEmpty, "run scripts/make-samples.sh")
        let lock = NSLock()
        var outcomes: [Outcome] = []
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 4
        for file in files { queue.addOperation { let o = self.play(file); lock.withLock { outcomes.append(o) } } }
        queue.waitUntilAllOperationsAreFinished()
        let bad = outcomes.filter { !$0.problems.isEmpty }.sorted { $0.name < $1.name }
        print("CONFORMANCE \(outcomes.count - bad.count) of \(outcomes.count) clips")
        for o in bad { XCTFail("\(o.name): \(o.problems.joined(separator: "; "))") }
    }

    func testClocksThatJumpInTheMiddleOfAFile() throws {
        let file = try MediaFile(url: media.appendingPathComponent("discontinuity.ts")), buffer = PacketBuffer()
        let video = try VideoDecoder(stream: file.videoStream!, startTime: file.startTime, info: file.info.video!)
        buffer.restart(Restart(generation: 0, audioStream: file.audioStream!.pointee.index))
        let thread = Thread { file.readAll(into: buffer) }
        thread.start()
        let drain = Thread { // keep the audio lane from holding everything back
            while case .packet(let p) = buffer.pop(.audio, generation: 0) { PacketBuffer.release(p) }
        }
        drain.start()
        var times = [Double]()
        loop: while true {
            switch buffer.pop(.video, generation: 0) {
            case .packet(let p): _ = video.decodeFrames(p) { times.append($0.pts); return true }; PacketBuffer.release(p)
            case .end: _ = video.decodeFrames(nil) { times.append($0.pts); return true }; break loop
            default: break loop
            }
        }
        buffer.abort()
        XCTAssertEqual(Double(times.count), 192, accuracy: 4) // two parts of 4 s at 24 fps
        for (a, b) in zip(times, times.dropFirst()) { XCTAssertEqual(b - a, 1.0 / 24, accuracy: 0.06) }
        XCTAssertEqual(try XCTUnwrap(times.last), 8, accuracy: 0.3)
    }

    /// Audio stops after 1 s and the buffer is too small to read on to the end of the file.
    func testPlaybackContinuesThroughAHoleInTheAudio() throws {
        var limits = PacketBuffer.Limits()
        limits.bytes = 200_000
        limits.hardBytes = 600_000
        var options = Player.Options()
        options.volume = 0
        let p = Player(url: media.appendingPathComponent("audio_hole.mkv"), options: options, limits: limits)
        defer { p.close() }
        p.open()
        XCTAssertEqual(wait(p) { $0 == .playing }, .playing)
        usleep(3_000_000)
        XCTAssertEqual(p.clock.time(), 3, accuracy: 0.4)
        XCTAssertEqual(p.currentState, .playing)
    }

    func testARecordingThatIsStillBeingWritten() throws {
        let whole = try Data(contentsOf: media.appendingPathComponent("mpeg2_1080i25.ts"))
        let copy = FileManager.default.temporaryDirectory.appendingPathComponent("xmc-\(UUID().uuidString).ts")
        defer { try? FileManager.default.removeItem(at: copy) }
        let part = whole.count / 5 // 2 of 10 seconds
        try whole.prefix(part).write(to: copy)
        let writer = Thread {
            guard let handle = try? FileHandle(forWritingTo: copy) else { return }
            _ = try? handle.seekToEnd()
            for i in 1..<3 { usleep(700_000); try? handle.write(contentsOf: whole[(part * i)..<(part * (i + 1))]) }
        }
        var options = Player.Options()
        options.volume = 0
        let p = Player(url: copy, options: options)
        defer { p.close() }
        p.open()
        writer.start()
        XCTAssertEqual(wait(p) { $0 == .playing }, .playing)
        XCTAssertEqual(wait(p, 12) { $0 == .ended }, .ended)
        XCTAssertEqual(p.currentTime, 6, accuracy: 0.5, "plays what was added after opening")
    }

    func testSeekingInAFileOver100GB() throws {
        let small = media.appendingPathComponent("h264_silent_50.mp4")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: small.path), "run scripts/make-samples.sh")
        // Sparse, and temporary: a careless copy of it could fill a disk.
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("xmc-huge-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: file) }
        let maker = Process()
        maker.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        maker.arguments = [media.appendingPathComponent("../../scripts/make-huge.py").standardizedFileURL.path, small.path, file.path]
        try maker.run()
        maker.waitUntilExit()
        XCTAssertGreaterThan(try XCTUnwrap(FileManager.default.attributesOfItem(atPath: file.path)[.size] as? UInt64), 100_000_000_000)
        var options = Player.Options()
        options.volume = 0
        let p = Player(url: file, options: options)
        defer { p.close() }
        p.open()
        for target in [9.0, 1, 5.5, 0] {
            XCTAssertEqual(wait(p) { $0 == .playing }, .playing)
            p.seek(to: target)
            usleep(20_000)
            XCTAssertEqual(wait(p) { $0 == .playing }, .playing)
            usleep(200_000)
            XCTAssertEqual(p.currentTime, target + 0.2, accuracy: 0.25)
        }
    }

    // MARK: Network

    private func server(_ arguments: [String], folder: String = ".") throws -> (port: Int, process: Process) {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = [media.appendingPathComponent("../../scripts/test-server.py").standardizedFileURL.path, media.appendingPathComponent(folder).standardizedFileURL.path] + arguments
        process.standardOutput = pipe
        try process.run()
        let line = String(data: pipe.fileHandleForReading.availableData, encoding: .utf8) ?? ""
        return (try XCTUnwrap(Int(line.trimmingCharacters(in: .whitespacesAndNewlines))), process)
    }

    private func remote(_ port: Int, _ name: String) -> Player {
        var options = Player.Options()
        options.volume = 0
        return Player(url: URL(string: "http://127.0.0.1:\(port)/\(name)")!, options: options)
    }

    func testNetworkPlaybackSurvivesDroppedConnections() throws {
        let (port, process) = try server(["--drop-after", "700000"])
        defer { process.terminate() }
        let p = remote(port, "h264_aac_24.mp4")
        defer { p.close() }
        p.open()
        XCTAssertEqual(wait(p) { $0 == .playing }, .playing)
        p.seek(to: 7)
        XCTAssertEqual(wait(p) { $0 == .playing }, .playing)
        XCTAssertEqual(wait(p) { $0 == .ended }, .ended)
        XCTAssertGreaterThan(p.currentTime, 9.8)
    }

    /// Not simply the end of the film: that would count as watched.
    func testALostServerIsAnErrorAndKeepsThePosition() throws {
        let normal = MediaFile.longestRetryDelay
        MediaFile.longestRetryDelay = 1
        defer { MediaFile.longestRetryDelay = normal }
        let (port, process) = try server(["--rate", "250000", "--quit-after", "3"])
        defer { process.terminate() }
        let p = remote(port, "av1_flac51_24.mkv")
        defer { p.close() }
        p.open()
        XCTAssertEqual(wait(p) { $0 == .playing }, .playing)
        let state = wait(p, 40) { if case .failed = $0 { return true }; return $0 == .ended }
        guard case .failed(let reason) = state else { return XCTFail("\(state)") }
        XCTAssertTrue(reason.contains("connection"), reason)
        XCTAssertGreaterThan(p.currentTime, 0.5)
        XCTAssertLessThan(p.currentTime, 9.5)
    }

    func testAServerThatCannotJumpIsExplained() throws {
        let (port, process) = try server(["--no-ranges"])
        defer { process.terminate() }
        let p = remote(port, "h264_aac_24.mp4") // its index is at the end
        defer { p.close() }
        p.open()
        let state = wait(p) { if case .failed = $0 { return true }; return $0 == .ended }
        guard case .failed(let reason) = state else { return XCTFail("\(state)") }
        XCTAssertTrue(reason.contains("jumping"), reason)
    }

    func testLiveStreamingPlaylists() throws {
        try XCTSkipUnless(FileManager.default.fileExists(atPath: media.appendingPathComponent("../hls/plain.m3u8").path), "run scripts/make-samples.sh")
        let (port, process) = try server([], folder: "../hls")
        defer { process.terminate() }
        for name in ["plain.m3u8", "secret.m3u8"] {
            let p = remote(port, name)
            defer { p.close() }
            p.open()
            XCTAssertEqual(wait(p) { $0 == .playing }, .playing, name)
            XCTAssertEqual(p.info?.duration ?? 0, 10, accuracy: 0.3)
            p.seek(to: 7.3)
            XCTAssertEqual(wait(p) { $0 == .playing }, .playing)
            XCTAssertEqual(p.currentTime, 7.3, accuracy: 0.3)
            XCTAssertEqual(wait(p) { $0 == .ended }, .ended)
        }
    }

    func testSlowNetworkBuffersAndContinues() throws {
        let (port, process) = try server(["--rate", "400000"]) // the clip needs about 600 kB/s
        defer { process.terminate() }
        let p = remote(port, "h264_aac_24.mp4")
        defer { p.close() }
        p.open()
        XCTAssertEqual(wait(p) { $0 == .playing }, .playing)
        XCTAssertEqual(wait(p) { $0 == .buffering }, .buffering)
        let stopped = p.currentTime
        usleep(200_000)
        XCTAssertEqual(p.currentTime, stopped, accuracy: 0.03, "the clock stands still while waiting")
        XCTAssertEqual(wait(p) { $0 == .playing }, .playing)
        usleep(300_000)
        XCTAssertGreaterThan(p.currentTime, stopped)
    }

    func testClosingWhileAServerDoesNotAnswer() throws {
        let (port, process) = try server(["--rate", "1"])
        defer { process.terminate() }
        let p = remote(port, "h264_aac_24.mp4")
        p.open()
        usleep(300_000)
        XCTAssertEqual(p.currentState, .opening) // and asking does not block
        let start = Date()
        p.close()
        XCTAssertLessThan(Date().timeIntervalSince(start), 1)
    }

    /// A whole long film at 4x speed, watching memory, sound and picture. Set XMC_SOAK to a file.
    func testWholeFilmKeepsMemoryAndSync() throws {
        guard let path = ProcessInfo.processInfo.environment["XMC_SOAK"] else { throw XCTSkip("XMC_SOAK is not set") }
        func footprint() -> Double {
            var info = task_vm_info_data_t(), count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / 4)
            withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { _ = task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) } }
            return Double(info.phys_footprint) / 1e6
        }
        var options = Player.Options()
        options.volume = 0
        let p = Player(url: URL(fileURLWithPath: path), options: options)
        defer { p.close() }
        p.open()
        XCTAssertEqual(wait(p) { $0 == .playing }, .playing)
        let speed = ProcessInfo.processInfo.environment["XMC_SOAK_SPEED"].flatMap(Double.init) ?? 4
        p.setSpeed(speed)
        usleep(10_000_000)
        let start = footprint(), began = Date(), from = p.clock.time()
        var most = start, worstPicture = 0.0, next = Date(), lastLoop = Date(), late = 0, total = 0
        let limit = ProcessInfo.processInfo.environment["XMC_SOAK_SECONDS"].flatMap(Double.init) ?? 14_400 / speed
        while p.currentState != .ended, Date().timeIntervalSince(began) < limit {
            let now = p.clock.time() // stand in for the display
            let pause = Date().timeIntervalSince(lastLoop) // this thread's own stalls are not the player's fault
            lastLoop = Date()
            if let due = p.frames.dequeue(at: now) {
                let behind = now - due.frame.pts
                worstPicture = max(worstPicture, behind)
                total += 1
                if behind > 0.1 * speed { // 100 ms of real time
                    late += 1
                    print(String(format: "SOAK late at %.1f s: picture %.0f ms behind, this thread paused %.0f ms, %d frames and %d packets queued", now, behind / speed * 1000, pause * 1000, p.queues.frames, p.queues.videoPackets))
                }
            }
            usleep(8000)
            if Date() > next {
                most = max(most, footprint()); next = Date().addingTimeInterval(120)
                print(String(format: "SOAK %.0f s of film, %.1f MB, underrun %d", now, footprint(), p.underrunFrames)); fflush(stdout)
            }
        }
        let real = Date().timeIntervalSince(began)
        print(String(format: "SOAK done: %.0f s of film in %.0f s, memory %.1f -> %.1f MB (most %.1f), picture late by at most %.0f ms, underrun %d, late %d of %d", p.currentTime - from, real, start, footprint(), most, worstPicture * 1000, p.underrunFrames, late, total))
        if ProcessInfo.processInfo.environment["XMC_SOAK_SECONDS"] == nil { XCTAssertEqual(p.currentState, .ended) }
        XCTAssertLessThan(most, start + 40)
    }
}
