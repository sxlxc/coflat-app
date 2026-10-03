import AppKit

/// Route app-wide Find shortcuts before the source editor's local event monitor,
/// which otherwise opens its own independent find panel.
@MainActor
final class CoflatApplication: NSApplication {
    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown,
           let editor = keyWindow?.windowController as? EditorWindowController,
           editor.isCodeMode, editor.isReady,
           let textView = editor.codeEditor?.controller.textView,
           keyWindow?.firstResponder === textView {
            let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            switch (event.charactersIgnoringModifiers?.lowercased(), modifiers) {
            case ("f", .command): editor.command("find"); return
            case ("g", .command): editor.command("findNext"); return
            case ("g", [.command, .shift]): editor.command("findPrevious"); return
            default: break
            }
        }
        super.sendEvent(event)
    }
}

MainActor.assumeIsolated {
    #if DEBUG
    if ProcessInfo.processInfo.arguments.contains("--integration-test") {
        UserDefaults.standard.register(defaults: ["ApplePersistenceIgnoreState": true])
    }
    #endif
    let app = CoflatApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.regular)
    withExtendedLifetime(delegate) { app.run() }
}
