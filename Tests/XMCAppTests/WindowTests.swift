import AppKit
import XCTest
@testable import XMCApp
@testable import XMCCore

/// Drives the real window controller, muted and without touching the user's settings.
@MainActor
final class WindowTests: XCTestCase {
    private let media = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("samples/media")

    private func open(_ name: String) throws -> PlayerWindowController {
        let file = media.appendingPathComponent(name)
        try XCTSkipUnless(FileManager.default.fileExists(atPath: file.path), "run scripts/make-samples.sh")
        _ = NSApplication.shared
        Settings.register()
        let controller = try PlayerWindowController(arguments: LaunchArguments(["xmc", "--mute", "--exit-after", "60"]))
        controller.open([file])
        until("playing") { controller.player?.currentState == .playing }
        return controller
    }

    private func until(_ what: String, _ seconds: Double = 5, _ condition: () -> Bool) {
        let end = Date().addingTimeInterval(seconds)
        while !condition() && Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        XCTAssertTrue(condition(), "never happened: \(what)")
    }

    func testCommandsDriveThePlayer() throws {
        let c = try open("chapters.mkv"), p = try XCTUnwrap(c.player)
        defer { c.close() }
        c.run(.nextChapter)
        until("second chapter") { p.currentTime >= 4 && p.currentTime < 5 && p.currentState == .playing }
        c.run(.previousChapter)
        until("first chapter") { p.currentTime < 1 && p.currentState == .playing }
        c.run(.playPause)
        until("paused") { p.currentState == .paused }
        let before = p.currentTime
        c.run(.stepForward)
        until("next frame") { abs(p.currentTime - before) < 0.09 && p.currentTime > before }
        c.run(.forward)
        until("skipped") { p.currentTime > before + 4.9 && p.currentState == .paused }
        c.run(.faster)
        until("faster") { p.speed == 1.25 }
        c.run(.fill)
        XCTAssertTrue(c.view.options.placement.fill)
        c.run(.resetZoom)
        XCTAssertFalse(c.view.options.placement.fill)
    }

    func testSubtitleCommandAndControlsKeepClear() throws {
        let c = try open("subs.mkv"), p = try XCTUnwrap(c.player)
        defer { c.close() }
        for expected: Int32? in [1, 2, 3, nil] {
            c.run(.nextSubtitle)
            XCTAssertEqual(p.subtitles.selectedTrack?.id, expected)
        }
        XCTAssertFalse(c.bar.isHidden)
        XCTAssertGreaterThan(c.view.bottomInset, c.bar.frame.maxY - 1, "subtitles stay above the controls")
        until("controls hide by themselves", 6) { c.bar.isHidden }
        XCTAssertEqual(c.view.bottomInset, 0)
        c.run(.playPause)
        until("controls return on pause") { !c.bar.isHidden }
    }

    func testNothingIsDrawnWhilePausedOrHidden() throws {
        let c = try open("h264_aac_24.mp4"), p = try XCTUnwrap(c.player)
        defer { c.close() }
        c.view.prefersDirect = false
        func drawn(_ seconds: Double) -> Int {
            let before = p.stats.renderTimes.count
            RunLoop.main.run(until: Date().addingTimeInterval(seconds))
            return p.stats.renderTimes.count - before
        }
        let count = drawn(1), visible = c.window?.occlusionState.contains(.visible) == true
        try XCTSkipUnless(visible, "the window is covered, so the system draws nothing")
        XCTAssertGreaterThan(count, 10)
        c.run(.playPause)
        until("paused") { p.currentState == .paused }
        _ = drawn(0.5)
        XCTAssertEqual(drawn(1), 0)
        c.run(.playPause)
        until("playing") { p.currentState == .playing }
        c.window?.orderOut(nil)
        _ = drawn(0.7)
        let time = p.currentTime
        XCTAssertLessThanOrEqual(drawn(1), 2)
        XCTAssertGreaterThan(p.currentTime, time + 0.8, "sound goes on")
    }

    func testAdjustingThePictureAndShaders() throws {
        let c = try open("h264_aac_24.mp4")
        defer { c.close() }
        c.run(.adjustments)
        XCTAssertEqual(c.window?.childWindows?.count, 1)
        c.loadShader(media.appendingPathComponent("../../shaders/sharpen.metal").standardizedFileURL)
        XCTAssertNotNil(c.view.options.shader)
        XCTAssertFalse(c.view.isDirect, "shaders need our own drawing")
        c.run(.removeShader)
        XCTAssertNil(c.view.options.shader)
    }

    func testHoveringShowsAPreview() throws {
        let c = try open("h264_aac_24.mp4")
        defer { c.close() }
        c.hovered((time: 9, x: 100))
        until("preview") { c.preview.image != nil && !c.preview.isHidden }
        c.hovered(nil)
        XCTAssertTrue(c.preview.isHidden)
    }
}
