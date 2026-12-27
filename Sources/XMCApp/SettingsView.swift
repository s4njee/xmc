import SwiftUI
import XMCRender

struct SettingsView: View {
    var body: some View {
        TabView {
            GeneralSettings().tabItem { Label("Playback", systemImage: "play.circle") }
            SubtitleSettings().tabItem { Label("Subtitles", systemImage: "captions.bubble") }
            ShortcutSettings().tabItem { Label("Shortcuts", systemImage: "keyboard") }
        }
        .frame(width: 480, height: 480)
    }
}

private struct GeneralSettings: View {
    @AppStorage("resume") private var resume = true
    @AppStorage("autoNext") private var autoNext = true
    @AppStorage("offersCrashReports") private var crashReports = false
    @AppStorage("audioLanguages") private var audioLanguages = ""
    @AppStorage("hardwareDecoding") private var hardware = true
    @AppStorage("energySaving") private var energy = EnergySaving.automatic.rawValue
    @AppStorage("scalingFilter") private var filter = ScalingFilter.lanczos.rawValue

    var body: some View {
        Form {
            Toggle("Continue files where they were left", isOn: $resume)
            Toggle("Continue with the next file in the folder", isOn: $autoNext)
            Toggle("After a crash, offer to show the report", isOn: $crashReports)
            TextField("Audio languages", text: $audioLanguages, prompt: Text("en, fr"))
            Section("Video") {
                Toggle("Decode in hardware when possible", isOn: $hardware)
                Picker("Scaling", selection: $filter) {
                    Text("Lanczos (sharpest)").tag(ScalingFilter.lanczos.rawValue)
                    Text("Bicubic").tag(ScalingFilter.bicubic.rawValue)
                    Text("Bilinear (least work)").tag(ScalingFilter.bilinear.rawValue)
                }
                Picker("Save energy", selection: $energy) {
                    Text("On battery").tag(EnergySaving.automatic.rawValue)
                    Text("Always").tag(EnergySaving.always.rawValue)
                    Text("Never").tag(EnergySaving.never.rawValue)
                }
                Text("Saving energy leaves scaling and HDR conversion to macOS.").font(.caption).foregroundStyle(.secondary)
                Text("Hardware decoding applies to the next file you open.").font(.caption).foregroundStyle(.secondary)
            }
        }.formStyle(.grouped)
    }
}

private struct SubtitleSettings: View {
    @AppStorage("subtitleLanguages") private var languages = ""
    @AppStorage("subtitleScale") private var scale = 1.0
    @AppStorage("subtitlePosition") private var position = 0.0
    @AppStorage("subtitleFont") private var font = "Helvetica Neue"
    @AppStorage("overrideStyles") private var override = false

    var body: some View {
        Form {
            TextField("Languages", text: $languages, prompt: Text("en, fr"))
            Text("Leave empty to show only subtitles a file marks as default.").font(.caption).foregroundStyle(.secondary)
            Slider(value: $scale, in: 0.5...2.5) { Text("Size") }
            Slider(value: $position, in: 0...0.9) { Text("Height") }
            Picker("Font", selection: $font) {
                ForEach(NSFontManager.shared.availableFontFamilies.filter { !$0.hasPrefix(".") }, id: \.self) { Text($0).tag($0) }
            }
            Toggle("Apply size and font to styled subtitles too", isOn: $override)
        }.formStyle(.grouped)
    }
}

private struct ShortcutSettings: View {
    @State private var recording: Command?
    @State private var version = 0 // bindings live in UserDefaults; this redraws the list
    @State private var monitor: Any?

    var body: some View {
        VStack(alignment: .leading) {
            List(Command.allCases) { command in
                HStack {
                    Text(command.title)
                    Spacer()
                    Button(recording == command ? "Press a key…" : command.shortcut()?.display ?? "None") { record(command) }
                        .accessibilityLabel("Shortcut for \(command.title)")
                }
            }.id(version)
            HStack {
                Text("Escape removes a shortcut.").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Restore Defaults") { stop(); UserDefaults.standard.removeObject(forKey: Settings.shortcutsKey); version += 1 }
            }.padding([.horizontal, .bottom])
        }.onDisappear(perform: stop)
    }

    private func record(_ command: Command) {
        stop()
        recording = command
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let shortcut = event.keyCode == 53 ? nil : Shortcut(event: event)
            if event.keyCode == 53 || shortcut != nil { command.bind(shortcut); stop(); version += 1 }
            return nil
        }
    }

    private func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        (monitor, recording) = (nil, nil)
    }
}

/// The floating panel behind Video > Adjust Picture….
struct AdjustmentsView: View {
    @State var values: Adjustments
    let onChange: (Adjustments) -> Void

    var body: some View {
        Form {
            Slider(value: $values.brightness, in: -0.5...0.5) { Text("Brightness") }
            Slider(value: $values.contrast, in: 0...2) { Text("Contrast") }
            Slider(value: $values.saturation, in: 0...2) { Text("Saturation") }
            Slider(value: $values.gamma, in: 0.4...2.5) { Text("Gamma") }
            Button("Reset") { values = Adjustments() }
        }
        .padding()
        .frame(width: 320)
        .onChange(of: values) { onChange(values) }
    }
}
