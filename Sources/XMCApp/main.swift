import AppKit

let arguments = LaunchArguments(CommandLine.arguments)
MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate(arguments: arguments)
    app.delegate = delegate // weak: `delegate` stays alive because run() does not return
    app.setActivationPolicy(.regular)
    withExtendedLifetime(delegate) { app.run() }
}
