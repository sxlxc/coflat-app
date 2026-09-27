import AppKit
import WebKit
import DocumentCore

@MainActor
final class EditorWindowController: NSWindowController, WKScriptMessageHandlerWithReply, WKNavigationDelegate, NSWindowDelegate, NSToolbarDelegate {
    weak var markdown: MarkdownDocument?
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

    init(document: MarkdownDocument) {
        markdown = document
        let root = Bundle.main.resourceURL!.appendingPathComponent("Web", isDirectory: true)
        resources = ResourceHandler(root: root)
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.setURLSchemeHandler(resources, forURLScheme: "coflat")
        webView = WKWebView(frame: .zero, configuration: config)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 800),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        super.init(window: window)
        window.delegate = self
        window.minSize = NSSize(width: 650, height: 400)
        window.title = document.displayName
        window.titlebarAppearsTransparent = true
        window.tabbingIdentifier = document.workspace?.path ?? "Coflat.Documents"
        window.tabbingMode = .preferred
        if !window.setFrameUsingName("Coflat.DocumentWindow") { window.center() }
        window.setFrameAutosaveName("Coflat.DocumentWindow")
        setupContent()
        let toolbar = NSToolbar(identifier: "Coflat.Toolbar")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        window.toolbar = toolbar
        window.toolbarStyle = .unified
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
            split.splitView.setPosition(220, ofDividerAt: 0)
            laidOut = true
        }
    }

    private func setupContent() {
        sidebar.openFile = { [weak self] url in
            guard let self else { return }
            (NSApp.delegate as? AppDelegate)?.open(url, workspace: self.markdown?.workspace, alongside: self.window)
        }
        sidebar.setFolder(markdown?.workspace)
        sidebarItem = NSSplitViewItem(sidebarWithViewController: sidebar)
        sidebarItem.minimumThickness = 160
        sidebarItem.maximumThickness = 360
        sidebarItem.isCollapsed = markdown?.workspace == nil
        split.addSplitViewItem(sidebarItem)
        let editorContainer = NSViewController()
        let container = NSView()
        status.font = .systemFont(ofSize: 11)
        status.textColor = .secondaryLabelColor
        for child in [webView, status] { child.translatesAutoresizingMaskIntoConstraints = false; container.addSubview(child) }
        NSLayoutConstraint.activate([
            webView.topAnchor.constraint(equalTo: container.topAnchor), webView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: container.trailingAnchor), webView.bottomAnchor.constraint(equalTo: status.topAnchor, constant: -5),
            status.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 14), status.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -6),
            status.trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor, constant: -10)
        ])
        editorContainer.view = container
        split.addSplitViewItem(NSSplitViewItem(viewController: editorContainer))
        window?.contentViewController = split
    }

    func setWorkspace(_ url: URL) {
        markdown?.workspace = url
        window?.tabbingIdentifier = url.path
        sidebar.setFolder(url)
        sidebarItem.isCollapsed = false
        markdown?.checkpoint()
    }

    func initialDocument() -> [String: Any] {
        guard let markdown else { return [:] }
        return ["source": markdown.mirror.buffer.text, "session": markdown.mirror.session,
                "position": markdown.position, "dark": isDark,
                "diagnostics": (NSApp.delegate as? AppDelegate)?.testing == true]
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
    @objc func toggleSidebar(_ sender: Any?) { sidebarItem.animator().isCollapsed.toggle() }
    @objc func openFolder(_ sender: Any?) { (NSApp.delegate as? AppDelegate)?.openFolder(sender) }
    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { [.toggleSidebar, .init("openFolder"), .flexibleSpace] }
    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { [.toggleSidebar, .init("openFolder"), .flexibleSpace] }
    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier, willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        let item = NSToolbarItem(itemIdentifier: identifier)
        if identifier == .toggleSidebar {
            item.label = "Toggle Sidebar"; item.image = NSImage(systemSymbolName: "sidebar.left", accessibilityDescription: item.label)
            item.target = self; item.action = #selector(toggleSidebar)
        } else if identifier.rawValue == "openFolder" {
            item.label = "Open Folder"; item.image = NSImage(systemSymbolName: "folder.badge.plus", accessibilityDescription: item.label)
            item.target = self; item.action = #selector(openFolder)
        }
        return item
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
