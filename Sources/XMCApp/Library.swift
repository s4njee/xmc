import Foundation
import XMCRender

/// Remembers where each file was left.
struct ResumeStore {
    var defaults = UserDefaults.standard
    private let key = "positions", limit = 500

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    private var entries: [String: [Double]] { defaults.dictionary(forKey: key) as? [String: [Double]] ?? [:] }

    /// nil when there is nothing worth going back to.
    func position(for url: URL) -> Double? { entries[url.standardizedFileURL.path]?.first }

    func save(_ position: Double, duration: Double, for url: URL, now: Date = Date()) {
        var all = entries
        // The first half minute and the credits are not worth resuming.
        if position > 30, duration > 120, position < duration - max(30, duration * 0.03) {
            all[url.standardizedFileURL.path] = [position, now.timeIntervalSinceReferenceDate]
        } else {
            all[url.standardizedFileURL.path] = nil
        }
        if all.count > limit, let oldest = all.min(by: { ($0.value.last ?? 0) < ($1.value.last ?? 0) }) { all[oldest.key] = nil }
        defaults.set(all, forKey: key)
    }
}

/// Picture adjustments, remembered for each file that has any.
struct AdjustmentStore {
    var defaults = UserDefaults.standard
    private let key = "adjustments"

    private var entries: [String: Data] { defaults.dictionary(forKey: key) as? [String: Data] ?? [:] }

    func adjustments(for url: URL) -> Adjustments {
        entries[url.standardizedFileURL.path].flatMap { try? JSONDecoder().decode(Adjustments.self, from: $0) } ?? Adjustments()
    }
    func save(_ adjustments: Adjustments, for url: URL) {
        var all = entries
        all[url.standardizedFileURL.path] = adjustments == Adjustments() ? nil : try? JSONEncoder().encode(adjustments)
        defaults.set(all, forKey: key)
    }
}

/// The files that next and previous go through.
struct Playlist: Equatable {
    static let videoExtensions: Set<String> = [
        "mkv", "mp4", "m4v", "mov", "webm", "avi", "ts", "m2ts", "mts", "mpg", "mpeg", "wmv", "flv", "ogv", "vob", "3gp", "mxf", "rmvb",
    ]
    static let audioExtensions: Set<String> = ["mp3", "m4a", "aac", "flac", "wav", "aiff", "ogg", "opus", "alac", "wma", "ac3", "dts", "mka"]

    private(set) var files: [URL] = []
    private(set) var index = 0

    var current: URL? { files.indices.contains(index) ? files[index] : nil }
    var next: URL? { files.indices.contains(index + 1) ? files[index + 1] : nil }
    var previous: URL? { files.indices.contains(index - 1) ? files[index - 1] : nil }

    /// Several files form a queue; a single one continues with the rest of its folder.
    init(opening urls: [URL]) {
        let urls = urls.flatMap(Self.expand)
        guard let first = urls.first else { return }
        guard urls.count == 1 else { files = urls; return }
        let kind = Self.audioExtensions.contains(first.pathExtension.lowercased()) ? Self.audioExtensions : Self.videoExtensions
        let folder = Self.contents(of: first.deletingLastPathComponent(), kind)
        index = folder.firstIndex { $0.lastPathComponent == first.lastPathComponent } ?? 0
        files = folder.contains { $0.lastPathComponent == first.lastPathComponent } ? folder : [first]
    }
    init() {}

    mutating func move(to url: URL) { if let i = files.firstIndex(of: url) { index = i } }

    private static func expand(_ url: URL) -> [URL] {
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder), isFolder.boolValue else { return [url] }
        return contents(of: url, videoExtensions.union(audioExtensions))
    }

    /// In the order Finder shows, so "Episode 2" comes before "Episode 10".
    private static func contents(of folder: URL, _ extensions: Set<String>) -> [URL] {
        let all = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? []
        return all.filter { extensions.contains($0.pathExtension.lowercased()) }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }
}
