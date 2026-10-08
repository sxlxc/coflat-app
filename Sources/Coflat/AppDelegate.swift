import AppKit
import DocumentCore
import UniformTypeIdentifiers

@MainActor
final class DocumentController: NSDocumentController {
    override var defaultType: String? { "net.daringfireball.markdown" }
    override func documentClass(forType typeName: String) -> AnyClass? { MarkdownDocument.self }
    override func typeForContents(of url: URL) throws -> String {
        ["md", "markdown"].contains(url.pathExtension.lowercased()) ? "net.daringfireball.markdown" : UTType.plainText.identifier
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation, NSMenuDelegate {
    let documents = DocumentController()
    var terminating = false
    #if DEBUG
    let testing = ProcessInfo.processInfo.arguments.contains("--integration-test")
    #else
    let testing = false
    #endif
    private var restoring = false
    private var workspaceWindows: [EditorWindowController] = []

    var current: EditorWindowController? { NSApp.keyWindow?.windowController as? EditorWindowController }

    func applicationDidFinishLaunching(_ notification: Notification) {
        documents.autosavingDelay = 2
        buildMenus()
        #if DEBUG
        if testing { Task { await IntegrationTests.run(app: self) }; return }
        #endif
        Task { await restoreSession() }
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldOpenUntitledFile(_ sender: NSApplication) -> Bool { false }
    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool { true }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    @objc func newDocument(_ sender: Any?) {
        _ = makeDocument(workspace: current?.workspace, alongside: current?.window)
    }

    @discardableResult
    func makeDocument(workspace: URL? = nil, alongside: NSWindow? = nil) -> MarkdownDocument {
        let document = MarkdownDocument()
        document.fileType = documents.defaultType
        document.workspace = workspace
        documents.addDocument(document)
        document.makeWindowControllers()
        if let alongside, let window = document.editorController?.window { alongside.addTabbedWindow(window, ordered: .above) }
        document.showWindows()
        if let placeholder = alongside?.windowController as? EditorWindowController, placeholder.markdown == nil {
            placeholder.close()
        }
        return document
    }

    func open(_ url: URL, workspace: URL?, alongside: NSWindow?) {
        Task { _ = await load(url, workspace: workspace, alongside: alongside) }
    }

    @discardableResult
    func load(_ url: URL, workspace: URL?, alongside: NSWindow?, position: Int = 0) async -> MarkdownDocument? {
        let canonical = url.standardizedFileURL.resolvingSymlinksInPath()
        let workspace = workspace?.standardizedFileURL.resolvingSymlinksInPath()
        do {
            let (opened, alreadyOpen) = try await documents.openDocument(withContentsOf: canonical, display: false)
            guard let document = opened as? MarkdownDocument else { return nil }
            if !alreadyOpen {
                document.workspace = workspace
                document.position = position
            }
            if alreadyOpen, let workspace, document.workspace != workspace,
               let controller = document.editorController {
                do { try await controller.flush(hold: true) }
                catch { controller.releaseInput(); throw error }
                controller.setWorkspace(workspace)
            }
            if document.windowControllers.isEmpty { document.makeWindowControllers() }
            if !alreadyOpen, let alongside, let window = document.editorController?.window {
                alongside.addTabbedWindow(window, ordered: .above)
            }
            document.showWindows()
            if let placeholder = alongside?.windowController as? EditorWindowController, placeholder.markdown == nil {
                placeholder.close()
            }
            if !alreadyOpen, let placeholder = (alongside?.windowController as? EditorWindowController)?.markdown,
               placeholder.fileURL == nil, !placeholder.isDocumentEdited, placeholder.mirror.buffer.text.isEmpty {
                placeholder.close()
            }
            rememberSession()
            return document
        } catch {
            if testing { print("OPEN FAILED \(canonical.path): \(error)") }
            else { NSApp.presentError(error) }
            return nil
        }
    }

    @objc func openDocument(_ sender: Any?) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.text]
        panel.allowsOtherFileTypes = true
        panel.allowsMultipleSelection = true
        panel.begin { [weak self] result in
            guard result == .OK, let self else { return }
            for url in panel.urls { self.open(url, workspace: self.current?.workspace, alongside: self.current?.window) }
        }
    }

    @objc func openFolder(_ sender: Any?) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "Open Folder"
        panel.begin { [weak self] result in
            guard result == .OK, let url = panel.url?.resolvingSymlinksInPath(), let self else { return }
            self.openWorkspace(url)
        }
    }

