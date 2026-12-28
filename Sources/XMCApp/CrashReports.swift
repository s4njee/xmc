import Foundation

/// Finds the reports macOS itself writes when xmc or its decoder crashes. Only used if the user opted in.
struct CrashReports {
    var folder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/DiagnosticReports")
    var defaults = UserDefaults.standard
    private let key = "lastCrashReport"

    init() {}
    init(folder: URL) { self.folder = folder }

    /// The latest report that has not been returned before.
    func newest() -> URL? {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        func date(_ url: URL) -> Date { (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast }
        let ours = files.filter { $0.pathExtension == "ips" && ["xmc-", "XMCDecoder-"].contains(where: $0.lastPathComponent.hasPrefix) }
        guard let latest = ours.max(by: { date($0) < date($1) }),
              date(latest).timeIntervalSinceReferenceDate > defaults.double(forKey: key) else { return nil }
        defaults.set(date(latest).timeIntervalSinceReferenceDate, forKey: key)
        return latest
    }
}
