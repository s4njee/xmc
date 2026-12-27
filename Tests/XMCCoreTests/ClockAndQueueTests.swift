import CAudioRing
import CoreVideo
import XCTest
@testable import XMCCore

final class ClockAndQueueTests: XCTestCase {
    private let ticksPerSecond: Double = {
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        return 1e9 * Double(tb.denom) / Double(tb.numer)
    }()

    /// Render `frames` as the audio device would, with the first sample due at `host`.
    @discardableResult
    private func render(_ ring: AudioRing, _ frames: Int, host: Double) -> (produced: Int, left: [Float]) {
        var left = [Float](repeating: 9, count: frames), right = left
        let n = left.withUnsafeMutableBufferPointer { l in
            right.withUnsafeMutableBufferPointer { r in
                [l.baseAddress!, r.baseAddress!].withUnsafeBufferPointer {
                    xmc_ring_render(ring.raw, $0.baseAddress!, 2, Int32(frames), UInt64(host * ticksPerSecond))
                }
            }
        }
        return (Int(n), left)
    }

    private func ring(seconds: Double, base: Double = 0, speed: Double = 1) -> AudioRing {
        let ring = AudioRing(channels: 2, seconds: 1, sampleRate: 1000)!
        xmc_ring_reset(ring.raw, base, speed)
        let frames = Int(seconds * 1000)
        let data = (0..<frames * 2).map { Float($0 / 2) }
        XCTAssertEqual(Int(xmc_ring_write(ring.raw, data, Int32(frames))), frames)
        return ring
    }

    func testRingWrapsAndReportsUnderrun() {
        let r = ring(seconds: 0.8)
        XCTAssertEqual(render(r, 600, host: 1).left[599], 599)
        let more = [Float](repeating: 5, count: 1000)
        XCTAssertEqual(xmc_ring_write(r.raw, more, 500), 500) // crosses the end of the buffer
        let second = render(r, 800, host: 2)
        XCTAssertEqual(second.produced, 700)
        XCTAssertEqual(second.left[199], 799)
        XCTAssertEqual(second.left[200], 5)
        XCTAssertEqual(second.left[700], 0)
        XCTAssertEqual(xmc_ring_underrun_frames(r.raw), 100)
    }

    func testRingRefusesMoreThanItsCapacity() {
        let r = ring(seconds: 0.9)
        XCTAssertEqual(xmc_ring_write(r.raw, nil, 500), 100)
    }

    func testAudioClockFollowsDeviceAndIncludesLatency() {
        let r = ring(seconds: 1, base: 5), clock = PlaybackClock()
        clock.setLatency(0.02)
        clock.start(audio: r, at: 5)
        XCTAssertEqual(clock.time(atHost: 100), 5)
        render(r, 100, host: 100)
        XCTAssertEqual(clock.time(atHost: 100.05), 5.03, accuracy: 1e-6)
    }

    func testAudioClockStopsAtUnderrunInsteadOfRunningAhead() {
        let r = ring(seconds: 0.5), clock = PlaybackClock()
        clock.start(audio: r, at: 0)
        render(r, 500, host: 100)
        XCTAssertEqual(clock.time(atHost: 101), 0.55, accuracy: 1e-6) // the end plus the look-ahead
    }

    func testClockContinuesAfterAudioEnds() {
        let r = ring(seconds: 0.5), clock = PlaybackClock()
        clock.start(audio: r, at: 0)
        xmc_ring_finish(r.raw)
        render(r, 500, host: 100)
        XCTAssertEqual(clock.time(atHost: 100.4), 0.4, accuracy: 1e-6)
        XCTAssertEqual(clock.time(atHost: 102), 2, accuracy: 1e-6)
        clock.pause(host: 102)
        XCTAssertEqual(clock.time(atHost: 110), 2, accuracy: 1e-6)
        clock.resume(host: 110)
        XCTAssertEqual(clock.time(atHost: 111), 3, accuracy: 1e-6)
    }

    func testPausingWhileTheLastAudioDrainsDoesNotJump() {
        let r = ring(seconds: 0.5), clock = PlaybackClock()
        clock.start(audio: r, at: 0)
        xmc_ring_finish(r.raw)
        render(r, 500, host: 100)
        clock.pause(host: 100.2)
        XCTAssertEqual(clock.time(atHost: 160), 0.5, accuracy: 1e-6)
        clock.resume(host: 160)
        XCTAssertEqual(clock.time(atHost: 161), 1.5, accuracy: 1e-6)
    }