    @discardableResult
    func openWorkspace(_ url: URL) -> EditorWindowController {
        let folder = url.standardizedFileURL.resolvingSymlinksInPath()
        let documentWindows = documents.documents.compactMap { ($0 as? MarkdownDocument)?.editorController }
        if let existing = (documentWindows + workspaceWindows).first(where: { $0.workspace == folder }) {
            existing.showWindow(nil)
            return existing
        }
        let previous = current
        let controller = EditorWindowController(workspace: folder)
        workspaceWindows.append(controller)
        controller.showWindow(nil)
        if let placeholder = previous?.markdown, placeholder.fileURL == nil,
           !placeholder.isDocumentEdited, placeholder.mirror.buffer.text.isEmpty {
            placeholder.close()
        }
        return controller
    }

    func workspaceDidClose(_ controller: EditorWindowController) {
        workspaceWindows.removeAll { $0 === controller }
        rememberSession()
    }

    func application(_ sender: NSApplication, openFiles filenames: [String]) {
        for file in filenames { open(URL(fileURLWithPath: file), workspace: nil, alongside: current?.window) }
        sender.reply(toOpenOrPrint: .success)
    }

    @objc func editorCommand(_ sender: NSMenuItem) { current?.command(sender.representedObject as? String ?? "") }
    @objc func toggleSidebar(_ sender: Any?) { current?.toggleSidebar(sender) }

