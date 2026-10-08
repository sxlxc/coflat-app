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
    private(set) var isCodeMode = false
    private(set) var codeEditor: NativeCodeEditor?
    private var editorHost: NSView?
    private var editorContainerController: NSViewController?
    private var webLoaded = false
    private var switchingMode = false
    private var pendingSelection: NSRange?
    private var modePreferenceURL: URL?
    private var modeControl: NSSegmentedControl?
    private let codeNotice = NSTextField(wrappingLabelWithString: "")
    private var codeNotices: [String: String] = [:]
    var supportsCoflat: Bool { markdown?.fileType != "public.plain-text" && markdown != nil }
    private let resources: ResourceHandler
    private let sidebar = FolderSidebar()
    private let sidebarContainer = NSViewController()
    private(set) lazy var nativeSearch = NativeSearch(owner: self)
    private(set) lazy var documentOutline = DocumentOutline(owner: self)
    private(set) var showingOutline = false
    private var previousSidebarLayout: (visible: Bool, width: CGFloat)?
    private let split = NSSplitViewController()
    private var sidebarItem: NSSplitViewItem!
    private var appearanceObservation: NSKeyValueObservation?
    private var crashes = 0
    private var disposed = false
    private var laidOut = false
    private var bibliographyMessage: String?
    private var topInset: CGFloat = 0
    #if DEBUG
    private(set) var nativeChangeTimings: [Double] = []
    #endif
    enum EditorState { case loading, ready, unresponsive, recovering, disposed }
    private(set) var editorState: EditorState = .loading {
        didSet {
            if editorState != .ready { nativeSearch.editorUnavailable() }
            modeControl?.isEnabled = editorState == .ready && !switchingMode
            documentOutline.setAvailable(editorState == .ready && !isCodeMode)
        }
    }
    var isReady: Bool { editorState == .ready }
    private lazy var rpc: EditorRPC = {
        let rpc = EditorRPC(webView: webView)
        rpc.synchronizationTimedOut = { [weak self] in self?.editorDidStall() }
        return rpc
    }()
    private let recoveryBar = NSStackView()
    private(set) var canUndo = false
    private(set) var canRedo = false
    var initialized: (() -> Void)?

    init(document: MarkdownDocument? = nil, workspace: URL? = nil) {
        markdown = document
        modePreferenceURL = document?.fileURL
        isCodeMode = document?.fileType == "public.plain-text" || document?.fileURL.map {
            UserDefaults.standard.dictionary(forKey: "nativeCodeModes.v1")?[$0.path] as? Bool == true
        } == true
        self.workspace = document?.workspace ?? workspace
        let root = Bundle.main.resourceURL!.appendingPathComponent("Web", isDirectory: true)
        resources = ResourceHandler(root: root)
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.setURLSchemeHandler(resources, forURLScheme: "coflat")
        webView = WKWebView(frame: .zero, configuration: config)
        let window = DocumentWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 850),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        super.init(window: window)
        window.delegate = self
        window.minSize = NSSize(width: 650, height: 400)
        window.title = document?.displayName ?? workspace?.lastPathComponent ?? "Coflat"
        window.titlebarAppearsTransparent = false
        // Draw a stable content edge below; AppKit's separator changes on hover.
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
        if isCodeMode { activateCodeEditor() }
        else { webView.load(URLRequest(url: URL(string: "coflat://app/index.html")!)) }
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
        sidebarContainer.view = NSView()
        for child in [sidebar, nativeSearch, documentOutline] as [NSViewController] {
            sidebarContainer.addChild(child)
            child.view.translatesAutoresizingMaskIntoConstraints = false
            sidebarContainer.view.addSubview(child.view)
            NSLayoutConstraint.activate([
                child.view.leadingAnchor.constraint(equalTo: sidebarContainer.view.leadingAnchor),
                child.view.trailingAnchor.constraint(equalTo: sidebarContainer.view.trailingAnchor),
                child.view.topAnchor.constraint(equalTo: sidebarContainer.view.topAnchor),
                child.view.bottomAnchor.constraint(equalTo: sidebarContainer.view.bottomAnchor),
            ])
        }
        nativeSearch.view.isHidden = true
        documentOutline.view.isHidden = true
        sidebarItem = NSSplitViewItem(sidebarWithViewController: sidebarContainer)
        sidebarItem.minimumThickness = 200
        sidebarItem.maximumThickness = 360
        sidebarItem.isCollapsed = workspace == nil
        split.addSplitViewItem(sidebarItem)
        let editorContainer = NSViewController()
        let container = EditorContentView()
        editorHost = container
        editorContainerController = editorContainer
        container.topInsetChanged = { [weak self] inset in
            guard let self else { return }
            self.topInset = inset
            self.updateTopInset()
        }
        // AppKit owns the toolbar's glass controls and scroll-edge background.
        // This clear view measures the drag band and the editor's scrolling inset.
        let toolbarRegion = NSView()
        (window as? DocumentWindow)?.toolbarDragRegion = toolbarRegion
        toolbarRegion.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(toolbarRegion)
        NSLayoutConstraint.activate([
            toolbarRegion.topAnchor.constraint(equalTo: container.topAnchor),
            toolbarRegion.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            toolbarRegion.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            toolbarRegion.bottomAnchor.constraint(equalTo: container.safeAreaLayoutGuide.topAnchor)
        ])
        if markdown != nil {
            webView.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(webView, positioned: .below, relativeTo: toolbarRegion)
            NSLayoutConstraint.activate([
                webView.topAnchor.constraint(equalTo: container.topAnchor),
                webView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
                webView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
                webView.bottomAnchor.constraint(equalTo: container.bottomAnchor)
            ])
        }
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
        // NSScrollView supplies AppKit's native blurred scroll-edge effect.
        // WKWebView alone uses a solid-color backing instead. Keep the host
        // viewport-sized: CodeMirror still owns scrolling, and updateTopInset
        // accounts for the toolbar once, without native content inset adjustment.
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.automaticallyAdjustsContentInsets = false
        scroll.hasVerticalScroller = false
        scroll.hasHorizontalScroller = false
        scroll.verticalScrollElasticity = .none
        scroll.horizontalScrollElasticity = .none
        container.translatesAutoresizingMaskIntoConstraints = false
        scroll.documentView = container
        NSLayoutConstraint.activate([
            container.widthAnchor.constraint(equalTo: scroll.widthAnchor),
            container.heightAnchor.constraint(equalTo: scroll.heightAnchor)
        ])
        editorContainer.view = scroll
        let editorItem = NSSplitViewItem(viewController: editorContainer)
        editorItem.minimumThickness = 400
        split.addSplitViewItem(editorItem)
        window?.contentViewController = split
        setupRecoveryBar(in: container)
        codeNotice.font = .systemFont(ofSize: 12)
        codeNotice.textColor = .secondaryLabelColor
        codeNotice.drawsBackground = true
        codeNotice.backgroundColor = .windowBackgroundColor
        codeNotice.isHidden = true
        codeNotice.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(codeNotice)
        NSLayoutConstraint.activate([
            codeNotice.topAnchor.constraint(equalTo: container.safeAreaLayoutGuide.topAnchor, constant: 8),
            codeNotice.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 12),
            codeNotice.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -12)
        ])
        if markdown == nil {
            let hint = NSTextField(labelWithString: "Choose a file in the sidebar, or create a document.")
            hint.textColor = .secondaryLabelColor
            hint.alignment = .center
            let button = NSButton(title: "New Document", target: NSApp.delegate, action: #selector(AppDelegate.newDocument(_:)))
            let emptyState = NSStackView(views: [hint, button])
            emptyState.orientation = .vertical
            emptyState.spacing = 12
            emptyState.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(emptyState)
            NSLayoutConstraint.activate([
                emptyState.centerXAnchor.constraint(equalTo: container.centerXAnchor),
                emptyState.centerYAnchor.constraint(equalTo: container.centerYAnchor),
                emptyState.widthAnchor.constraint(lessThanOrEqualTo: container.widthAnchor, constant: -32)
            ])
        }
    }

    var sidebarVisible: Bool { !sidebarItem.isCollapsed }
    var fileSidebarVisible: Bool { previousSidebarLayout?.visible ?? sidebarVisible }
    var canToggleSidebar: Bool { workspace != nil || supportsCoflat || nativeSearch.isSearching }
    var expandedFolders: [String] { sidebar.expandedFolders }

    func showSearchResults(_ visible: Bool) {
        if visible {
            previousSidebarLayout = (sidebarVisible, sidebarContainer.view.frame.width)
            sidebarItem.isCollapsed = false
        } else if let previous = previousSidebarLayout {
            sidebarItem.isCollapsed = !previous.visible
            if previous.width >= 200 { split.splitView.setPosition(previous.width, ofDividerAt: 0) }
            previousSidebarLayout = nil
        }
        updateSidebarViews()
    }

    private func updateSidebarViews() {
        sidebar.view.isHidden = nativeSearch.isSearching || showingOutline
        documentOutline.view.isHidden = nativeSearch.isSearching || !showingOutline
        nativeSearch.view.isHidden = !nativeSearch.isSearching
    }

    @objc func showFiles(_ sender: Any?) { setSidebarOutline(false) }
    @objc func showOutline(_ sender: Any?) { setSidebarOutline(true) }

    private func setSidebarOutline(_ outline: Bool) {
        showingOutline = outline && supportsCoflat
        nativeSearch.setQuery("")
        sidebarItem.isCollapsed = false
        updateSidebarViews()
        (NSApp.delegate as? AppDelegate)?.rememberSession()
    }

    func jumpToSection(_ from: Int, revision: Int, focus: Bool = true) {
        guard isReady, !isCodeMode, let markdown else { return }
        let session = markdown.mirror.session
        Task { @MainActor in
            do {
                let jumped = try await call("return window.coflat.jumpToSection(from, revision, session)",
                                           arguments: ["from": from, "revision": revision, "session": session]) as? Bool
                if jumped == true && focus { focusEditor() }
            } catch { markdown.presentError(error) }
        }
    }

    func focusEditor() {
        guard isReady else { return }
        if isCodeMode { codeEditor?.focus(); return }
        window?.makeFirstResponder(webView)
        command("focus")
    }
    func restoreLayout(_ session: WindowSession) {
        if let window {
            let frame = NSRectFromString(session.frame)
            if frame.width >= window.minSize.width, frame.height >= window.minSize.height,
               NSScreen.screens.contains(where: { $0.visibleFrame.intersects(frame) }) {
                window.setFrame(frame, display: true)
            }
        }
        showingOutline = session.sidebarMode == "outline" && supportsCoflat
        sidebarItem.isCollapsed = !session.sidebarVisible || (workspace == nil && !showingOutline)
        updateSidebarViews()
        // Native tabs copy divider positions when selecting a window. Commit
        // the restored collapse geometry before that synchronization occurs.
        split.view.layoutSubtreeIfNeeded()
        sidebar.restoreExpandedFolders(session.expandedFolders)
    }

    func setWorkspace(_ url: URL) {
        workspace = url
        markdown?.workspace = url
        window?.tabbingIdentifier = url.path
        sidebar.setFolder(url)
        sidebarItem.isCollapsed = false
        if previousSidebarLayout != nil { previousSidebarLayout?.visible = true }
        // Resource providers cache relative paths for a mounted editor. Reload
        // after the caller has flushed, so the new root takes effect immediately.
        if isReady { reloadSource() }
        markdown?.checkpoint()
    }

    func initialDocument() -> [String: Any] {
        guard let markdown else { return [:] }
        window?.contentView?.layoutSubtreeIfNeeded()
        let selection = pendingSelection ?? NSRange(location: markdown.position, length: 0)
        return ["source": markdown.mirror.buffer.text, "session": markdown.mirror.session,
                "position": markdown.position, "selection": ["from": selection.location, "to": NSMaxRange(selection)],
                "dark": isDark, "topInset": topInset,
                "diagnostics": (NSApp.delegate as? AppDelegate)?.testing == true]
    }

    private func updateTopInset() {
        guard isReady, !isCodeMode else { return }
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
        guard !isCodeMode else { replyHandler(nil, "Coflat mode is inactive"); return }
        if type == "ready" {
            rpc.invalidate()
            markdown.restartSession()
            resources.reset()
            editorState = .loading
            replyHandler(initialDocument(), nil)
            return
        }
        guard body["session"] as? String == markdown.mirror.session else {
            replyHandler(nil, DocumentError.staleRevision.localizedDescription); return
        }
        do {
            switch type {
            case "initialized":
                webLoaded = true
                pendingSelection = nil
                editorState = .ready
                nativeSearch.editorReady()
                recoveryBar.isHidden = true
                updateTopInset()
                updateStatus()
                if let bibliographyMessage { notice(bibliographyMessage, category: "bibliography") }
                if crashes > 0 { notice("Editor restored from the latest synchronized text. Undo history was reset.") }
                initialized?()
            case "search":
                nativeSearch.receive(try JSONDecoder().decode(SearchSnapshot.self, from: JSONSerialization.data(withJSONObject: body)))
            case "find":
                nativeSearch.begin()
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
                let headings = try body["outline"].map {
                    try JSONDecoder().decode([DocumentHeading].self, from: JSONSerialization.data(withJSONObject: $0))
                }
                documentOutline.update(headings: headings, position: markdown.position, revision: body["revision"] as? Int ?? 0)
                updateStatus()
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
                    let message = info["message"] as? String
                    if message != bibliographyMessage {
                        bibliographyMessage = message
                        notice(message ?? "", category: "bibliography")
                    }
                }
            default: throw DocumentError.invalidChange
            }
            replyHandler(true, nil)
        } catch { replyHandler(nil, error.localizedDescription) }
    }

    @discardableResult
    func call(_ body: String, arguments: [String: Any] = [:], timeout: Double = 15,
              requiresResponsiveEditor: Bool = false) async throws -> Any? {
        try await rpc.call(body, arguments: arguments, timeout: timeout, requiresResponsiveEditor: requiresResponsiveEditor)
    }

    @discardableResult
    func flush(hold: Bool = false) async throws -> NSRange {
        guard isReady, let markdown else { throw DocumentError.notReady }
        if isCodeMode, let codeEditor {
            guard !codeEditor.isComposing else {
                throw NSError(domain: "Coflat.Editor", code: 1, userInfo: [NSLocalizedDescriptionKey: "Finish text composition before saving or switching modes."])
            }
            guard sameSource(codeEditor.text, markdown.mirror.buffer.text) else { throw DocumentError.staleRevision }
            markdown.position = codeEditor.selection.location
            if hold { codeEditor.setEditable(false) }
            return codeEditor.selection
        }
        guard let result = try await call("return await window.coflat.barrier(hold)", arguments: ["hold": hold],
                                         requiresResponsiveEditor: true) as? [String: Any],
              let session = result["session"] as? String,
              let revision = result["revision"] as? Int, session == markdown.mirror.session,
              revision <= markdown.mirror.revision else { throw DocumentError.staleRevision }
        // A newer native revision can already have arrived while the JS reply was in flight.
        markdown.position = result["position"] as? Int ?? markdown.position
        guard let selection = result["selection"] as? [String: Int],
              let from = selection["from"], let to = selection["to"], from >= 0, to >= from else {
            throw DocumentError.invalidChange
        }
        return NSRange(location: from, length: to - from)
    }

    func releaseInput() {
        if isCodeMode { codeEditor?.setEditable(true); return }
        Task { @MainActor in try? await call("window.coflat.release()") }
    }

    func command(_ name: String) {
        if let field = nativeSearch.fieldEditor {
            switch name {
            case "selectAll": field.selectAll(nil); return
            case "undo": field.undoManager?.undo(); nativeSearch.setQuery(nativeSearch.field.stringValue); return
            case "redo": field.undoManager?.redo(); nativeSearch.setQuery(nativeSearch.field.stringValue); return
            default: break
            }
        }
        switch name {
        case "find": nativeSearch.begin(); return
        case "findNext": nativeSearch.navigate(1); return
        case "findPrevious": nativeSearch.navigate(-1); return
        default: break
        }
        guard isReady else { return }
        if isCodeMode { codeEditor?.command(name); return }
        Task { @MainActor in
            do { try await call("return window.coflat.command(name)", arguments: ["name": name]) }
            catch { markdown?.presentError(error) }
        }
    }

    func notice(_ message: String, category: String = "general") {
        if message.isEmpty { codeNotices.removeValue(forKey: category) }
        else { codeNotices[category] = message }
        codeNotice.stringValue = codeNotices.sorted { $0.key < $1.key }.map(\.value).joined(separator: "\n")
        codeNotice.isHidden = !isCodeMode || codeNotices.isEmpty
        guard isReady, !isCodeMode else { return }
        Task { @MainActor in
            try? await call("window.coflat.notice(message, category)", arguments: ["message": message, "category": category])
        }
    }

    func reloadSource() {
        guard let markdown else { return }
        if isCodeMode {
            markdown.restartSession()
            codeEditor?.load(markdown.mirror.buffer.text, selection: NSRange(location: markdown.position, length: 0))
            codeEditor?.updateLanguage(url: markdown.fileURL, markdown: supportsCoflat)
            codeEditor?.setEditable(true)
            editorState = .ready
            recoveryBar.isHidden = true
            updateCodeStatus()
            nativeSearch.editorReady()
            return
        }
        rpc.invalidate()
        markdown.restartSession()
        resources.reset()
        bibliographyMessage = nil
        editorState = .loading
        Task { @MainActor in
            do { try await call("window.coflat.initialize(initial)", arguments: ["initial": initialDocument()]) }
            catch { markdown.presentError(error) }
        }
    }

    func updateStatus() {
        guard let markdown else { return }
        if editorState == .unresponsive || editorState == .recovering { return }
        // NSDocument drives AppKit's native Edited indicator beneath the title.
        // A custom "Edited" subtitle would duplicate that system indicator.
        window?.subtitle = ""
        window?.representedURL = markdown.fileURL
        if markdown.fileURL != modePreferenceURL {
            rememberEditorMode()
            modePreferenceURL = markdown.fileURL
            codeEditor?.updateLanguage(url: markdown.fileURL, markdown: supportsCoflat)
        }
        if let url = markdown.fileURL { sidebar.select(url) }
    }

    private func updateAppearance() {
        codeEditor?.updateAppearance()
        if isCodeMode { return }
        webView.underPageBackgroundColor = .textBackgroundColor
        guard isReady else { return }
        Task { @MainActor in try? await call("window.coflat.appearance(dark)", arguments: ["dark": isDark]) }
    }

    private func setupRecoveryBar(in container: NSView) {
        let label = NSTextField(wrappingLabelWithString: "Editor unavailable. Saving is paused; a synchronized copy may not include your latest edits.")
        label.font = .systemFont(ofSize: 12)
        let copy = NSButton(title: "Save Copy…", target: self, action: #selector(saveRecoveryCopy))
        let retry = NSButton(title: "Reload…", target: self, action: #selector(retryEditor))
        recoveryBar.setViews([label, copy, retry], in: .leading)
        recoveryBar.spacing = 8
        recoveryBar.edgeInsets = NSEdgeInsets(top: 10, left: 12, bottom: 10, right: 12)
        recoveryBar.wantsLayer = true
        recoveryBar.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        recoveryBar.translatesAutoresizingMaskIntoConstraints = false
        recoveryBar.isHidden = true
        container.addSubview(recoveryBar)
        NSLayoutConstraint.activate([
            recoveryBar.topAnchor.constraint(equalTo: container.safeAreaLayoutGuide.topAnchor),
            recoveryBar.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            recoveryBar.trailingAnchor.constraint(equalTo: container.trailingAnchor)
        ])
    }

    private func editorDidStall() {
        codeEditor?.setEditable(false)
        editorState = .unresponsive
        recoveryBar.isHidden = false
        window?.subtitle = "Saving paused — editor not responding"
    }

    @objc private func saveRecoveryCopy(_ sender: Any?) { markdown?.saveSynchronizedCopy(sender) }

    @objc private func retryEditor(_ sender: Any?) {
        guard let window else { return }
        let alert = NSAlert()
        alert.messageText = "Reload the editor?"
        alert.informativeText = "The latest synchronized text will be restored. Edits that have not reached the native document and undo history will be lost. Save a synchronized copy first if needed."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Reload")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertSecondButtonReturn, let self else { return }
            if self.isCodeMode { self.reloadSource(); return }
            self.rpc.invalidate()
            self.editorState = .recovering
            self.webView.reload()
        }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        webLoaded = false
        guard !isCodeMode else { return }
        rpc.invalidate()
        editorState = .recovering
        recoveryBar.isHidden = false
        crashes += 1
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
                if response == .alertFirstButtonReturn { self?.markdown?.saveSynchronizedCopy(nil) }
                else if response == .alertSecondButtonReturn { self?.crashes = 0; webView.reload() }
            }
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if navigationAction.request.url?.scheme == "coflat", navigationAction.request.url?.host == "app" { decisionHandler(.allow) }
        else { decisionHandler(.cancel) }
    }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        markdown?.presentError(error)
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
    @objc func toggleSidebar(_ sender: Any?) {
        sidebarItem.animator().isCollapsed.toggle()
        (NSApp.delegate as? AppDelegate)?.rememberSession()
    }
    @objc func openFolder(_ sender: Any?) { (NSApp.delegate as? AppDelegate)?.openFolder(sender) }
    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.init("sidebarMenu"), .sidebarTrackingSeparator] + (supportsCoflat ? [.init("section")] : [])
            + [.flexibleSpace] + (supportsCoflat ? [.init("editorMode")] : []) + [.init("search")]
    }
    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { [.flexibleSpace] + toolbarAllowedItemIdentifiers(toolbar) }
    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier, willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        if identifier.rawValue == "search" { return nativeSearch.toolbarItem }
        if identifier.rawValue == "section" {
            let item = NSToolbarItem(itemIdentifier: identifier)
            item.view = documentOutline.selector
            item.label = "Section"
            item.visibilityPriority = .high
            return item
        }
        if identifier.rawValue == "editorMode" {
            let item = NSToolbarItem(itemIdentifier: identifier)
            let control = NSSegmentedControl(labels: ["Coflat", "Code"], trackingMode: .selectOne,
                                             target: self, action: #selector(changeEditorMode))
            control.selectedSegment = isCodeMode ? 1 : 0
            control.setAccessibilityLabel("Editing mode")
            control.isEnabled = isReady
            modeControl = control
            item.view = control
            item.label = "Editing Mode"
            item.visibilityPriority = .high
            return item
        }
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
        for (title, action) in [("Files", #selector(showFiles)), ("Table of Contents", #selector(showOutline))] {
            let choice = NSMenuItem(title: title, action: action, keyEquivalent: "")
            choice.target = self
            menu.addItem(choice)
        }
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
        menu.items.first?.isEnabled = canToggleSidebar
        for item in menu.items {
            if item.action == #selector(showFiles) {
                item.isEnabled = workspace != nil
                item.state = showingOutline ? .off : .on
            } else if item.action == #selector(showOutline) {
                item.isEnabled = supportsCoflat
                item.state = showingOutline ? .on : .off
            }
        }
    }

    private func activateCodeEditor(selection: NSRange? = nil) {
        guard let markdown, let editorHost else { return }
        let editor = NativeCodeEditor(source: markdown.mirror.buffer.text, url: markdown.fileURL, markdown: supportsCoflat)
        codeEditor = editor
        editorContainerController?.addChild(editor.controller)
        editor.view.translatesAutoresizingMaskIntoConstraints = false
        editorHost.addSubview(editor.view, positioned: .below, relativeTo: webView)
        NSLayoutConstraint.activate([
            editor.view.topAnchor.constraint(equalTo: editorHost.safeAreaLayoutGuide.topAnchor),
            editor.view.bottomAnchor.constraint(equalTo: editorHost.bottomAnchor),
            editor.view.leadingAnchor.constraint(equalTo: editorHost.leadingAnchor),
            editor.view.trailingAnchor.constraint(equalTo: editorHost.trailingAnchor)
        ])
        editor.changed = { [weak self] range, text in
            guard let self, self.isCodeMode, let markdown = self.markdown else { return }
            do {
                let mirror = markdown.mirror
                try markdown.acceptChanges(session: mirror.session, base: mirror.revision, revision: mirror.revision + 1,
                                           changes: [TextEdit(from: range.location, to: NSMaxRange(range), insert: text)])
                self.nativeSearch.sourceChanged()
                self.updateCodeStatus()
            } catch {
                // Never silently allow a divergent native view to be saved.
                self.editorDidStall()
                markdown.presentError(error)
            }
        }
        editor.selectionChanged = { [weak self] in self?.updateCodeStatus() }
        webView.isHidden = true
        editorHost.layoutSubtreeIfNeeded()
        editor.select(selection ?? NSRange(location: markdown.position, length: 0))
        recoveryBar.isHidden = true
        codeNotice.isHidden = codeNotices.isEmpty
        editor.updateAppearance()
        editorState = .ready
        nativeSearch.editorReady()
        updateCodeStatus()
        updateStatus()
    }

    private func updateCodeStatus() {
        guard isCodeMode, let codeEditor else { return }
        markdown?.position = codeEditor.selection.location
        canUndo = codeEditor.canUndo
        canRedo = codeEditor.canRedo
        nativeSearch.selectionChanged()
    }

    @objc private func changeEditorMode(_ sender: NSSegmentedControl) {
        let code = sender.selectedSegment == 1
        Task { @MainActor in
            do { try await setCodeMode(code) }
            catch { self.markdown?.presentError(error) }
            sender.selectedSegment = self.isCodeMode ? 1 : 0
        }
    }

    func setCodeMode(_ code: Bool) async throws {
        guard code != isCodeMode else { return }
        guard supportsCoflat, isReady, !switchingMode, let markdown else { throw DocumentError.notReady }
        switchingMode = true
        modeControl?.isEnabled = false
        defer { switchingMode = false; modeControl?.isEnabled = isReady }
        let selection: NSRange
        do { selection = try await flush(hold: true) }
        catch { releaseInput(); throw error }
        guard !disposed, isReady else { releaseInput(); throw DocumentError.notReady }
        editorState = .loading
        rpc.invalidate()
        markdown.restartSession()
        isCodeMode = code
        modeControl?.selectedSegment = code ? 1 : 0
        canUndo = false; canRedo = false
        if code {
            activateCodeEditor(selection: selection)
            focusEditor()
        } else {
            codeEditor?.dispose()
            codeEditor = nil
            codeNotice.isHidden = true
            webView.isHidden = false
            markdown.position = selection.location
            pendingSelection = selection
            if webLoaded {
                do { try await call("window.coflat.initialize(initial)", arguments: ["initial": initialDocument()]) }
                catch { editorDidStall(); throw error }
            } else { webView.load(URLRequest(url: URL(string: "coflat://app/index.html")!)) }
        }
        rememberEditorMode()
        markdown.checkpoint()
    }

    private func rememberEditorMode() {
        guard supportsCoflat, let url = markdown?.fileURL else { return }
        var preferences = UserDefaults.standard.dictionary(forKey: "nativeCodeModes.v1") ?? [:]
        if isCodeMode { preferences[url.path] = true }
        else { preferences.removeValue(forKey: url.path) }
        UserDefaults.standard.set(preferences, forKey: "nativeCodeModes.v1")
    }

    func dispose() {
        guard !disposed else { return }; disposed = true
        editorState = .disposed
        nativeSearch.dispose()
        codeEditor?.dispose()
        codeEditor = nil
        rpc.dispose()
        appearanceObservation?.invalidate(); appearanceObservation = nil
        sidebar.dispose(); resources.dispose()
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "coflat", contentWorld: .page)
        webView.stopLoading(); webView.navigationDelegate = nil
        initialized = nil
    }
}