    func testHostClockPause() {
        let clock = PlaybackClock()
        clock.start(at: 0, host: 10)
        clock.pause(host: 12)
        XCTAssertEqual(clock.time(atHost: 50), 2, accuracy: 1e-9)
        clock.resume(host: 50)
        XCTAssertEqual(clock.time(atHost: 51), 3, accuracy: 1e-9)
    }

    private func frame(_ pts: Double) -> VideoFrame {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, 2, 2, kCVPixelFormatType_32BGRA, nil, &buffer)
        return VideoFrame(pixelBuffer: buffer!, pts: pts, duration: 0.1, color: ColorInfo())
    }

    func testQueueReturnsNewestDueFrameAndCountsDrops() {
        let q = FrameQueue(capacity: 8)
        for i in 0..<5 { XCTAssertEqual(q.push(frame(Double(i)), generation: 0, now: { -.infinity }), .pushed) }
        XCTAssertNil(q.dequeue(at: -1))
        let hit = q.dequeue(at: 2.5)
        XCTAssertEqual(hit?.frame.pts, 2)
        XCTAssertEqual(hit?.dropped, 2)
        XCTAssertEqual(q.count, 2)
    }

    func testQueueSkipsStaleFramesWhenNobodyIsDisplaying() {
        let q = FrameQueue(capacity: 3)
        for i in 0..<10 { XCTAssertEqual(q.push(frame(Double(i)), generation: 0, now: { 100 }), .pushed) }
        XCTAssertEqual(q.staleCount, 7)
    }

    func testClockSmoothsDeviceJitterButFollowsRealJumps() {
        let r = AudioRing(channels: 2, seconds: 1, sampleRate: 1000)!, clock = PlaybackClock()
        xmc_ring_reset(r.raw, 0, 1)
        clock.start(audio: r, at: 0)
        var worst = 0.0
        for i in 0..<100 {
            xmc_ring_write(r.raw, nil, 20)
            render(r, 10, host: 100 + Double(i) * 0.01 + (i % 2 == 0 ? 0.001 : -0.001))
            if i > 0 { worst = max(worst, abs(clock.time(atHost: 100.005 + Double(i) * 0.01) - (Double(i) * 0.01 + 0.005))) }
        }
        XCTAssertLessThan(worst, 0.0013)
        let a = clock.time(atHost: 101), b = clock.time(atHost: 101.001)
        XCTAssertEqual(b - a, 0.001, accuracy: 1e-6)
        xmc_ring_write(r.raw, nil, 20)
        render(r, 10, host: 101.2) // the device stalled for 200 ms
        XCTAssertEqual(clock.time(atHost: 101.205), 1.005, accuracy: 0.0001)
    }

    func testClockRunsAtTheRingsSpeed() {
        let r = ring(seconds: 0.5, base: 10, speed: 2), clock = PlaybackClock()
        clock.start(audio: r, at: 10)
        render(r, 100, host: 50)
        render(r, 100, host: 50.1)
        XCTAssertEqual(clock.time(atHost: 50.15), 10.3, accuracy: 1e-6)
        xmc_ring_finish(r.raw)
        render(r, 300, host: 50.2)
        XCTAssertEqual(clock.time(atHost: 51.5), 13, accuracy: 1e-6) // host clock, same speed
    }

    func testAudioDelayShiftsThePicture() {
        let r = ring(seconds: 0.5), clock = PlaybackClock()
        clock.setAudioDelay(0.1)
        clock.start(audio: r, at: 0)
        render(r, 500, host: 100)
        XCTAssertEqual(clock.time(atHost: 100.2), 0.3, accuracy: 1e-6)
    }

    func testRestartMakesOldFramesStaleAndReleasesABlockedPush() {
        let q = FrameQueue(capacity: 2)
        _ = q.push(frame(0), generation: 0, now: { 0 }); _ = q.push(frame(1), generation: 0, now: { 0 })
        let done = expectation(description: "push returned")
        let third = frame(2)
        Thread { XCTAssertEqual(q.push(third, generation: 0, now: { 0 }), .stale); done.fulfill() }.start()
        usleep(20_000)
        q.reset(generation: 1)
        wait(for: [done], timeout: 5)
        XCTAssertEqual(q.count, 0)
    }

    func testAbortReleasesABlockedPush() {
        let q = FrameQueue(capacity: 2)
        _ = q.push(frame(0), generation: 0, now: { 0 }); _ = q.push(frame(1), generation: 0, now: { 0 })
        let done = expectation(description: "push returned")
        let third = frame(2)
        Thread { XCTAssertEqual(q.push(third, generation: 0, now: { 0 }), .aborted); done.fulfill() }.start()
        usleep(20_000)
        q.abort()
        wait(for: [done], timeout: 5)
    }
}
