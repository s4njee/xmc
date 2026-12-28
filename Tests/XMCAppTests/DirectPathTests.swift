import AppKit
import AVFoundation
import XCTest
@testable import XMCApp
@testable import XMCCore
@testable import XMCRender

/// The low-power path and Picture in Picture, in the real window.
@MainActor
final class DirectPathTests: XCTestCase {
    private let media = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("samples/media")

    private func open(_ name: String, _ option: String) throws -> PlayerWindowController {
        let file = media.appendingPathComponent(name)
        try XCTSkipUnless(FileManager.default.fileExists(atPath: file.path), "run scripts/make-samples.sh")
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.regular)
        Settings.register()
        let c = try PlayerWindowController(arguments: LaunchArguments(["xmc", "--mute", option, "--exit-after", "60"]))
        c.open([file])
        until("playing") { c.player?.currentState == .playing }
        return c
    }

    private func until(_ what: String, _ seconds: Double = 5, _ condition: () -> Bool) {
        let end = Date().addingTimeInterval(seconds)
        while !condition() && Date() < end { pump(0.01) }
        XCTAssertTrue(condition(), "never happened: \(what)")
    }
    private func run(_ seconds: Double) { pump(seconds) }

    /// The buffer the system is showing, if the window is really on screen.
    private func displayed(_ c: PlayerWindowController) -> CVPixelBuffer? {
        guard #available(macOS 14.4, *) else { return nil }
        return c.view.directLayer.sampleBufferRenderer.displayedPixelBuffer()
    }

    func testPlaysToTheEndAndFollowsTheClock() throws {
        let c = try open("h264_aac_24.mp4", "--direct"), p = try XCTUnwrap(c.player)
        defer { c.close() }
        until("direct") { c.view.isDirect }
        run(2)
        let first = c.view.directStatistics
        XCTAssertGreaterThan(first.frames, 40)
        XCTAssertLessThan(first.worstClockError, 0.02)
        XCTAssertEqual(try XCTUnwrap(c.view.currentFrame).pts, p.currentTime, accuracy: 0.12)
        p.seek(to: (p.info?.duration ?? 10) - 1)
        until("ended", 8) { p.currentState == .ended }
        XCTAssertTrue(c.view.isDirect)
    }

    func testSwitchingKeepsPictureAndPosition() throws {
        let c = try open("h264_aac_24.mp4", "--direct"), p = try XCTUnwrap(c.player)
        defer { c.close() }
        c.window?.level = .floating // the system draws nothing in a covered window
        c.window?.orderFrontRegardless()
        until("direct") { c.view.isDirect }
        run(0.5)
        for zoom in [1.5, 1, 1.5, 1] {
            let before = try XCTUnwrap(c.view.currentFrame).pts, clock = p.currentTime, host = Date()
            c.view.options.placement.zoom = zoom // needs our own drawing
            XCTAssertEqual(c.view.isDirect, zoom == 1)
            XCTAssertGreaterThanOrEqual(try XCTUnwrap(c.view.currentFrame, "no picture right after switching").pts, before)
            run(0.4)
            try XCTSkipUnless(c.window?.occlusionState.contains(.visible) == true, "the window is covered, so the system draws nothing")
            XCTAssertEqual(p.currentTime - clock, Date().timeIntervalSince(host), accuracy: 0.06, "the clock must not notice")
            XCTAssertEqual(try XCTUnwrap(c.view.currentFrame).pts, p.currentTime, accuracy: 0.12)
        }
    }

    func testPausedSteppingAndSeeking() throws {
        let c = try open("h264_aac_24.mp4", "--direct"), p = try XCTUnwrap(c.player)
        defer { c.close() }
        until("direct") { c.view.isDirect }
        p.pause()
        until("paused") { p.currentState == .paused }
        run(0.2)
        // Switching while paused shows the very same frame.
        let still = try XCTUnwrap(c.view.currentFrame).pts
        c.view.options.placement.zoom = 2
        run(0.2)
        XCTAssertEqual(c.view.currentFrame?.pts, still)
        c.view.options.placement.zoom = 1
        run(0.2)
        XCTAssertEqual(c.view.currentFrame?.pts, still)
        for step in 1...5 {
            p.step(forward: true)
            until("step \(step)") { abs((c.view.currentFrame?.pts ?? 0) - still - Double(step) / 24) < 0.002 }
        }
        p.step(forward: false)
        until("step back") { abs((c.view.currentFrame?.pts ?? 0) - still - 4.0 / 24) < 0.002 }
        p.seek(to: 7)
        until("seek") { abs((c.view.currentFrame?.pts ?? 0) - 7) < 0.05 }
        run(0.3)
        let shown = displayed(c), visible = c.window?.occlusionState.contains(.visible) == true
        print("DIRECT displayed buffer:", shown.map { "\(CVPixelBufferGetWidth($0))x\(CVPixelBufferGetHeight($0))" } ?? "none", "visible:", visible)
        if let shown, let current = c.view.currentFrame {
            func surface(_ b: CVPixelBuffer) -> UInt32? { CVPixelBufferGetIOSurface(b).map { IOSurfaceGetID($0.takeUnretainedValue()) } }
            XCTAssertEqual(surface(shown), surface(current.pixelBuffer),
                           "the system shows exactly the frame we think it does")
        }
    }

    func testSubtitlesDoNotNeedTheMetalPath() throws {
        let c = try open("subs.mkv", "--direct"), p = try XCTUnwrap(c.player)
        defer { c.close() }
        until("direct") { c.view.isDirect }
        p.selectSubtitle(p.subtitles.tracks.first?.id)
        until("a subtitle", 8) { c.view.hasDirectSubtitle }
        XCTAssertTrue(c.view.isDirect)
        p.selectSubtitle(nil)
        until("subtitle gone") { !c.view.hasDirectSubtitle }
    }

    func testRotatedVideoStaysOnTheMetalPath() throws {
        let c = try open("rotated90.mp4", "--direct")
        defer { c.close() }
        run(0.5)
        XCTAssertFalse(c.view.isDirect)
        XCTAssertNotNil(c.view.currentFrame)
    }

    func testPictureInPicture() throws {
        let c = try open("h264_aac_24.mp4", "--metal"), p = try XCTUnwrap(c.player)
        defer { c.close() }
        run(0.5)
        XCTAssertFalse(c.view.isDirect)
        c.run(.pictureInPicture)
        XCTAssertTrue(c.view.isDirect, "it is driven by the direct path")
        until("Picture in Picture", 6) { c.pip.isActive }
        guard c.pip.isActive else { return }
        let before = p.currentTime
        run(1)
        XCTAssertGreaterThan(p.currentTime, before + 0.8, "keeps playing")
        c.run(.playPause)
        until("paused") { p.currentState == .paused }
        c.run(.pictureInPicture)
        until("back in the window", 6) { !c.pip.isActive && !c.view.isDirect }
        XCTAssertNotNil(c.view.currentFrame)
    }

    func testPictureInPictureShowsSubtitles() throws {
        let c = try open("subs.mkv", "--metal"), p = try XCTUnwrap(c.player)
        defer { c.close() }
        p.selectSubtitle(p.subtitles.tracks.first?.id)
        c.run(.pictureInPicture)
        until("Picture in Picture", 6) { c.pip.isActive }
        guard c.pip.isActive else { return }
        p.seek(to: 0.5)
        until("no subtitle yet", 2) { p.currentTime < 0.9 }
        XCTAssertFalse(c.view.hasDirectSubtitle)
        until("a subtitle in the frames", 4) { c.view.burntFrames > 10 }
        XCTAssertFalse(c.view.hasDirectSubtitle, "it would be there twice")
        // While paused, turning them off and on changes the picture that is there.
        p.seek(to: 1.5)
        c.run(.playPause)
        until("paused") { p.currentState == .paused && abs((c.view.currentFrame?.pts ?? 0) - 1.5) < 0.4 }
        run(0.3)
        let count = c.view.burntFrames
        run(0.3)
        XCTAssertEqual(c.view.burntFrames, count, "nothing is drawn again without a reason")
        p.selectSubtitle(nil)
        run(0.3)
        XCTAssertEqual(c.view.burntFrames, count)
        p.selectSubtitle(p.subtitles.tracks.first?.id)
        until("the subtitle is back") { c.view.burntFrames > count }
        c.run(.pictureInPicture)
        until("back in the window", 6) { !c.pip.isActive && !c.view.isDirect }
    }
}
