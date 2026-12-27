import AppKit

/// A key with modifiers, stored as text such as "cmd+shift+s".
struct Shortcut: Equatable {
    var key: String
    var modifiers: NSEvent.ModifierFlags = []

    private static let names: [(String, NSEvent.ModifierFlags)] = [("ctrl", .control), ("alt", .option), ("shift", .shift), ("cmd", .command)]
    private static let special: [String: Int] = [
        "left": NSLeftArrowFunctionKey, "right": NSRightArrowFunctionKey, "up": NSUpArrowFunctionKey, "down": NSDownArrowFunctionKey,
        "home": NSHomeFunctionKey, "end": NSEndFunctionKey, "pageup": NSPageUpFunctionKey, "pagedown": NSPageDownFunctionKey,
        "space": 0x20, "return": 0x0D, "tab": 0x09,
    ]

    init(_ key: String, _ modifiers: NSEvent.ModifierFlags = []) { (self.key, self.modifiers) = (key, modifiers) }

    init?(text: String) {
        var parts = text.split(separator: "+", omittingEmptySubsequences: true).map(String.init)
        if text.hasSuffix("+") { parts.append("+") } // the plus key itself
        guard let last = parts.popLast(), last.count == 1 || Self.special[last] != nil else { return nil }
        key = last
        for part in parts {
            guard let flag = Self.names.first(where: { $0.0 == part })?.1 else { return nil }
            modifiers.insert(flag)
        }
    }

    init?(event: NSEvent) {
        guard let characters = event.charactersIgnoringModifiers?.lowercased(), let scalar = characters.unicodeScalars.first else { return nil }
        let name = Self.special.first { $0.value == Int(scalar.value) }?.key
        guard name != nil || scalar.value > 0x20 && scalar.value < 0xF700 && scalar.value != 0x7F else { return nil }
        key = name ?? characters
        modifiers = event.modifierFlags.intersection([.control, .option, .shift, .command])
    }

    var text: String { (Self.names.filter { modifiers.contains($0.1) }.map(\.0) + [key]).joined(separator: "+") }
    var keyEquivalent: String { Self.special[key].flatMap { UnicodeScalar($0) }.map { String(Character($0)) } ?? key }

    /// As shown in menus.
    var display: String {
        let symbols: [(NSEvent.ModifierFlags, String)] = [(.control, "⌃"), (.option, "⌥"), (.shift, "⇧"), (.command, "⌘")]
        let keys = ["left": "←", "right": "→", "up": "↑", "down": "↓", "space": "Space", "home": "↖", "end": "↘", "pageup": "⇞", "pagedown": "⇟", "return": "↩", "tab": "⇥"]
        return symbols.filter { modifiers.contains($0.0) }.map(\.1).joined() + (keys[key] ?? key.uppercased())
    }
}

/// Everything that can be bound to a key.
enum Command: String, CaseIterable, Identifiable {
    case playPause, back, forward, backLong, forwardLong, stepBack, stepForward, startOver
    case slower, faster, normalSpeed, previousChapter, nextChapter, previousFile, nextFile
    case volumeUp, volumeDown, mute, nextAudio, audioEarlier, audioLater
    case nextSubtitle, subtitleEarlier, subtitleLater, subtitleLarger, subtitleSmaller
    case fullScreen, pictureInPicture, fill, crop, resetZoom, adjustments, loadShader, removeShader, screenshot, statistics

    enum Menu: String, CaseIterable { case playback = "Playback", audio = "Audio", subtitles = "Subtitles", video = "Video" }
    var id: String { rawValue }

    private var details: (menu: Menu, title: String, shortcut: Shortcut) {
        switch self {
        case .playPause: (.playback, "Play or Pause", .init("space"))
        case .back: (.playback, "Back 5 Seconds", .init("left"))
        case .forward: (.playback, "Forward 5 Seconds", .init("right"))
        case .backLong: (.playback, "Back 1 Minute", .init("left", .shift))
        case .forwardLong: (.playback, "Forward 1 Minute", .init("right", .shift))
        case .stepBack: (.playback, "Previous Frame", .init(","))
        case .stepForward: (.playback, "Next Frame", .init("."))
        case .startOver: (.playback, "Start Over", .init("home"))
        case .slower: (.playback, "Slower", .init("["))
        case .faster: (.playback, "Faster", .init("]"))
        case .normalSpeed: (.playback, "Normal Speed", .init("\\"))
        case .previousChapter: (.playback, "Previous Chapter", .init("pageup"))
        case .nextChapter: (.playback, "Next Chapter", .init("pagedown"))
        case .previousFile: (.playback, "Previous File", .init("left", .command))
        case .nextFile: (.playback, "Next File", .init("right", .command))
        case .volumeUp: (.audio, "Volume Up", .init("up"))
        case .volumeDown: (.audio, "Volume Down", .init("down"))
        case .mute: (.audio, "Mute", .init("m"))
        case .nextAudio: (.audio, "Next Audio Track", .init("a"))
        case .audioEarlier: (.audio, "Audio Earlier", .init("j"))
        case .audioLater: (.audio, "Audio Later", .init("k"))
        case .nextSubtitle: (.subtitles, "Next Subtitle Track", .init("s"))
        case .subtitleEarlier: (.subtitles, "Subtitles Earlier", .init("g"))
        case .subtitleLater: (.subtitles, "Subtitles Later", .init("h"))
        case .subtitleLarger: (.subtitles, "Larger Subtitles", .init("=", .command))
        case .subtitleSmaller: (.subtitles, "Smaller Subtitles", .init("-", .command))
        case .fullScreen: (.video, "Full Screen", .init("f"))
        case .pictureInPicture: (.video, "Picture in Picture", .init("p"))
        case .fill: (.video, "Fill the Window", .init("v"))
        case .crop: (.video, "Next Crop", .init("c"))
        case .resetZoom: (.video, "Reset Zoom and Crop", .init("0", .command))
        case .adjustments: (.video, "Adjust Picture…", .init("e", .command))
        case .loadShader: (.video, "Load Shader…", .init("l", [.command, .shift]))
        case .removeShader: (.video, "Remove Shader", .init("l", [.command, .option]))
        case .screenshot: (.video, "Save Screenshot", .init("s", [.command, .shift]))
        case .statistics: (.video, "Statistics", .init("i"))
        }
    }
    var menu: Menu { details.menu }
    var title: String { details.title }
    var defaultShortcut: Shortcut { details.shortcut }

    /// The user's binding, or the default. An empty stored value means "no key".
    func shortcut(in defaults: UserDefaults = .standard) -> Shortcut? {
        guard let stored = (defaults.dictionary(forKey: Settings.shortcutsKey) as? [String: String])?[rawValue] else { return defaultShortcut }
        return stored.isEmpty ? nil : Shortcut(text: stored) ?? defaultShortcut
    }

    /// Binds the key and takes it away from whatever used it before.
    func bind(_ shortcut: Shortcut?, in defaults: UserDefaults = .standard) {
        var stored = defaults.dictionary(forKey: Settings.shortcutsKey) as? [String: String] ?? [:]
        if let shortcut {
            for other in Command.allCases where other != self && other.shortcut(in: defaults) == shortcut { stored[other.rawValue] = "" }
        }
        stored[rawValue] = shortcut?.text ?? ""
        defaults.set(stored, forKey: Settings.shortcutsKey)
    }
}
