import AppKit
import WebKit
import DocumentCore

@MainActor
private final class EditorContentView: NSView {
    var topInsetChanged: ((CGFloat) -> Void)?
    private var previousInset: CGFloat = -1

    override func layout() {
        super.layout()
        let inset = safeAreaInsets.top
        if inset != previousInset {
            previousInset = inset
            topInsetChanged?(inset)
        }
    }
}

@MainActor
final class EditorWindowController: NSWindowController, WKScriptMessageHandlerWithReply, WKNavigationDelegate, NSWindowDelegate, NSToolbarDelegate, NSMenuDelegate {
    weak var markdown: MarkdownDocument?
    private(set) var workspace: URL?
    let webView: WKWebView
    private let resources: ResourceHandler
    private let sidebar = FolderSidebar()
    private let split = NSSplitViewController()
    private let status = NSTextField(labelWithString: "Loading…")
    private var sidebarItem: NSSplitViewItem!
    private var appearanceObservation: NSKeyValueObservation?
    private var crashes = 0
    private var disposed = false
    private var laidOut = false
    private var bibliographyMessage: String?
    private var currentLine = 1
    private var topInset: CGFloat = 0
    #if DEBUG
    private(set) var nativeChangeTimings: [Double] = []
    #endif
    private var invocations: [UUID: CheckedContinuation<Any?, Error>] = [:]
    private var deadlines: [UUID: Task<Void, Never>] = [:]
    private(set) var isReady = false
    private(set) var recovering = false
    private(set) var canUndo = false
    private(set) var canRedo = false
    var initialized: (() -> Void)?

