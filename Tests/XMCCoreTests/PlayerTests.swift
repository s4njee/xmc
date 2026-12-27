import XCTest
@testable import XMCCore

/// The whole player, muted and without a window. Uses the audio device when there is one.
final class PlayerTests: XCTestCase {
    private func player(_ name: String) throws -> Player {
        let url = MediaTests.samples.appendingPathComponent("media/\(name)")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: url.path), "Run scripts/make-samples.sh first")
        var options = Player.Options()
        options.volume = 0
        return Player(url: url, options: options)
    }

    private func wait(for player: Player, seconds: Double = 20, until done: (Player.State) -> Bool) -> Player.State {
        let deadline = Date(timeIntervalSinceNow: seconds)
        while Date() < deadline {
            let state = player.currentState
            if done(state) { return state }
            usleep(10_000)
        }
        return player.currentState
    }

    func testPlayPauseResumeClose() throws {
        for name in ["h264_aac_24.mp4", "h264_silent_50.mp4"] {
            let p = try player(name)
            p.open()
            XCTAssertEqual(wait(for: p) { $0 == .playing }, .playing, name)
            usleep(700_000)
            p.pause()
            XCTAssertEqual(p.currentState, .paused)
            usleep(150_000) // audio already handed to the device plays out
            let held = p.clock.time()
            XCTAssertGreaterThan(held, 0.2, name)
            usleep(300_000)
            XCTAssertEqual(p.clock.time(), held, accuracy: 0.001, name)
            p.play()
            usleep(700_000)
            XCTAssertGreaterThan(p.clock.time(), held + 0.2, name)
            XCTAssertLessThan(p.clock.time(), held + 1.5, name)
            p.close()
        }
    }

    /// Nothing displays the frames here, so this also covers a hidden window.
    func testPlaysToTheEndWithNobodyDisplaying() throws {
        let p = try player("short_audio.mp4")
        p.open()
        XCTAssertEqual(wait(for: p, seconds: 30) { $0 == .ended }, .ended)
        XCTAssertEqual(p.clock.time(), 10, accuracy: 0.5)
        p.close()
    }

    func testBadFileFailsWithAMessage() throws {
        let p = try player("garbage.mp4")
        p.open()
        guard case .failed(let message) = wait(for: p, until: { if case .failed = $0 { true } else { false } }) else {
            return XCTFail("expected a failure")
        }
        XCTAssertTrue(message.contains("garbage.mp4"), message)
        p.close()
    }

    func testClosingAtAnyMomentDoesNotHang() throws {
        for delay in [0, 1_000, 20_000, 100_000, 400_000] as [UInt32] {
            let p = try player("hevc10_eac3_60.mkv")
            p.open()
            usleep(delay)
            p.close()
        }
    }

    // MARK: Seeking

    /// Opens paused, with the first frame ready.
    private func pausedPlayer(_ name: String) throws -> Player {
        let p = try player(name)
        p.pause()
        p.open()
        XCTAssertEqual(wait(for: p) { $0 == .paused }, .paused, name)
        return p
    }

    private func settle(_ p: Player) {
        XCTAssertEqual(wait(for: p) { $0 != .seeking }, .paused)
    }

    private func checkRandomSeeks(_ name: String, fps: Double, count: Int) throws {
        let p = try pausedPlayer(name)
        defer { p.close() }
        var random = SystemRandomNumberGenerator()
        for _ in 0..<count {
            let index = Int.random(in: 0..<Int(10 * fps), using: &random)
            let target = (Double(index) + Double.random(in: 0.1...0.9, using: &random)) / fps
            p.seek(to: target)
            settle(p)
            let shown = try XCTUnwrap(p.frames.peek()?.pts, "no picture after seeking to \(target)")
            XCTAssertEqual(shown, Double(index) / fps, accuracy: 0.0015, "\(name) seeking to \(target)")
        }
    }

    func testRandomSeeksLandOnTheExactFrameMP4() throws { try checkRandomSeeks("h264_aac_24.mp4", fps: 24, count: 40) }
    func testRandomSeeksLandOnTheExactFrameMKV() throws { try checkRandomSeeks("av1_flac51_24.mkv", fps: 24, count: 30) }
    func testRandomSeeksLandOnTheExactFrameWebM() throws { try checkRandomSeeks("vp9_opus_odd_30.webm", fps: 30, count: 30) }

    func testSeekStormWhilePlayingKeepsWorking() throws {
        let p = try player("h264_aac_24.mp4")
        defer { p.close() }
        p.open()
        XCTAssertEqual(wait(for: p) { $0 == .playing }, .playing)
        for i in 0..<60 {
            p.seek(to: Double.random(in: 0...9), exact: i % 3 == 0)
            usleep(UInt32.random(in: 0...40_000))
        }
        p.seek(to: 3)
        XCTAssertEqual(wait(for: p) { $0 == .playing }, .playing)
        usleep(500_000)
        XCTAssertEqual(p.clock.time(), 3.5, accuracy: 0.35)
    }

    func testFrameSteppingVisitsEveryNeighbour() throws {
        let p = try pausedPlayer("h264_aac_24.mp4")
        defer { p.close() }
        p.seek(to: 5.01)
        settle(p)
        // No renderer here, so ask the clock what a renderer would show.
        func at(_ frame: Int) { XCTAssertEqual(p.currentTime, Double(frame) / 24, accuracy: 0.0015) }
        func shown() -> Double? { p.frames.dequeue(at: p.clock.time() + 0.0005)?.frame.pts }
        XCTAssertEqual(try XCTUnwrap(shown()), 5, accuracy: 0.001)
        for i in 1...12 {
            p.step(forward: true)
            for _ in 0..<200 where p.currentTime < Double(120 + i) / 24 - 0.001 { usleep(5_000) }
            at(120 + i)
            XCTAssertEqual(try XCTUnwrap(shown()), Double(120 + i) / 24, accuracy: 0.001)
        }
        for i in 1...7 {
            p.step(forward: false)
            XCTAssertEqual(p.currentState, .seeking)
            settle(p)
            XCTAssertEqual(try XCTUnwrap(shown()), Double(132 - i) / 24, accuracy: 0.001)
        }
        // A burst of key presses, faster than anything is drawn or decoded: +12 -3 = +9.
        for _ in 0..<12 { p.step(forward: true) }
        for _ in 0..<3 { p.step(forward: false) }
        for _ in 0..<400 where abs(p.currentTime - 134.0 / 24) > 0.0015 || p.currentState != .paused { usleep(10_000) }
        at(134)
        p.play() // audio has to catch up with the stepped picture first
        XCTAssertEqual(wait(for: p) { $0 == .playing }, .playing)
        usleep(400_000)
        XCTAssertEqual(p.clock.time(), 134.0 / 24 + 0.4, accuracy: 0.3)
    }

    func testSpeed() throws {
        let p = try player("h264_aac_24.mp4")
        defer { p.close() }
        p.setSpeed(2)
        p.open()
        XCTAssertEqual(wait(for: p) { $0 == .playing }, .playing)
        usleep(400_000)
        let a = p.clock.time(), start = Date()
        usleep(1_200_000)
        XCTAssertEqual((p.clock.time() - a) / Date().timeIntervalSince(start), 2, accuracy: 0.1)
        p.setSpeed(0.5)
        XCTAssertEqual(wait(for: p) { $0 == .playing }, .playing)
        usleep(400_000)
        let b = p.clock.time(), again = Date()
        XCTAssertGreaterThan(b, a + 2) // changing speed keeps the position
        usleep(1_200_000)
        XCTAssertEqual((p.clock.time() - b) / Date().timeIntervalSince(again), 0.5, accuracy: 0.05)
    }

    func testSwitchingAudioTracksIsFastAndKeepsThePosition() throws {
        let p = try player("two_tracks.mkv")
        defer { p.close() }
        p.open()
        XCTAssertEqual(wait(for: p) { $0 == .playing }, .playing)
        let tracks = try XCTUnwrap(p.info?.tracks(.audio))
        XCTAssertEqual(tracks.map(\.language), ["eng", "fre"])
        usleep(700_000)
        for track in [tracks[1].id, nil, tracks[0].id] {
            let before = p.clock.time(), start = Date()
            p.selectAudio(track)
            XCTAssertEqual(p.currentState, .seeking)
            XCTAssertEqual(wait(for: p) { $0 == .playing }, .playing)
            XCTAssertLessThan(Date().timeIntervalSince(start), 0.5)
            XCTAssertEqual(p.audioTrack, track)
            usleep(300_000)
            let now = p.clock.time()
            XCTAssertGreaterThan(now, before)
            XCTAssertLessThan(now, before + Date().timeIntervalSince(start) + 0.05)
        }
    }

    func testPlaybackSurvivesADeviceChange() throws {
        let p = try player("h264_aac_24.mp4")
        defer { p.close() }
        p.open()
        XCTAssertEqual(wait(for: p) { $0 == .playing }, .playing)
        usleep(500_000)
        for _ in 0..<3 {
            let before = p.clock.time(), start = Date()
            p.simulateDeviceChange()
            usleep(1_000_000)
            // Still running, and at most the restart itself was lost.
            let moved = p.clock.time() - before, passed = Date().timeIntervalSince(start)
            XCTAssertGreaterThan(moved, passed - 0.5)
            XCTAssertLessThan(moved, passed + 0.05)
            let a = p.clock.time()
            usleep(200_000)
            XCTAssertEqual(p.clock.time() - a, 0.2, accuracy: 0.05)
        }
        XCTAssertEqual(p.currentState, .playing)
    }

    func testSeekingToTheEndAndPlayingAgain() throws {
        let p = try player("h264_silent_50.mp4")
        defer { p.close() }
        p.open()
        XCTAssertEqual(wait(for: p) { $0 == .playing }, .playing)
        p.seek(to: 9.8)
        XCTAssertEqual(wait(for: p) { $0 == .ended }, .ended)
        p.play()
        XCTAssertEqual(wait(for: p) { $0 == .playing }, .playing)
        XCTAssertLessThan(p.currentTime, 1)
        p.seek(to: 99) // past the end
        XCTAssertEqual(wait(for: p) { $0 == .ended }, .ended)
        p.seek(to: 2) // back from the end
        XCTAssertEqual(wait(for: p) { $0 == .playing }, .playing)
    }
}
