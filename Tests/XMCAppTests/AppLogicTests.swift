import AppKit
import XCTest
import XMCRender
@testable import XMCApp

final class AppLogicTests: XCTestCase {
    private var defaults: UserDefaults!
    private let suite = "xmc-tests-\(UUID().uuidString)"

    override func setUp() { defaults = UserDefaults(suiteName: suite) }
    override func tearDown() { defaults.removePersistentDomain(forName: suite) }

    func testEveryDefaultShortcutIsUniqueAndSurvivesStorage() {
        var seen = Set<String>()
        for command in Command.allCases {
            let shortcut = command.defaultShortcut
            XCTAssertTrue(seen.insert(shortcut.text).inserted, "\(shortcut.text) is used twice")
            XCTAssertEqual(Shortcut(text: shortcut.text), shortcut)
        }
        for taken in ["cmd+o", "cmd+shift+o", "cmd+w", "cmd+q", "cmd+h", "cmd+m", "cmd+,"] { XCTAssertFalse(seen.contains(taken), taken) }
    }

    func testRebindingTakesTheKeyFromItsPreviousOwner() {
        XCTAssertEqual(Command.mute.shortcut(in: defaults)?.text, "m")
        Command.playPause.bind(Shortcut("m"), in: defaults)
        XCTAssertEqual(Command.playPause.shortcut(in: defaults)?.text, "m")
        XCTAssertNil(Command.mute.shortcut(in: defaults))
        Command.playPause.bind(nil, in: defaults)
        XCTAssertNil(Command.playPause.shortcut(in: defaults))
        XCTAssertNil(Shortcut(text: "hyper+x"))
        XCTAssertEqual(Shortcut(text: "cmd++")?.key, "+")
    }

    func testResumeSkipsTheStartAndTheCredits() {
        let store = ResumeStore(defaults: defaults), file = URL(fileURLWithPath: "/films/a.mkv")
        store.save(1800, duration: 7200, for: file)
        XCTAssertEqual(store.position(for: file), 1800)
        store.save(7100, duration: 7200, for: file) // watched to the end: start fresh next time
        XCTAssertNil(store.position(for: file))
        store.save(10, duration: 7200, for: file)
        XCTAssertNil(store.position(for: file))
        for i in 0..<510 { store.save(100, duration: 1000, for: URL(fileURLWithPath: "/\(i)"), now: Date(timeIntervalSinceReferenceDate: Double(i))) }
        XCTAssertNil(store.position(for: URL(fileURLWithPath: "/0")), "the oldest are forgotten")
        XCTAssertEqual(store.position(for: URL(fileURLWithPath: "/509")), 100)
    }

    func testAFolderPlaysInOrder() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        for name in ["Episode 10.mkv", "Episode 2.mkv", "Episode 1.mkv", "Episode 1.srt", "song.mp3", ".hidden.mkv"] {
            try Data().write(to: folder.appendingPathComponent(name))
        }
        var list = Playlist(opening: [folder.appendingPathComponent("Episode 1.mkv")])
        XCTAssertNil(list.previous)
        var played = [String]()
        while let next = list.next { list.move(to: next); played.append(next.lastPathComponent) }
        XCTAssertEqual(played, ["Episode 2.mkv", "Episode 10.mkv"])
        XCTAssertEqual(Playlist(opening: [folder]).files.count, 4)
        let chosen = ["Episode 10.mkv", "Episode 1.mkv"].map { folder.appendingPathComponent($0) }
        XCTAssertEqual(Playlist(opening: chosen).files, chosen, "an explicit selection keeps its order")
        XCTAssertNil(Playlist(opening: []).current)
    }

    func testTimeText() {
        XCTAssertEqual(timeText(65.9), "1:05")
        XCTAssertEqual(timeText(3661), "1:01:01")
        XCTAssertEqual(timeText(.nan), "0:00")
    }

    func testAdjustmentsAreRememberedPerFile() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "xmc.test.\(UUID().uuidString)"))
        var store = AdjustmentStore(), warm = Adjustments()
        store.defaults = defaults
        warm.saturation = 1.3
        let a = URL(fileURLWithPath: "/a.mkv"), b = URL(fileURLWithPath: "/b.mkv")
        store.save(warm, for: a)
        XCTAssertEqual(store.adjustments(for: a), warm)
        XCTAssertEqual(store.adjustments(for: b), Adjustments())
        store.save(Adjustments(), for: a)
        XCTAssertEqual(defaults.dictionary(forKey: "adjustments")?.count, 0)
    }

    func testCrashReportsAreOfferedOnce() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("xmc-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        var reports = CrashReports(folder: folder)
        reports.defaults = try XCTUnwrap(UserDefaults(suiteName: "xmc.test.\(UUID().uuidString)"))
        XCTAssertNil(reports.newest())
        try Data().write(to: folder.appendingPathComponent("other-2026.ips"))
        XCTAssertNil(reports.newest(), "other programs' reports are none of our business")
        try Data().write(to: folder.appendingPathComponent("xmc-2026.ips"))
        XCTAssertEqual(reports.newest()?.lastPathComponent, "xmc-2026.ips")
        XCTAssertNil(reports.newest())
        usleep(20_000)
        try Data().write(to: folder.appendingPathComponent("XMCDecoder-2026.ips"))
        XCTAssertEqual(reports.newest()?.lastPathComponent, "XMCDecoder-2026.ips")
    }
}
