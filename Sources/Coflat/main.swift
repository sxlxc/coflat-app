import AppKit

MainActor.assumeIsolated {
    #if DEBUG
    if ProcessInfo.processInfo.arguments.contains("--integration-test") {
        UserDefaults.standard.register(defaults: ["ApplePersistenceIgnoreState": true])
    }
    #endif
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.regular)
    withExtendedLifetime(delegate) { app.run() }
}