    init(document: MarkdownDocument? = nil, workspace: URL? = nil) {
        markdown = document
        self.workspace = document?.workspace ?? workspace
        let root = Bundle.main.resourceURL!.appendingPathComponent("Web", isDirectory: true)
        resources = ResourceHandler(root: root)
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.setURLSchemeHandler(resources, forURLScheme: "coflat")
        webView = WKWebView(frame: .zero, configuration: config)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 850),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        super.init(window: window)
        window.delegate = self
        window.minSize = NSSize(width: 650, height: 400)
        window.title = document?.displayName ?? workspace?.lastPathComponent ?? "Coflat"
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.backgroundColor = .textBackgroundColor
        window.tabbingIdentifier = self.workspace?.path ?? "Coflat.Documents"
        window.tabbingMode = .preferred
        setupContent()
        let toolbar = NSToolbar(identifier: "Coflat.Toolbar")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        window.toolbar = toolbar
        window.toolbarStyle = .unified
        // Apply sizing after installing the view controller, which can resize
        // the window to its minimum. Use a fresh autosave key for the new default.
        let frameName = "Coflat.DocumentWindow.v2"
        if !window.setFrameUsingName(frameName) {
            let available = (window.screen ?? NSScreen.main)?.visibleFrame.size ?? NSSize(width: 1200, height: 850)
            window.setContentSize(NSSize(width: min(1200, available.width), height: min(850, available.height)))
            window.center()
        }
        window.setFrameAutosaveName(frameName)
        // Folder windows have no document, editor, or recovery draft until a file is opened.
        guard document != nil else { return }
        webView.navigationDelegate = self
        webView.configuration.userContentController.addScriptMessageHandler(self, contentWorld: .page, name: "coflat")
        webView.underPageBackgroundColor = .textBackgroundColor
        #if DEBUG
        webView.isInspectable = ProcessInfo.processInfo.environment["COFLAT_INSPECTOR"] == "1"
        #endif
        appearanceObservation = window.observe(\.effectiveAppearance, options: [.new]) { [weak self] _, _ in
            Task { @MainActor in self?.updateAppearance() }
        }
        webView.load(URLRequest(url: URL(string: "coflat://app/index.html")!))
    }

    required init?(coder: NSCoder) { fatalError("Programmatic window") }

    override func showWindow(_ sender: Any?) {
        super.showWindow(sender)
        if !laidOut {
            window?.contentView?.layoutSubtreeIfNeeded()
            split.splitView.setPosition(240, ofDividerAt: 0)
            laidOut = true
        }
    }

    private func setupContent() {
        sidebar.openFile = { [weak self] url in
            guard let self else { return }
            (NSApp.delegate as? AppDelegate)?.open(url, workspace: self.workspace, alongside: self.window)
        }
        sidebar.setFolder(workspace)
        sidebarItem = NSSplitViewItem(sidebarWithViewController: sidebar)
        sidebarItem.minimumThickness = 200
        sidebarItem.maximumThickness = 360
        sidebarItem.isCollapsed = workspace == nil
        split.addSplitViewItem(sidebarItem)
        let editorContainer = NSViewController()
        let container = EditorContentView()
        container.topInsetChanged = { [weak self] inset in
            guard let self else { return }
            self.topInset = inset
            self.updateTopInset()
        }
        // Blend the live, scrolling document beneath the toolbar. No mirrored
        // background extension is involved.
        let background = NSVisualEffectView()
        background.material = .titlebar
        background.blendingMode = .withinWindow
        // Keep the lighter material when unfocused; native toolbar controls
        // still dim normally. Only fade the backdrop, never the controls.
        background.state = .active
        background.alphaValue = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency ? 1 : 0.85
        background.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(background)
        NSLayoutConstraint.activate([
            background.topAnchor.constraint(equalTo: container.topAnchor),
            background.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            background.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            background.bottomAnchor.constraint(equalTo: container.safeAreaLayoutGuide.topAnchor)
        ])
        status.font = .systemFont(ofSize: 11)
        status.textColor = .secondaryLabelColor
        if markdown != nil {
            webView.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(webView, positioned: .below, relativeTo: background)
            status.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(status)
            NSLayoutConstraint.activate([
                webView.topAnchor.constraint(equalTo: container.topAnchor),
                webView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
                webView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
                webView.bottomAnchor.constraint(equalTo: status.topAnchor, constant: -5),
                status.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 14),
                status.bottomAnchor.constraint(equalTo: container.safeAreaLayoutGuide.bottomAnchor, constant: -6),
                status.trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor, constant: -10)
            ])
        }
        // Transparent titlebars do not reliably draw AppKit's titlebar separator.
        // Keep a native separator at the content edge.
        let separator = NSBox()
        separator.boxType = .separator
        separator.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(separator)
        NSLayoutConstraint.activate([
            separator.topAnchor.constraint(equalTo: container.safeAreaLayoutGuide.topAnchor),
            separator.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            separator.heightAnchor.constraint(equalToConstant: 1)
        ])
        editorContainer.view = container
        let editorItem = NSSplitViewItem(viewController: editorContainer)
        editorItem.minimumThickness = 900
        split.addSplitViewItem(editorItem)
        window?.contentViewController = split
    }

    func setWorkspace(_ url: URL) {
        workspace = url
        markdown?.workspace = url
        window?.tabbingIdentifier = url.path
        sidebar.setFolder(url)
        sidebarItem.isCollapsed = false
        markdown?.checkpoint()
    }

    func initialDocument() -> [String: Any] {
        guard let markdown else { return [:] }
        window?.contentView?.layoutSubtreeIfNeeded()
        return ["source": markdown.mirror.buffer.text, "session": markdown.mirror.session,
                "position": markdown.position, "dark": isDark, "plainText": markdown.fileType == "public.plain-text", "topInset": topInset,
                "diagnostics": (NSApp.delegate as? AppDelegate)?.testing == true]
    }

    private func updateTopInset() {
        guard isReady else { return }
        Task { @MainActor in
            try? await call("window.coflat.setTopInset(inset)", arguments: ["inset": topInset])
        }
    }

    var isDark: Bool { window?.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping (Any?, String?) -> Void) {
        guard message.frameInfo.isMainFrame, message.frameInfo.securityOrigin.host == "app",
              let body = message.body as? [String: Any], let type = body["type"] as? String, let markdown else {
            replyHandler(nil, "Invalid editor message"); return
        }
        if type == "ready" {
            markdown.restartSession()
            resources.reset()
            isReady = false
            replyHandler(initialDocument(), nil)
            return
        }
        guard body["session"] as? String == markdown.mirror.session else {
            replyHandler(nil, DocumentError.staleRevision.localizedDescription); return
        }
        do {
            switch type {
            case "initialized":
                isReady = true; recovering = false
                updateTopInset()
                updateStatus()
                if crashes > 0 { notice("Editor restored from the latest synchronized text. Undo history was reset.") }
                initialized?()
            case "change":
                guard let base = body["baseRevision"] as? Int, let revision = body["revision"] as? Int,
                      let changes = body["changes"] else { throw DocumentError.invalidChange }
                let edits = try JSONDecoder().decode([TextEdit].self, from: JSONSerialization.data(withJSONObject: changes))
                #if DEBUG
                let started = CFAbsoluteTimeGetCurrent()
                #endif
                try markdown.acceptChanges(session: markdown.mirror.session, base: base, revision: revision, changes: edits)
                #if DEBUG
                if (NSApp.delegate as? AppDelegate)?.testing == true {
                    nativeChangeTimings.append((CFAbsoluteTimeGetCurrent() - started) * 1000)
                    if nativeChangeTimings.count > 200 { nativeChangeTimings.removeFirst() }
                }
                #endif
            case "resynchronize":
                guard let source = body["source"] as? String, let revision = body["revision"] as? Int else { throw DocumentError.invalidChange }
                try markdown.synchronize(session: markdown.mirror.session, revision: revision, source: source)
            case "status":
                markdown.position = body["position"] as? Int ?? markdown.position
                canUndo = body["canUndo"] as? Bool ?? false
                canRedo = body["canRedo"] as? Bool ?? false
                updateStatus(line: body["line"] as? Int)
            case "textResource", "imageResource":
                guard let path = body["path"] as? String else { throw DocumentError.inaccessibleResource }
                let file = try ResourceAccess.resolve(path, document: markdown.fileURL, root: markdown.resourceRoot)
                if type == "imageResource" { replyHandler(resources.authorize(file), nil); return }
                Task { @MainActor in
                    do {
                        let text = try await Task.detached(priority: .userInitiated) { try String(contentsOf: file, encoding: .utf8) }.value
                        replyHandler(text, nil)
                    } catch { replyHandler(nil, error.localizedDescription) }
                }
                return
            case "openLink":
                guard let value = body["url"] as? String, let url = URL(string: value), ["https", "http", "mailto"].contains(url.scheme ?? "")
                else { throw DocumentError.inaccessibleResource }
                NSWorkspace.shared.open(url)
            case "bibliography":
                if let info = body["status"] as? [String: Any] {
                    bibliographyMessage = info["message"] as? String
                    updateStatus()
                }
            default: throw DocumentError.invalidChange
            }
            replyHandler(true, nil)
        } catch { replyHandler(nil, error.localizedDescription) }
    }

    @discardableResult
    func call(_ body: String, arguments: [String: Any] = [:], timeout: Double = 15) async throws -> Any? {
        guard !disposed else { throw CocoaError(.userCancelled) }
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Any?, Error>) in
            let id = UUID()
            invocations[id] = continuation
            deadlines[id] = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: .seconds(timeout)) } catch { return }
                guard let self, let pending = invocations.removeValue(forKey: id) else { return }
                deadlines.removeValue(forKey: id)
                isReady = false; recovering = true
                status.stringValue = "Editor not responding. Save As to keep your synchronized text."
                pending.resume(throwing: DocumentError.editorTimeout)
            }
            webView.callAsyncJavaScript(body, arguments: arguments, in: nil, in: .page) { [weak self] result in
                guard let self, let pending = invocations.removeValue(forKey: id) else { return }
                deadlines.removeValue(forKey: id)?.cancel()
                switch result {
                case .success(let value): pending.resume(returning: value)
                case .failure(let error): pending.resume(throwing: error)
                }
            }
        }
    }

    func flush(hold: Bool = false) async throws {
        guard isReady, let markdown else { throw DocumentError.notReady }
        guard let result = try await call("return await window.coflat.snapshot(hold)", arguments: ["hold": hold]) as? [String: Any],
              let source = result["source"] as? String, let session = result["session"] as? String,
              let revision = result["revision"] as? Int, session == markdown.mirror.session,
              revision <= markdown.mirror.revision else { throw DocumentError.staleRevision }
        // A newer native revision can already have arrived while the JS reply was in flight.
        if revision == markdown.mirror.revision, !sameSource(source, markdown.mirror.buffer.text) { throw DocumentError.staleRevision }
        markdown.position = result["position"] as? Int ?? markdown.position
    }

    func releaseInput() {
        Task { @MainActor in try? await call("window.coflat.release()") }
    }

    func command(_ name: String) {
        guard isReady else { return }
        Task { @MainActor in
            do { try await call("return window.coflat.command(name)", arguments: ["name": name]) }
            catch { markdown?.presentError(error) }
        }
    }

    func notice(_ message: String) {
        Task { @MainActor in try? await call("window.coflat.notice(message)", arguments: ["message": message]) }
    }

    func reloadSource() {
        guard let markdown else { return }
        markdown.restartSession()
        resources.reset()
        isReady = false
        Task { @MainActor in
            do { try await call("window.coflat.initialize(initial)", arguments: ["initial": initialDocument()]) }
            catch { markdown.presentError(error) }
        }
    }

    func updateStatus(line: Int? = nil) {
        guard let markdown else { return }
        if recovering && !isReady { return }
        if let line { currentLine = line }
        let state = markdown.isDocumentEdited ? "Edited" : "Saved"
        status.stringValue = "\(markdown.fileURL == nil ? "Untitled" : state)  ·  UTF-8  ·  Line \(currentLine)"
        if let bibliographyMessage { status.stringValue += "  ·  \(bibliographyMessage)" }
        window?.representedURL = markdown.fileURL
        if let url = markdown.fileURL { sidebar.select(url) }
    }

    private func updateAppearance() {
        webView.underPageBackgroundColor = .textBackgroundColor
        guard isReady else { return }
        Task { @MainActor in try? await call("window.coflat.appearance(dark)", arguments: ["dark": isDark]) }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        isReady = false; recovering = true; crashes += 1
        markdown?.checkpoint()
        markdown?.restartSession()
        resources.reset()
        if crashes <= 2 { webView.reload() }
        else {
            let alert = NSAlert()
            alert.messageText = "The editor could not stay open"
            alert.informativeText = "Your synchronized text is retained. You can retry, or save a copy before closing."
            alert.addButton(withTitle: "Save Copy…")
            alert.addButton(withTitle: "Retry")
            alert.addButton(withTitle: "Cancel")
            guard let window else { return }
            alert.beginSheetModal(for: window) { [weak self] response in
                if response == .alertFirstButtonReturn { self?.markdown?.saveAs(nil) }
                else if response == .alertSecondButtonReturn { self?.crashes = 0; webView.reload() }
            }
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if navigationAction.request.url?.scheme == "coflat", navigationAction.request.url?.host == "app" { decisionHandler(.allow) }
        else { decisionHandler(.cancel) }
    }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        status.stringValue = "Editor failed to load: \(error.localizedDescription)"
    }
    func windowDidBecomeKey(_ notification: Notification) {
        updateStatus()
        (NSApp.delegate as? AppDelegate)?.rememberSession()
    }
    func windowWillClose(_ notification: Notification) {
        if markdown == nil {
            dispose()
            (NSApp.delegate as? AppDelegate)?.workspaceDidClose(self)
        }
    }
    @objc func toggleSidebar(_ sender: Any?) { sidebarItem.animator().isCollapsed.toggle() }
    @objc func openFolder(_ sender: Any?) { (NSApp.delegate as? AppDelegate)?.openFolder(sender) }
    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { [.init("sidebarMenu"), .sidebarTrackingSeparator, .flexibleSpace] }
    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { [.flexibleSpace] + toolbarAllowedItemIdentifiers(toolbar) }
    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier, willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        guard identifier.rawValue == "sidebarMenu" else { return nil }
        let item = NSMenuToolbarItem(itemIdentifier: identifier)
        item.label = "Sidebar"
        item.toolTip = "Sidebar and Folder Options"
        item.image = NSImage(systemSymbolName: "sidebar.left", accessibilityDescription: item.toolTip)
        item.isBordered = true
        item.visibilityPriority = .high
        item.showsIndicator = true
        let menu = NSMenu(title: "Sidebar")
        menu.delegate = self
        menu.autoenablesItems = false
        let toggle = NSMenuItem(title: "Hide Sidebar", action: #selector(toggleSidebar), keyEquivalent: "")
        toggle.target = self
        toggle.image = NSImage(systemSymbolName: "sidebar.left", accessibilityDescription: nil)
        menu.addItem(toggle)
        menu.addItem(.separator())
        let open = NSMenuItem(title: "Open Folder…", action: #selector(openFolder), keyEquivalent: "")
        open.target = self
        open.image = NSImage(systemSymbolName: "folder.badge.plus", accessibilityDescription: nil)
        menu.addItem(open)
        menuNeedsUpdate(menu)
        item.menu = menu
        return item
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.items.first?.title = sidebarItem.isCollapsed ? "Show Sidebar" : "Hide Sidebar"
        menu.items.first?.isEnabled = workspace != nil
    }

    func dispose() {
        guard !disposed else { return }; disposed = true
        deadlines.values.forEach { $0.cancel() }; deadlines.removeAll()
        let pending = invocations.values
        invocations.removeAll()
        pending.forEach { $0.resume(throwing: CocoaError(.userCancelled)) }
        appearanceObservation?.invalidate(); appearanceObservation = nil
        sidebar.dispose(); resources.dispose()
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "coflat", contentWorld: .page)
        webView.stopLoading(); webView.navigationDelegate = nil
        initialized = nil
    }
}