    @objc func openRecent(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        open(url, workspace: nil, alongside: current?.window)
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu.title == "Open Recent" else { return }
        menu.removeAllItems()
        for url in documents.recentDocumentURLs {
            let item = NSMenuItem(title: url.lastPathComponent, action: #selector(openRecent), keyEquivalent: "")
            item.target = self; item.representedObject = url; item.toolTip = url.path
            menu.addItem(item)
        }
        if !menu.items.isEmpty { menu.addItem(.separator()) }
        let clear = NSMenuItem(title: "Clear Menu", action: #selector(NSDocumentController.clearRecentDocuments(_:)), keyEquivalent: "")
        clear.target = documents; menu.addItem(clear)
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(editorCommand) {
            switch menuItem.representedObject as? String {
            case "undo": return current?.nativeSearch.fieldEditor.map { $0.undoManager?.canUndo == true } ?? (current?.canUndo == true)
            case "redo": return current?.nativeSearch.fieldEditor.map { $0.undoManager?.canRedo == true } ?? (current?.canRedo == true)
            case "selectAll": return current?.nativeSearch.fieldEditor != nil || current?.isReady == true
            case "find": return current?.markdown != nil
            default: return current?.isReady == true
            }
        }
        if menuItem.action == #selector(toggleSidebar) { return current?.canToggleSidebar == true }
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if testing { return .terminateNow }
        terminating = true
        rememberSession(force: true)
        documents.closeAllDocuments(withDelegate: self, didCloseAllSelector: #selector(documentsClosed(_:didCloseAll:contextInfo:)), contextInfo: nil)
        return .terminateLater
    }

    @objc func documentsClosed(_ controller: NSDocumentController, didCloseAll: Bool, contextInfo: UnsafeMutableRawPointer?) {
        if !didCloseAll { terminating = false }
        NSApp.reply(toApplicationShouldTerminate: didCloseAll)
    }

    func rememberSession(force: Bool = false) {
        guard !testing, !restoring, !terminating || force else { return }
        SessionStore.save(captureSession())
    }

    func captureSession() -> [WindowSession] {
        let controllers = documents.documents.compactMap { ($0 as? MarkdownDocument)?.editorController } + workspaceWindows
        var seen: Set<ObjectIdentifier> = []
        let sessions = controllers.compactMap { controller -> WindowSession? in
            guard let window = controller.window, !seen.contains(ObjectIdentifier(window)) else { return nil }
            let tabs = window.tabGroup?.windows ?? [window]
            tabs.forEach { seen.insert(ObjectIdentifier($0)) }
            let selected = (window.tabGroup?.selectedWindow?.windowController as? EditorWindowController) ?? controller
            let entries = tabs.compactMap { tab -> SessionEntry? in
                guard let document = (tab.windowController as? EditorWindowController)?.markdown, let file = document.fileURL else { return nil }
                return SessionEntry(file: file.path, workspace: document.workspace?.path, position: document.position)
            }
            guard !entries.isEmpty || controller.markdown == nil else { return nil }
            return WindowSession(documents: entries, workspace: controller.workspace?.path,
                                 selectedFile: selected.markdown?.fileURL?.path, frame: NSStringFromRect(window.frame),
                                 sidebarVisible: selected.fileSidebarVisible, expandedFolders: selected.expandedFolders,
                                 sidebarMode: selected.showingOutline ? "outline" : "files")
        }
        return sessions
    }

    func restoreWindows(_ sessions: [WindowSession]) async {
        let automaticTabbing = NSWindow.allowsAutomaticWindowTabbing
        NSWindow.allowsAutomaticWindowTabbing = false
        defer { NSWindow.allowsAutomaticWindowTabbing = automaticTabbing }
        for session in sessions {
            if session.documents.isEmpty, let path = session.workspace,
               FileManager.default.fileExists(atPath: path) {
                openWorkspace(URL(fileURLWithPath: path)).restoreLayout(session)
                continue
            }
            var previous: NSWindow?
            var active: EditorWindowController?
            for entry in session.documents where FileManager.default.fileExists(atPath: entry.file) {
                let document = await load(URL(fileURLWithPath: entry.file), workspace: entry.workspace.map { URL(fileURLWithPath: $0) }, alongside: previous, position: entry.position)
                guard let controller = document?.editorController, let window = controller.window else { continue }
                // Recovered documents may already be open in a different group.
                if let previous, previous !== window {
                    if previous.tabGroup !== window.tabGroup { previous.addTabbedWindow(window, ordered: .above) }
                } else if window.tabGroup?.windows.count ?? 0 > 1 {
                    window.moveTabToNewWindow(nil)
                }
                controller.restoreLayout(session)
                previous = window
                if entry.file == session.selectedFile { active = controller }
            }
            active?.showWindow(nil)
        }
    }

    func restoreSession() async {
        restoring = true
        let automaticTabbing = NSWindow.allowsAutomaticWindowTabbing
        NSWindow.allowsAutomaticWindowTabbing = false
        defer { NSWindow.allowsAutomaticWindowTabbing = automaticTabbing; restoring = false; rememberSession() }
        var restored: Set<String> = []
        var groups: [String: NSWindow] = [:]
        let recovery = RecoveryVault.records()
        for record in recovery.records {
            var removeOldRecord = true
            let file = record.file.map { URL(fileURLWithPath: $0) }
            let workspace = record.workspace.map { URL(fileURLWithPath: $0) }
            let group = record.workspace ?? "documents"
            if let file, record.source == record.baseline {
                if FileManager.default.fileExists(atPath: file.path), let document = await load(file, workspace: workspace, alongside: groups[group], position: record.position) {
                    restored.insert(file.path); groups[group] = document.editorController?.window
                }
            } else if record.source != record.baseline || !record.source.isEmpty {
                do {
                    let document = MarkdownDocument()
                    let type = try record.fileType ?? file.map { try documents.typeForContents(of: $0) } ?? "net.daringfireball.markdown"
                    try document.read(from: record.source, ofType: type)
                    document.fileType = type
                    document.workspace = workspace
                    document.position = record.position
                    let disk = file.flatMap { try? Data(contentsOf: $0) }
                    if let file, !restored.contains(file.path), disk == record.baseline || disk == record.source {
                        document.fileURL = file
                        restored.insert(file.path)
                    }
                    document.storage.withLock {
                        $0.saved = disk == record.source ? record.source : record.baseline
                        $0.savedText = (try? TextBuffer(data: $0.saved).text) ?? ""
                    }
                    document.updateChangeCount(.changeDone)
                    documents.addDocument(document)
                    document.makeWindowControllers()
                    if let previous = groups[group], let window = document.editorController?.window { previous.addTabbedWindow(window, ordered: .above) }
                    groups[group] = document.editorController?.window
                    document.showWindows()
                    if document.fileURL == nil && file != nil {
                        document.editorController?.initialized = { [weak document] in
                            document?.editorController?.notice("Recovered edits opened as a new document because the original file changed or moved. Save As to keep both versions.")
                        }
                    }
                    try await RecoveryVault.shared.write(document.recoverySnapshot())
                } catch {
                    removeOldRecord = false
                    NSApp.presentError(error)
                }
            }
            if removeOldRecord { await RecoveryVault.shared.remove(record.id) }
        }
        if !testing, let sessions = SessionStore.load() {
            await restoreWindows(sessions)
        } else if !testing {
            for entry in SessionStore.legacyDocuments() where !restored.contains(entry.file) && FileManager.default.fileExists(atPath: entry.file) {
                let group = entry.workspace ?? "documents"
                let document = await load(URL(fileURLWithPath: entry.file), workspace: entry.workspace.map { URL(fileURLWithPath: $0) }, alongside: groups[group], position: entry.position)
                groups[group] = document?.editorController?.window
            }
        }
        if documents.documents.isEmpty && workspaceWindows.isEmpty { newDocument(nil) }
        if let error = recovery.errors.first, !testing {
            NSApp.presentError(NSError(domain: "Coflat.Recovery", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Some recovery drafts could not be read.",
                NSLocalizedRecoverySuggestionErrorKey: "The affected files have been retained in \(RecoveryVault.directory.path). Other drafts were restored.",
                NSUnderlyingErrorKey: error
            ]))
        }
    }

    private func buildMenus() {
        let main = NSMenu()
        func submenu(_ name: String) -> NSMenu {
            let item = NSMenuItem(title: name, action: nil, keyEquivalent: "")
            let menu = NSMenu(title: name)
            item.submenu = menu; main.addItem(item)
            return menu
        }
        @discardableResult
        func item(_ menu: NSMenu, _ title: String, _ action: Selector?, _ key: String = "", target: AnyObject? = nil, modifiers: NSEvent.ModifierFlags = .command) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
            item.keyEquivalentModifierMask = modifiers
            item.target = target
            menu.addItem(item)
            return item
        }
        let app = submenu("Coflat")
        item(app, "About Coflat", #selector(NSApplication.orderFrontStandardAboutPanel(_:)))
        app.addItem(.separator())
        let services = NSMenu(title: "Services")
        item(app, "Services", nil).submenu = services
        NSApp.servicesMenu = services
        app.addItem(.separator())
        item(app, "Hide Coflat", #selector(NSApplication.hide(_:)), "h")
        item(app, "Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", modifiers: [.command, .option])
        item(app, "Show All", #selector(NSApplication.unhideAllApplications(_:)))
        app.addItem(.separator())
        item(app, "Quit Coflat", #selector(NSApplication.terminate(_:)), "q")
        let file = submenu("File")
        item(file, "New", #selector(newDocument), "n", target: self)
        item(file, "Open…", #selector(openDocument), "o", target: self)
        item(file, "Open Folder…", #selector(openFolder), "o", target: self, modifiers: [.command, .shift])
        let recent = NSMenu(title: "Open Recent")
        recent.delegate = self
        item(file, "Open Recent", nil).submenu = recent
        item(recent, "Clear Menu", #selector(NSDocumentController.clearRecentDocuments(_:)), target: documents)
        file.addItem(.separator())
        item(file, "Close", #selector(NSWindow.performClose(_:)), "w")
        item(file, "Save", #selector(NSDocument.save(_:)), "s")
        item(file, "Save As…", #selector(NSDocument.saveAs(_:)), "s", modifiers: [.command, .shift])
        item(file, "Revert to Saved…", #selector(NSDocument.revertToSaved(_:)))
        let edit = submenu("Edit")
        for (title, command, key, modifiers) in [("Undo", "undo", "z", NSEvent.ModifierFlags.command), ("Redo", "redo", "z", [.command, .shift])] {
            item(edit, title, #selector(editorCommand), key, target: self, modifiers: modifiers).representedObject = command
        }
        edit.addItem(.separator())
        item(edit, "Cut", #selector(NSText.cut(_:)), "x")
        item(edit, "Copy", #selector(NSText.copy(_:)), "c")
        item(edit, "Paste", #selector(NSText.paste(_:)), "v")
        item(edit, "Select All", #selector(editorCommand), "a", target: self).representedObject = "selectAll"
        edit.addItem(.separator())
        item(edit, "Find…", #selector(editorCommand), "f", target: self).representedObject = "find"
        item(edit, "Find Next", #selector(editorCommand), "g", target: self).representedObject = "findNext"
        item(edit, "Find Previous", #selector(editorCommand), "g", target: self, modifiers: [.command, .shift]).representedObject = "findPrevious"
        let view = submenu("View")
        item(view, "Toggle Sidebar", #selector(toggleSidebar), "s", target: self, modifiers: [.command, .control])
        item(view, "Show Tab Bar", #selector(NSWindow.toggleTabBar(_:)))
        item(view, "Enter Full Screen", #selector(NSWindow.toggleFullScreen(_:)), "f", modifiers: [.command, .control])
        let window = submenu("Window")
        item(window, "Minimize", #selector(NSWindow.miniaturize(_:)), "m")
        item(window, "Zoom", #selector(NSWindow.performZoom(_:)))
        item(window, "Show Next Tab", #selector(NSWindow.selectNextTab(_:)), "]", modifiers: [.command, .shift])
        item(window, "Show Previous Tab", #selector(NSWindow.selectPreviousTab(_:)), "[", modifiers: [.command, .shift])
        item(window, "Move Tab to New Window", #selector(NSWindow.moveTabToNewWindow(_:)))
        item(window, "Bring All to Front", #selector(NSApplication.arrangeInFront(_:)))
        NSApp.windowsMenu = window
        NSApp.mainMenu = main
    }
}
