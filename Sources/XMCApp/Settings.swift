import Foundation
import XMCCore
import XMCRender

/// User preferences. The settings window edits the same keys through @AppStorage.
enum Settings {
    static let shortcutsKey = "shortcuts"
    private static var defaults: UserDefaults { .standard }

    static func register() {
        defaults.register(defaults: [
            "volume": 1.0, "hardwareDecoding": true, "autoNext": true, "resume": true, "scalingFilter": ScalingFilter.lanczos.rawValue,
            "energySaving": EnergySaving.automatic.rawValue,
            "audioLanguages": "", "subtitleLanguages": "", "subtitleScale": 1.0, "subtitlePosition": 0.0,
            "subtitleFont": SubtitleStyle().font, "overrideStyles": false,
        ])
    }

    static var volume: Double { get { defaults.double(forKey: "volume") } set { defaults.set(newValue, forKey: "volume") } }
    static var muted: Bool { get { defaults.bool(forKey: "muted") } set { defaults.set(newValue, forKey: "muted") } }
    static var hardwareDecoding: Bool { defaults.bool(forKey: "hardwareDecoding") }
    static var autoNext: Bool { defaults.bool(forKey: "autoNext") }
    static var resume: Bool { defaults.bool(forKey: "resume") }
    static var filter: ScalingFilter { defaults.string(forKey: "scalingFilter").flatMap(ScalingFilter.init) ?? .lanczos }
    static var energySaving: EnergySaving { defaults.string(forKey: "energySaving").flatMap(EnergySaving.init) ?? .automatic }
    static var offersCrashReports: Bool { defaults.bool(forKey: "offersCrashReports") }
    static var audioLanguages: [String] { languages("audioLanguages") }
    static var subtitleLanguages: [String] { languages("subtitleLanguages") }
    static var subtitleScale: Double { get { defaults.double(forKey: "subtitleScale") } set { defaults.set(newValue, forKey: "subtitleScale") } }

    /// Everything except the delay, which belongs to one file.
    static var subtitleStyle: SubtitleStyle {
        var style = SubtitleStyle()
        style.scale = min(max(subtitleScale, 0.3), 4)
        style.position = defaults.double(forKey: "subtitlePosition")
        style.font = defaults.string(forKey: "subtitleFont") ?? style.font
        style.overridesStyles = defaults.bool(forKey: "overrideStyles")
        return style
    }

    /// "en, fr" -> ["en", "fr"]
    private static func languages(_ key: String) -> [String] {
        (defaults.string(forKey: key) ?? "").split(whereSeparator: { ", ;".contains($0) }).map(String.init)
    }
}
