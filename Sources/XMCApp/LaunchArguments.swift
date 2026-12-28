import Foundation

/// xmc [--mute] [--software] [--in-process] [--direct | --metal] [--stats] [--screen INDEX] [--exit-after SECONDS] [--each SECONDS] [--stats-json PATH] [--snapshot PATH] [FILE...]
struct LaunchArguments {
    var files: [URL] = []
    var mute = false
    var showStats = false
    var softwareDecoding = false
    /// Decode in the app instead of in the sandboxed service, to compare the two.
    var inProcess = false
    /// Overrides the energy setting.
    var energy: EnergySaving?
    /// Which display to open the window on, for measurements.
    var screen: Int?
    var exitAfter: Double?
    /// Go on to the next file after this long, for tests.
    var each: Double?
    var statsJSON: URL?
    var snapshot: URL?

    init(_ arguments: [String]) {
        var rest = arguments.dropFirst()
        while let argument = rest.popFirst() {
            switch argument {
            case "--mute": mute = true
            case "--stats": showStats = true
            case "--software": softwareDecoding = true
            case "--in-process": inProcess = true
            case "--direct": energy = .always
            case "--metal": energy = .never
            case "--screen": screen = rest.popFirst().flatMap(Int.init)
            case "--exit-after": exitAfter = rest.popFirst().flatMap(Double.init)
            case "--each": each = rest.popFirst().flatMap(Double.init)
            case "--stats-json": statsJSON = rest.popFirst().map { URL(fileURLWithPath: $0) }
            case "--snapshot": snapshot = rest.popFirst().map { URL(fileURLWithPath: $0) }
            case let option where option.hasPrefix("-"): _ = rest.popFirst() // AppKit's "-Key value" defaults
            default: files.append(
                argument.hasPrefix("http://") || argument.hasPrefix("https://") ? URL(string: argument) ?? URL(fileURLWithPath: argument) : URL(fileURLWithPath: argument))
            }
        }
    }
}
