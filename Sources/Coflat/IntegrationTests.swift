#if DEBUG
import AppKit
import WebKit
import ScreenCaptureKit
import DocumentCore

@MainActor
enum IntegrationTests {
    struct Failure: Error { let message: String }
    static func require(_ condition: Bool, _ message: String) throws {
        if !condition { throw Failure(message: message) }
        print("PASS \(message)")
        fflush(stdout)
    }
    static func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<300 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw Failure(message: "Timed out waiting for WebKit")
    }
    static func waitForScript(_ controller: EditorWindowController, _ condition: String) async throws {
        for _ in 0..<150 {
            if try await controller.call("return " + condition) as? Bool == true { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        let state = try await controller.call("return window.coflat.inspect()")
        throw Failure(message: "Script condition timed out: \(condition); state: \(String(describing: state))")
    }
    static func save(_ document: MarkdownDocument, to file: URL, operation: NSDocument.SaveOperationType = .saveOperation) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            document.save(to: file, ofType: document.fileType ?? "net.daringfireball.markdown", for: operation) { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            }
        }
    }
    static func checkLayout(_ controller: EditorWindowController) async throws {
        guard let window = controller.window else { throw Failure(message: "Missing window") }
        window.contentView?.layoutSubtreeIfNeeded()
        if let native = controller.codeEditor {
            let frame = native.view.convert(native.view.bounds, to: nil)
            try require(frame.width >= 400 && frame.maxY <= window.contentLayoutRect.maxY + 1,
                        "native code editor has usable width and clears the toolbar")
            return
        }
        let editorFrame = controller.webView.convert(controller.webView.bounds, to: nil)
        try require(editorFrame.width >= 400, "editor retains usable width beside the sidebar")
        if let container = controller.webView.superview {
            try require(abs(controller.webView.frame.minY - container.bounds.minY) < 1,
                        "editor fills the window to the bottom without a status bar")
        }
        let inset = editorFrame.maxY - window.contentLayoutRect.maxY
        try require(inset > 0, "live document extends under the toolbar")
        try await waitForScript(controller, "parseFloat(document.querySelector('#editor').style.getPropertyValue('--toolbar-inset')) >= \(inset - 1)")
        try await waitForScript(controller, "parseFloat(getComputedStyle(document.querySelector('.cm-content')).paddingTop) >= \(inset)")
        try require(true, "initial document text clears the toolbar and native tab bar")
        try await waitForScript(controller, """
            (() => {
                const scroller = document.querySelector('.cm-scroller');
                const track = getComputedStyle(scroller, '::-webkit-scrollbar-track');
                return scroller.getBoundingClientRect().top + parseFloat(track.marginTop) >= \(inset - 1);
            })()
            """)
        try require(true, "vertical scrollbar track starts below the toolbar and native tab bar")
        func checkLabels(_ view: NSView) throws {
            if let label = view as? NSTextField, let button = window.standardWindowButton(.closeButton) {
                let labelFrame = label.convert(label.bounds, to: nil)
                let buttonFrame = button.convert(button.bounds, to: nil)
                try require(!labelFrame.intersects(buttonFrame), "native labels do not overlap traffic lights")
                try require(!label.stringValue.contains("UTF-8"), "no bottom status label remains")
            }
            for child in view.subviews { try checkLabels(child) }
        }
        if let content = window.contentView { try checkLabels(content) }
    }

    static func checkSidebar(_ folder: URL) async throws {
        let nested = folder.appendingPathComponent("build/nested")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        for name in ["paper.md", "image.png", "data.bin", ".hidden"] {
            try Data().write(to: nested.appendingPathComponent(name))
        }
        try Data().write(to: folder.appendingPathComponent(".root-hidden"))
        try FileManager.default.createDirectory(at: nested.appendingPathComponent(".hidden-folder"), withIntermediateDirectories: true)
        var hiddenFile = nested.appendingPathComponent("finder-hidden.txt")
        try Data().write(to: hiddenFile)
        var hiddenFolder = folder.appendingPathComponent("finder-hidden-folder")
        try FileManager.default.createDirectory(at: hiddenFolder, withIntermediateDirectories: true)
        var hiddenValues = URLResourceValues()
        hiddenValues.isHidden = true
        try hiddenFile.setResourceValues(hiddenValues)
        try hiddenFolder.setResourceValues(hiddenValues)
        try FileManager.default.createSymbolicLink(at: nested.appendingPathComponent("broken-link"), withDestinationURL: nested.appendingPathComponent("missing"))
        let sidebar = FolderSidebar()
        sidebar.setFolder(folder)
        defer { sidebar.dispose() }
        sidebar.select(nested.appendingPathComponent("paper.md"))
        func findOutline(_ view: NSView) -> NSOutlineView? {
            if let outline = view as? NSOutlineView { return outline }
            return view.subviews.compactMap(findOutline).first
        }
        guard let outline = findOutline(sidebar.view) else { throw Failure(message: "Missing sidebar outline") }
        try await waitUntil {
            guard outline.selectedRow >= 0, let item = outline.item(atRow: outline.selectedRow),
                  let cell = sidebar.outlineView(outline, viewFor: outline.outlineTableColumn, item: item) as? NSTableCellView else { return false }
            return cell.toolTip == nested.appendingPathComponent("paper.md").path
        }
        let names = (0..<outline.numberOfRows).compactMap { row -> String? in
            guard let item = outline.item(atRow: row),
                  let cell = sidebar.outlineView(outline, viewFor: outline.outlineTableColumn, item: item) as? NSTableCellView else { return nil }
            return cell.textField?.stringValue
        }
        try require(["build", "nested", "paper.md", "image.png", "data.bin", "broken-link"].allSatisfy(names.contains),
                    "sidebar expands subfolders and lists all visible file types and broken links: \(names)")
        try require([".root-hidden", ".hidden", ".hidden-folder", "finder-hidden.txt", "finder-hidden-folder"].allSatisfy { !names.contains($0) },
                    "sidebar omits dotfiles and hidden files and folders at every level")
        var opened: URL?
        sidebar.openFile = { opened = $0 }
        outline.selectRowIndexes(IndexSet(integer: names.firstIndex(of: "data.bin")!), byExtendingSelection: false)
        try require(opened?.lastPathComponent == "data.bin", "sidebar forwards non-Markdown files for text validation")
        outline.selectRowIndexes(IndexSet(integer: names.firstIndex(of: "paper.md")!), byExtendingSelection: false)
        try require(opened?.lastPathComponent == "paper.md", "nested Markdown files open from the sidebar")
        let originalPaper = outline.item(atRow: outline.selectedRow) as AnyObject?
        let added = nested.appendingPathComponent("added.txt")
        try Data("New".utf8).write(to: added)
        func rowForPath(_ path: String) -> Int? {
            (0..<outline.numberOfRows).first { row in
                guard let item = outline.item(atRow: row),
                      let cell = sidebar.outlineView(outline, viewFor: outline.outlineTableColumn, item: item) as? NSTableCellView else { return false }
                return cell.toolTip == path
            }
        }
        try await waitUntil { rowForPath(added.path) != nil }
        try require(outline.item(atRow: outline.selectedRow) as AnyObject? === originalPaper,
                    "directory refresh preserves unchanged nodes and selection")
        try FileManager.default.removeItem(at: added)
        try await waitUntil { rowForPath(added.path) == nil }
        try require(true, "asynchronous directory refresh removes deleted entries")
        let expanded = sidebar.expandedFolders
        sidebar.setFolder(folder)
        sidebar.restoreExpandedFolders(expanded)
        sidebar.select(nested.appendingPathComponent("paper.md"))
        try await waitUntil { rowForPath(nested.appendingPathComponent("paper.md").path) != nil }
        try require(sidebar.expandedFolders == expanded, "sidebar restores expanded folders after asynchronous loading")
    }

    @discardableResult
    static func captureWindow(_ controller: EditorWindowController, name: String) async throws -> NSBitmapImageRep? {
        guard let window = controller.window else { return nil }
        // cacheDisplay omits compositor-rendered backdrop effects. Capture only our
        // own process's window; this API does not request screen-recording access.
        let content = try await SCShareableContent.currentProcess
        guard let captured = content.windows.first(where: { $0.windowID == CGWindowID(window.windowNumber) }) else {
            throw Failure(message: "Test window is unavailable for compositor capture")
        }
        let configuration = SCStreamConfiguration()
        configuration.width = Int(window.frame.width * window.backingScaleFactor)
        configuration.height = Int(window.frame.height * window.backingScaleFactor)
        configuration.ignoreShadowsSingleWindow = true
        configuration.showsCursor = false
        let image = try await SCScreenshotManager.captureImage(
            contentFilter: SCContentFilter(desktopIndependentWindow: captured), configuration: configuration)
        let bitmap = NSBitmapImageRep(cgImage: image)
        guard let png = bitmap.representation(using: .png, properties: [:]) else { return nil }
        let output = URL(fileURLWithPath: ProcessInfo.processInfo.environment["COFLAT_TEST_OUTPUT"] ?? "/private/tmp/coflat-app-tests")
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        try png.write(to: output.appendingPathComponent(name + ".png"))
        return bitmap
    }

    static func checkToolbar(_ controller: EditorWindowController) async throws {
        guard let container = controller.webView.superview, let window = controller.window else {
            throw Failure(message: "Missing native toolbar")
        }
        guard let host = container.enclosingScrollView else {
            throw Failure(message: "Missing native scroll-edge host")
        }
        try require(abs(host.contentView.bounds.width - container.bounds.width) < 1
                    && abs(host.contentView.bounds.height - container.bounds.height) < 1
                    && !host.automaticallyAdjustsContentInsets,
                    "native effect host adds no second scroll range or toolbar inset")
        try require(!window.titlebarAppearsTransparent && window.toolbarStyle == .unified
                    && window.titlebarSeparatorStyle == .none,
                    "toolbar uses AppKit's unified background without a hover-dependent separator")
        try require(!container.subviews.contains { $0 is NSVisualEffectView || $0 is NSGlassEffectView },
                    "toolbar background is drawn by AppKit without a custom overlay")
        try checkToolbarDragRegions(controller)
        let bodyPoint = NSPoint(x: container.bounds.midX, y: container.bounds.midY)
        let bodyHit = container.hitTest(bodyPoint)
        try require(bodyHit === controller.webView || bodyHit?.isDescendant(of: controller.webView) == true,
                    "document body keeps its own mouse interactions")
        // Capture both window states before the synthetic drag fixture changes
        // foreground applications.
        controller.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        try await waitUntil { controller.window?.isKeyWindow == true }
        try await captureWindow(controller, name: "toolbar-active")
        var hoverSamples: [[NSColor]] = []
        let savedPointer = NSEvent.mouseLocation
        let desktopTop = NSScreen.screens.first?.frame.maxY ?? 0
        let editorLeft = controller.webView.convert(controller.webView.bounds, to: nil).minX
        let searchLeft = controller.nativeSearch.field.convert(controller.nativeSearch.field.bounds, to: nil).minX
        // Sample the toolbar background, away from the native search control's
        // hover-dependent glass and shadow.
        let sampleX = (editorLeft + searchLeft) / 2
        defer { CGWarpMouseCursorPosition(CGPoint(x: savedPointer.x, y: desktopTop - savedPointer.y)) }
        for (name, y) in [("away", window.contentLayoutRect.midY), ("hover", window.frame.height - 25)] {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            let point = window.convertPoint(toScreen: NSPoint(x: sampleX, y: y))
            CGWarpMouseCursorPosition(CGPoint(x: point.x, y: desktopTop - point.y))
            try await Task.sleep(for: .milliseconds(700))
            guard window.isKeyWindow && NSApp.isActive,
                  let bitmap = try await captureWindow(controller, name: "toolbar-" + name),
                  let frame = window.contentView?.superview else {
                throw Failure(message: "Hover capture requires the active test window")
            }
            let scale = CGFloat(bitmap.pixelsWide) / frame.bounds.width
            let edge = frame.bounds.maxY - window.contentLayoutRect.maxY
            hoverSamples.append([-2.0, -0.5, 0, 0.5, 1, 2].compactMap { offset in
                bitmap.colorAt(x: Int(sampleX * scale),
                               y: Int((edge + offset) * scale))?.usingColorSpace(.deviceRGB)
            })
        }
        try require(hoverSamples.count == 2 && hoverSamples.allSatisfy { $0.count == 6 }
                    && zip(hoverSamples[0], hoverSamples[1]).allSatisfy { a, b in
                        abs(a.redComponent - b.redComponent) < 0.02
                            && abs(a.greenComponent - b.greenComponent) < 0.02
                            && abs(a.blueComponent - b.blueComponent) < 0.02
                    }, "toolbar edge looks the same with the pointer over it or away")
        var samples: [NSColor] = []
        for color in ["red", "blue"] {
            try await controller.call("document.querySelector('.cm-content').style.backgroundColor = color", arguments: ["color": color])
            try await Task.sleep(for: .milliseconds(300))
            if let bitmap = try await captureWindow(controller, name: "toolbar-" + color),
               let frame = window.contentView?.superview {
                let editorFrame = controller.webView.convert(controller.webView.bounds, to: frame)
                let scale = CGFloat(bitmap.pixelsWide) / frame.bounds.width
                let x = Int(editorFrame.midX * scale)
                let y = Int((frame.bounds.maxY - editorFrame.maxY + 20) * scale)
                if let sample = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) { samples.append(sample) }
            }
        }
        try await controller.call("document.querySelector('.cm-content').style.removeProperty('background-color')")
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency {
            try require(samples.count == 2 && samples[0].redComponent > samples[1].redComponent + 0.05
                        && samples[1].blueComponent > samples[0].blueComponent + 0.05,
                        "native scroll-edge blur samples live document content beneath the toolbar")
        }
        let other = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100),
                             styleMask: [.titled], backing: .buffered, defer: false)
        other.isReleasedWhenClosed = false
        defer {
            other.close()
            window.makeKeyAndOrderFront(nil)
        }
        other.makeKeyAndOrderFront(nil)
        try await waitUntil { !window.isKeyWindow && !window.isMainWindow }
        try await Task.sleep(for: .milliseconds(300))
        if let bitmap = try await captureWindow(controller, name: "toolbar-inactive"),
           let frame = window.contentView?.superview {
            let editorFrame = controller.webView.convert(controller.webView.bounds, to: frame)
            let scale = CGFloat(bitmap.pixelsWide) / frame.bounds.width
            let toolbarY = Int((frame.bounds.maxY - editorFrame.maxY + 5) * scale)
            let sidebarY = Int((frame.bounds.maxY - editorFrame.midY) * scale)
            let toolbarColor = bitmap.colorAt(x: Int(editorFrame.midX * scale), y: toolbarY)?.usingColorSpace(.deviceRGB)
            let sidebarColor = bitmap.colorAt(x: Int(editorFrame.minX * scale / 2), y: sidebarY)?.usingColorSpace(.deviceRGB)
            guard let toolbarColor, let sidebarColor else { throw Failure(message: "Missing inactive toolbar samples") }
            try require(toolbarColor.redComponent > sidebarColor.redComponent + 0.02,
                        "inactive toolbar is visibly brighter than the sidebar")
        }
        other.close()
        window.makeKeyAndOrderFront(nil)
        try await checkWindowDrag()
    }

    static func checkWindowDrag() async throws {
        final class DragTestWindow: DocumentWindow {
            var dragEvent: NSEvent?
            override func performDrag(with event: NSEvent) { dragEvent = event }
        }
        let window = DragTestWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 300),
                                   styleMask: [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.title = "Drag event routing"
        window.titlebarAppearsTransparent = true
        window.toolbar = NSToolbar(identifier: "DragEventTest")
        window.toolbarStyle = .unified
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 300))
        window.contentView = content
        window.makeKeyAndOrderFront(nil)
        content.layoutSubtreeIfNeeded()
        let band = NSView(frame: NSRect(x: 0, y: window.contentLayoutRect.maxY, width: content.bounds.width,
                                       height: content.bounds.maxY - window.contentLayoutRect.maxY))
        content.addSubview(band)
        window.toolbarDragRegion = band
        try require(band.bounds.height > 20, "event test covers the full native toolbar height")
        for fraction in [0.25, 0.5, 0.75] {
            for x in [150.0, 300.0, 550.0] {
                let point = band.convert(NSPoint(x: x, y: band.bounds.height * fraction), to: nil)
                let event = try toolbarMouseEvent(window, at: point)
                window.dragEvent = nil
                // Exercise NSApplication -> NSWindow -> performDrag, with the
                // real toolbar in front. Never call the drag view directly.
                NSApp.postEvent(event, atStart: false)
                NSApp.postEvent(try toolbarMouseEvent(window, at: point, type: .leftMouseUp), atStart: false)
                try await waitUntil { window.dragEvent != nil }
                try require(window.dragEvent?.locationInWindow == point && window.dragEvent?.type == .leftMouseDown
                            && window.dragEvent?.windowNumber == window.windowNumber,
                            "queued toolbar click reaches native window dragging at \(point)")
            }
        }
        let other = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100),
                             styleMask: [.titled], backing: .buffered, defer: false)
        other.isReleasedWhenClosed = false
        defer { other.close() }
        other.makeKeyAndOrderFront(nil)
        try await waitUntil { other.isKeyWindow }
        window.dragEvent = nil
        let click = try toolbarMouseEvent(window, at: band.convert(NSPoint(x: 300, y: band.bounds.midY), to: nil))
        NSApp.postEvent(click, atStart: false)
        NSApp.postEvent(try toolbarMouseEvent(window, at: click.locationInWindow, type: .leftMouseUp), atStart: false)
        try await waitUntil { window.dragEvent != nil && window.isKeyWindow && NSApp.isActive }
        try require(window.isMainWindow, "toolbar click makes an unfocused window key and main")
        // Use a real foreground-app transition: deactivate() alone leaves the
        // Window Server targeting this process and does not model switching apps.
        guard let finder = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first else {
            throw Failure(message: "Finder is required for the inactive-app toolbar regression")
        }
        NSApp.yieldActivation(to: finder)
        finder.activate(options: [])
        try await waitUntil { finder.isActive && !NSApp.isActive }
        try require(!window.isKeyWindow, "activation regression starts with another app focused")
        window.dragEvent = nil
        NSApp.postEvent(try toolbarMouseEvent(window, at: click.locationInWindow), atStart: false)
        NSApp.postEvent(try toolbarMouseEvent(window, at: click.locationInWindow, type: .leftMouseUp), atStart: false)
        try await waitUntil { window.dragEvent != nil && NSApp.isActive && window.isKeyWindow }
        try require(window.isMainWindow, "toolbar click activates an inactive app and focuses its window")
    }

    static func toolbarMouseEvent(_ window: NSWindow, at point: NSPoint, clickCount: Int = 1,
                                  type: NSEvent.EventType = .leftMouseDown) throws -> NSEvent {
        guard let event = NSEvent.mouseEvent(with: type, location: point,
                                            modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                            windowNumber: window.windowNumber, context: nil, eventNumber: 1,
                                            clickCount: clickCount, pressure: 1) else {
            throw Failure(message: "Could not create toolbar mouse event")
        }
        return event
    }

    static func checkEditedTitle(_ controller: EditorWindowController, edited: Bool) async throws {
        guard let window = controller.window, let frame = window.contentView?.superview else {
            throw Failure(message: "Missing native document title")
        }
        func labels(in view: NSView) -> [NSTextField] {
            ((view as? NSTextField).map { [$0] } ?? []) + view.subviews.flatMap { labels(in: $0) }
        }
        try await waitUntil {
            frame.layoutSubtreeIfNeeded()
            let editedLabels = labels(in: frame).filter { !$0.isHiddenOrHasHiddenAncestor && $0.stringValue == "Edited" }
            return controller.markdown?.isDocumentEdited == edited && editedLabels.count == (edited ? 1 : 0)
        }
        try require(window.subtitle.isEmpty, "native edit indicator has no duplicate custom subtitle")
        if edited {
            let fields = labels(in: frame)
            guard let title = fields.first(where: {
                      $0.stringValue == window.title && $0.convert($0.bounds, to: nil).minY >= window.contentLayoutRect.maxY
                  }),
                  let indicator = fields.first(where: { $0.stringValue == "Edited" }) else {
                throw Failure(message: "Missing filename or Edited label")
            }
            try require(indicator.convert(indicator.bounds, to: nil).maxY <= title.convert(title.bounds, to: nil).minY + 1,
                        "one native Edited label appears beneath the filename")
        } else {
            try require(true, "saved content has no Edited label")
        }
    }

    static func documentActivityWatchdog() -> DispatchWorkItem {
        // A main-thread timeout cannot detect a document semaphore deadlock.
        let watchdog = DispatchWorkItem {
            fputs("INTEGRATION FAILED: document activity blocked the event loop\n", stderr)
            exit(1)
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 30, execute: watchdog)
        return watchdog
    }

    static func checkNativeTyping(_ controller: EditorWindowController) async throws {
        let watchdog = documentActivityWatchdog()
        defer { watchdog.cancel() }
        guard let window = controller.window, let document = controller.markdown else {
            throw Failure(message: "Missing typing test document")
        }
        let original = document.mirror.buffer.text
        let position = document.position
        let index = String.Index(utf16Offset: position, in: original)
        let expected = String(original[..<index]) + "abc" + String(original[index...])
        window.makeKeyAndOrderFront(nil)
        controller.focusEditor()
        var autosaved = document.fileURL == nil
        var autosaveError: Error?
        for (keyCode, text) in [(UInt16(0), "a"), (UInt16(11), "b"), (UInt16(8), "c")] {
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                guard let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [],
                                                 timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                                 context: nil, characters: text, charactersIgnoringModifiers: text,
                                                 isARepeat: false, keyCode: keyCode) else {
                    throw Failure(message: "Could not create native key event")
                }
                NSApp.postEvent(event, atStart: false)
            }
            try await Task.sleep(for: .milliseconds(200))
            if text == "a", document.fileURL != nil {
                // Keep entering native key events while autosave synchronizes
                // the preceding edit through WebKit and acquires file access.
                document.autosave(withImplicitCancellability: false) { error in
                    autosaveError = error
                    autosaved = true
                }
            }
        }
        try await waitUntil { document.mirror.buffer.text == expected }
        try await waitUntil { autosaved }
        if let autosaveError { throw autosaveError }
        try require(true, "native keyboard events edit and synchronize without freezing")
        if document.fileURL != nil {
            document.save(nil)
            try await waitUntil { !document.hasUnautosavedChanges }
            try require(true, "native Save action completes after keyboard input")
        }
        controller.command("undo")
        if !controller.isCodeMode { try await Task.sleep(for: .milliseconds(150)) }
        try await controller.flush()
        try require(document.mirror.buffer.text == original, "native typing remains undoable")
        if document.fileURL != nil {
            document.save(nil)
            try await waitUntil { !document.hasUnautosavedChanges }
        }
    }

    static func checkSaveAndClose(app: AppDelegate, folder: URL) async throws {
        let watchdog = documentActivityWatchdog()
        defer { watchdog.cancel() }
        for autosave in [false, true] {
            let file = folder.appendingPathComponent(autosave ? "autosave-and-close.md" : "save-and-close.md")
            try Data("Original\n".utf8).write(to: file)
            guard let document = await app.load(file, workspace: folder, alongside: nil),
                  let controller = document.editorController else { throw Failure(message: "Missing close test document") }
            try await waitUntil { controller.isReady }
            try await controller.call("window.coflat.insert('Edited ', 0)")
            try await controller.flush()
            if autosave {
                document.autosave(withImplicitCancellability: false) { error in
                    if let error { fputs("Autosave failed: \(error)\n", stderr); exit(1) }
                }
            } else {
                document.save(nil)
            }
            controller.window?.performClose(nil)
            try await waitUntil { document.editorController == nil }
            try require(try String(contentsOf: file, encoding: .utf8) == "Edited Original\n",
                        "closing during \(autosave ? "autosave" : "native Save") preserves edits without blocking the event loop")
        }
    }

    static func checkToolbarDragRegions(_ controller: EditorWindowController) throws {
        guard let window = controller.window as? DocumentWindow, let frame = window.contentView?.superview,
              let background = window.toolbarDragRegion else {
            throw Failure(message: "Missing toolbar drag region")
        }
        let bar = background.convert(background.bounds, to: frame)
        // Hit-test from the window frame, not the content container: native
        // toolbar/title views cover the backdrop and handle most real clicks.
        for x in [bar.minX + 30, bar.midX, bar.maxX - 30] {
            for fraction in [0.25, 0.5, 0.75] {
                let point = NSPoint(x: x, y: bar.minY + bar.height * fraction)
                guard let hit = frame.hitTest(point) else {
                    throw Failure(message: "Missing toolbar hit target at \(point)")
                }
                let event = try toolbarMouseEvent(window, at: frame.convert(point, to: nil))
                let search = controller.nativeSearch.field
                if search.convert(search.bounds, to: frame).contains(point) {
                    try require(!window.shouldDragToolbar(with: event), "search field receives clicks instead of dragging the window")
                    continue
                }
                var ancestor: NSView? = hit
                var isModeControl = false
                while let view = ancestor {
                    if view is NSSegmentedControl { isModeControl = true; break }
                    ancestor = view.superview
                }
                if isModeControl {
                    try require(!window.shouldDragToolbar(with: event), "mode switch receives clicks instead of dragging the window")
                    continue
                }
                try require(window.shouldDragToolbar(with: event),
                            "window intercepts toolbar dragging at \(point) before \(type(of: hit))")
            }
        }
        let size = window.frame.size
        for distance in [0.0, 1.0, 4.0, 7.0] {
            for point in [NSPoint(x: size.width / 2, y: size.height - distance),
                          NSPoint(x: distance, y: size.height - 20),
                          NSPoint(x: size.width - distance, y: size.height - 20),
                          NSPoint(x: distance, y: size.height - distance),
                          NSPoint(x: size.width - distance, y: size.height - distance)] {
                try require(!window.shouldDragToolbar(with: toolbarMouseEvent(window, at: point)),
                            "toolbar leaves frame edges and corners to native resizing at \(point)")
            }
        }
        let bodyPoint = controller.webView.convert(NSPoint(x: controller.webView.bounds.midX,
                                                          y: controller.webView.bounds.midY), to: frame)
        let bodyEvent = try toolbarMouseEvent(window, at: frame.convert(bodyPoint, to: nil))
        try require(!window.shouldDragToolbar(with: bodyEvent),
                    "toolbar dragging does not capture editor text selection")
        let doubleClick = try toolbarMouseEvent(window, at: frame.convert(NSPoint(x: bar.midX, y: bar.midY), to: nil), clickCount: 2)
        try require(!window.shouldDragToolbar(with: doubleClick), "double-click retains native titlebar behavior")
        if let close = window.standardWindowButton(.closeButton) {
            let point = close.convert(NSPoint(x: close.bounds.midX, y: close.bounds.midY), to: frame)
            let event = try toolbarMouseEvent(window, at: frame.convert(point, to: nil))
            try require(frame.hitTest(point) === close && !window.shouldDragToolbar(with: event),
                        "traffic lights keep their native click behavior")
        }
        if bar.minX > 100 {
            let menuPoint = frame.convert(NSPoint(x: bar.minX - 34, y: bar.midY), to: nil)
            try require(!window.shouldDragToolbar(with: toolbarMouseEvent(window, at: menuPoint)),
                        "sidebar menu receives clicks instead of starting a window drag")
        }
    }

    static func checkSidebarMenu(_ controller: EditorWindowController) async throws {
        guard let toolbar = controller.window?.toolbar,
              let item = toolbar.items.compactMap({ $0 as? NSMenuToolbarItem }).first else {
            throw Failure(message: "Missing leading sidebar menu")
        }
        let menu = item.menu
        controller.menuNeedsUpdate(menu)
        try require(menu.items.map(\.title) == ["Hide Sidebar", "", "Files", "Table of Contents", "", "Open Folder…"],
                    "sidebar menu contains visibility, content selection, and open-folder actions")
        try require(menu.items.last?.action == #selector(EditorWindowController.openFolder(_:)) && menu.items.last?.target === controller,
                    "folder menu action opens the native folder picker")
        menu.performActionForItem(at: 0)
        try await Task.sleep(for: .milliseconds(350))
        controller.menuNeedsUpdate(menu)
        try require(menu.items.first?.title == "Show Sidebar" && item.isVisible,
                    "sidebar menu remains accessible after hiding the sidebar")
        try await captureWindow(controller, name: "sidebar-hidden")
        menu.performActionForItem(at: 0)
        try await Task.sleep(for: .milliseconds(350))
        controller.menuNeedsUpdate(menu)
        try require(menu.items.first?.title == "Hide Sidebar" && item.isVisible,
                    "sidebar can be restored through the same menu")
        try await checkLayout(controller)
    }
    static func checkTextEditor(app: AppDelegate, folder: URL, alongside: NSWindow?) async throws {
        let source = "\u{feff}# Literal heading\r\n\r\n**bold** $x^2$\r\n\t中文 😀\r\n"
        let file = folder.appendingPathComponent("notes.txt")
        try Data(source.utf8).write(to: file)
        guard let document = await app.load(file, workspace: folder, alongside: alongside),
              let controller = document.editorController, let native = controller.codeEditor else {
            throw Failure(message: "Could not open native text editor")
        }
        try require(controller.isCodeMode && controller.webView.url == nil, "text files open natively without loading WebKit")
        try require(native.text == document.mirror.buffer.text, "native editor displays exact literal source")
        try await checkNativeTyping(controller)
        try await save(document, to: file)
        try require(try Data(contentsOf: file) == Data(source.utf8), "native save preserves UTF-8 BOM and CRLF")
        native.insert("Edited 😀\n", range: NSRange(location: 0, length: 0))
        try await controller.flush()
        try require(document.mirror.buffer.text.hasPrefix("Edited 😀\n"), "native edits synchronously update persistence")
        controller.command("undo")
        try await controller.flush()
        try require(document.mirror.buffer.data() == Data(source.utf8), "native undo restores original bytes")
        controller.command("redo")
        try await controller.flush()
        let edited = document.mirror.buffer.text
        native.insert("pasted\r\ntext\r\n", range: NSRange(location: 0, length: 0))
        try await controller.flush()
        try require(native.text.hasPrefix("pasted\ntext\n") && !native.text.utf16.contains(13), "native paste normalizes CRLF before recording edit coordinates")
        try await save(document, to: file)
        try require(try Data(contentsOf: file) == Data(("\u{feff}pasted\r\ntext\r\n" + edited.replacingOccurrences(of: "\n", with: "\r\n")).utf8),
                    "saving a CRLF-only paste preserves exact bytes without doubled carriage returns")
        controller.command("undo")
        try require(native.text == edited, "normalized paste remains undoable")
        let copy = folder.appendingPathComponent("notes-copy.txt")
        try await save(document, to: copy, operation: .saveAsOperation)
        try require(try Data(contentsOf: copy) == document.mirror.buffer.data(), "native Save As writes current edits")
        try require(document.recoveryRecord().fileType == "public.plain-text", "native recovery retains the document type")
        controller.command("find")
        try await waitUntil { controller.nativeSearch.fieldEditor != nil }
        controller.nativeSearch.setQuery("Edited")
        try await waitUntil { controller.nativeSearch.snapshot?.total == 1 }
        controller.nativeSearch.navigate(1)
        try require(native.selection == NSRange(location: 0, length: 6), "native search selects matching source")
        controller.webViewWebContentProcessDidTerminate(controller.webView)
        try require(controller.isReady && native.text == edited, "inactive WebKit termination cannot interrupt native editing")
        try await captureWindow(controller, name: "native-text-editor")
        document.close()
        guard let reopened = await app.load(copy, workspace: folder, alongside: alongside),
              let reopenedEditor = reopened.editorController else { throw Failure(message: "Could not reopen saved text") }
        try require(reopenedEditor.codeEditor?.text == edited, "saved text reopens in the native editor with edits intact")
        reopened.close()
        for name in ["refs.bib", "config.yaml", "settings.json", ".gitignore", "Makefile", "example.swift"] {
            let other = folder.appendingPathComponent(name)
            try Data("# Raw text\n\t$x$\n".utf8).write(to: other)
            guard let opened = await app.load(other, workspace: folder, alongside: alongside),
                  let editor = opened.editorController else { throw Failure(message: "Could not open \(name)") }
            try require(editor.isCodeMode && editor.codeEditor != nil && editor.webView.url == nil, "\(name) uses native editing")
            opened.close()
        }
        let binary = folder.appendingPathComponent("binary.dat")
        try Data([65, 0, 66]).write(to: binary)
        do {
            _ = try await app.documents.openDocument(withContentsOf: binary, display: false)
            throw Failure(message: "Binary file unexpectedly opened as text")
        } catch let error as NSError {
            let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError ?? error
            let expected = DocumentError.binaryFile as NSError
            try require(underlying.domain == expected.domain && underlying.code == expected.code,
                        "binary files are rejected before an editor opens")
        }
    }
    static func run(app: AppDelegate) async {
        setbuf(stdout, nil)
        NSApp.activate(ignoringOtherApps: true)
        do {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("coflat-integration-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            if ProcessInfo.processInfo.environment["COFLAT_CODE_ONLY"] == "1" {
                try await checkTextEditor(app: app, folder: folder, alongside: nil)
                try await checkCodeModes(app: app, folder: folder, alongside: nil)
                print("NATIVE CODE TESTS PASSED")
                exit(0)
            }
            if ProcessInfo.processInfo.environment["COFLAT_OUTLINE_ONLY"] == "1" {
                try await checkOutline(app: app, folder: folder)
                print("OUTLINE TESTS PASSED")
                exit(0)
            }
            let file = folder.appendingPathComponent("paper.md")
            let launchOnly = ProcessInfo.processInfo.environment["COFLAT_LAUNCH_ONLY"] == "1"
            let source = launchOnly
                ? "# Launch benchmark\n\n" + String(repeating: "A paragraph with $x^2$ and **bold text**.\n\n", count: 2500)
                : "# A paper\r\n\r\nText with $x^2$ and **bold**.\r\n\r\n| A | B |\r\n|---|---|\r\n| 1 | 2 |\r\n"
            try Data(source.utf8).write(to: file)
            let workspace = launchOnly ? nil : app.openWorkspace(folder)
            if let workspace {
                try require(workspace.markdown == nil && app.documents.documents.isEmpty,
                            "opening a folder creates no untitled document")
                try require(workspace.webView.superview == nil && workspace.webView.url == nil,
                            "folder workspace is blank with no editor or loading page")
                try require(workspace.window?.title == folder.lastPathComponent,
                            "blank workspace uses the folder name")
                try require(app.openWorkspace(folder) === workspace, "reopening a blank folder reuses its window")
                try await captureWindow(workspace, name: "blank-workspace")
            }
            guard let document = await app.load(file, workspace: folder, alongside: workspace?.window), let controller = document.editorController else {
                throw Failure(message: "Could not open native document")
            }
            try await waitUntil { controller.isReady }
            if let workspace {
                try require(workspace.window?.isVisible == false && app.documents.documents.count == 1,
                            "opening a file replaces the blank workspace without an extra tab")
            }
            if launchOnly {
                print("LAUNCH_READY")
                let hold = Double(ProcessInfo.processInfo.environment["COFLAT_LAUNCH_HOLD_SECONDS"] ?? "0.5") ?? 0.5
                try await Task.sleep(for: .seconds(hold))
                document.close()
                exit(0)
            }
            if ProcessInfo.processInfo.environment["COFLAT_TOOLBAR_ONLY"] == "1" {
                try await checkLayout(controller)
                try await checkToolbar(controller)
                print("TOOLBAR TESTS PASSED")
                exit(0)
            }
            if ProcessInfo.processInfo.environment["COFLAT_SEARCH_ONLY"] == "1" {
                try await checkSearch(app: app, folder: folder)
                print("SEARCH TESTS PASSED")
                exit(0)
            }
            try await checkSidebar(folder)
            try await checkLayout(controller)
            try await checkNativeTyping(controller)
            try await checkSaveAndClose(app: app, folder: folder)
            controller.showWindow(nil)
            try await captureWindow(controller, name: "native-toolbar")
            // A compositor-only regression must not prevent persistence and
            // resource tests from running. It still fails the suite at the end.
            var visualFailure: Error?
            do { try await checkToolbar(controller) }
            catch { visualFailure = error; print("VISUAL CHECK FAILED: \(error)") }
            try await checkSidebarMenu(controller)
            try await checkNarrowLayout(controller)
            try await checkRendererSafety(app: app, folder: folder)
            try await checkWorkspaceAdoption(app: app, folder: folder)
            try await checkSessionRestoration(app: app, folder: folder)
            try await checkSearch(app: app, folder: folder)
            try await checkOutline(app: app, folder: folder)
            let inspected = try await controller.call("return window.coflat.inspect()") as? [String: Any]
            try require(inspected?["source"] as? String == document.mirror.buffer.text, "bundled editor mounts the native document")
            try require(inspected?["cstText"] as? String == document.mirror.buffer.text, "CST text matches native mirror")
            try require((inspected?["math"] as? Int ?? 0) > 0, "math renders in system WebKit")
            try await checkEditedTitle(controller, edited: false)
            try await controller.call("window.coflat.insert(text, 0)", arguments: ["text": "😀 中文\n\n"])
            try await controller.flush()
            try require(document.mirror.buffer.text.hasPrefix("😀 中文\n\n"), "Unicode edits cross the revision bridge")
            try await checkEditedTitle(controller, edited: true)
            try await captureWindow(controller, name: "edited-title")
            try await controller.call("window.coflat.command('undo')")
            try await controller.flush()
            try require(document.mirror.buffer.text == source.replacingOccurrences(of: "\r\n", with: "\n"), "undo restores native source")
            try await checkEditedTitle(controller, edited: false)
            try await controller.call("window.coflat.command('redo')")
            try await controller.flush()
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                document.save(to: file, ofType: "net.daringfireball.markdown", for: .saveOperation) { error in
                    if let error { continuation.resume(throwing: error) } else { continuation.resume() }
                }
            }
            let saved = try String(contentsOf: file, encoding: .utf8)
            try require(saved.hasPrefix("😀 中文\r\n\r\n# A paper\r\n"), "native save preserves CRLF and latest text")
            try require(!document.isDocumentEdited, "successful save clears dirty state")
            try await checkEditedTitle(controller, edited: false)
            let secondFile = folder.appendingPathComponent("second.md")
            try Data("Second document\n".utf8).write(to: secondFile)
            guard let second = await app.load(secondFile, workspace: folder, alongside: controller.window) else { throw Failure(message: "Could not open second tab") }
            try await waitUntil { second.editorController?.isReady == true }
            try require(controller.window?.tabGroup?.windows.count == 2, "files open in native document tabs")
            if let secondController = second.editorController {
                try await checkLayout(secondController)
                if let window = secondController.window as? DocumentWindow, window.tabGroup?.isTabBarVisible == true {
                    let point = NSPoint(x: window.contentLayoutRect.midX, y: window.contentLayoutRect.maxY + 8)
                    try require(!window.shouldDragToolbar(with: toolbarMouseEvent(window, at: point)),
                                "native document tabs retain their click and drag behavior")
                }
            }
            try await controller.call("window.coflat.command('undo')")
            try await controller.flush()
            try require(document.mirror.buffer.text.hasPrefix("# A paper"), "tab changes preserve undo history")
            let recovered = document.mirror.buffer.text
            controller.webViewWebContentProcessDidTerminate(controller.webView)
            try await waitUntil { controller.isReady }
            try require(document.mirror.buffer.text == recovered, "renderer recovery preserves acknowledged edits")
            let state = try await controller.call("return window.coflat.inspect()") as? [String: Any]
            try require(state?["source"] as? String == recovered, "recovered WebKit receives the retained native snapshot")

            try await save(document, to: file)
            try Data("# External update\n".utf8).write(to: file, options: .atomic)
            await document.refreshExternalChanges()
            try await waitUntil { controller.isReady && document.mirror.buffer.text == "# External update\n" }
            try require(document.mirror.buffer.text == "# External update\n", "clean documents reload external edits")
            try await controller.call("window.coflat.insert('Local edit\\n', 0)")
            try await controller.flush()
            try Data("External conflict\n".utf8).write(to: file, options: .atomic)
            do {
                try await save(document, to: file, operation: .autosaveInPlaceOperation)
                throw Failure(message: "Conflicting autosave unexpectedly succeeded")
            } catch let error as CocoaError {
                try require(error.code == .userCancelled, "conflicting autosave is paused")
            }
            try require(try String(contentsOf: file, encoding: .utf8) == "External conflict\n", "external file is never silently overwritten")
            try require(document.mirror.buffer.text.hasPrefix("Local edit"), "conflict retains local edits")
            let copy = folder.appendingPathComponent("saved-as.md")
            try await save(document, to: copy, operation: .saveAsOperation)
            try require(try String(contentsOf: copy, encoding: .utf8).hasPrefix("Local edit"), "Save As keeps a separate conflict copy")
            try await controller.call("window.coflat.insert('Unsaved ', 0)")
            try await controller.flush()
            do {
                try await save(document, to: folder.appendingPathComponent("missing-parent/paper.md"), operation: .saveAsOperation)
                throw Failure(message: "Saving to a missing parent unexpectedly succeeded")
            } catch let error as CocoaError {
                try require(error.code != .userCancelled && document.isDocumentEdited, "failed writes retain dirty source")
            }
            async let firstSave: Void = save(document, to: copy)
            try await controller.call("window.coflat.insert('Newest ', 0)")
            async let secondSave: Void = save(document, to: copy)
            _ = try await (firstSave, secondSave)
            try require(try Data(contentsOf: copy) == document.mirror.buffer.data(), "overlapping saves serialize and persist the newest revision")

            let resourceFile = folder.appendingPathComponent("resources.md")
            let resourceSource = "---\ntitle: 'Resources $\\R^2$'\nmath:\n  R: '\\mathbb{R}'\nbibliography: refs.bib\n---\n\n# Resources\n\nSee [@smith2024].\n\n![Tiny image](pixel.png)\n\n[Back to heading](#resources)\n\nEnd.\n"
            try Data(resourceSource.utf8).write(to: resourceFile)
            try Data("@article{smith2024, author={Smith, Jane}, title={A Test Paper}, year={2024}, journal={Testing}}".utf8).write(to: folder.appendingPathComponent("refs.bib"))
            let pixel = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1, pixelsHigh: 1, bitsPerSample: 8,
                samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 4, bitsPerPixel: 32)!
            pixel.setColor(NSColor(deviceRed: 0.2, green: 0.4, blue: 0.7, alpha: 1), atX: 0, y: 0)
            let png = pixel.representation(using: .png, properties: [:])!
            try png.write(to: folder.appendingPathComponent("pixel.png"))
            guard let resourceDocument = await app.load(resourceFile, workspace: folder, alongside: controller.window), let resourceController = resourceDocument.editorController else { throw Failure(message: "Resource document failed") }
            try await waitUntil { resourceController.isReady }
            try await waitForScript(resourceController, "document.querySelector('.cf-doc-title .katex') !== null && document.querySelector('.cf-doc-title .katex-error') === null")
            try require(true, "YAML title math renders with document macros")
            try await waitForScript(resourceController, "window.coflat.inspect().bibliography?.state === 'ok'")
            try require(true, "bundled citation processor loads local BibTeX")
            try await waitForScript(resourceController, "window.coflat.inspect().images.some(image => image.complete && image.width === 1)")
            try require(true, "local image loads through the custom resource scheme")
            try await waitForScript(resourceController, "document.querySelector('a[href=\"#resources\"]') !== null")
            let navigation = try await resourceController.call("""
                const link = document.querySelector('a[href="#resources"]');
                const down = new MouseEvent('mousedown', {bubbles: true, cancelable: true, altKey: true});
                link.dispatchEvent(down);
                link.dispatchEvent(new MouseEvent('click', {bubbles: true, cancelable: true, altKey: true}));
                const snapshot = await window.coflat.snapshot();
                return down.defaultPrevented && snapshot.position === snapshot.source.indexOf('# Resources')
                    && snapshot.source === window.coflat.inspect().cstText;
                """) as? Bool
            try require(navigation == true, "Option-click jumps to a heading without editing source in WebKit")
            try await waitForScript(resourceController, "!Array.from(document.querySelectorAll('[title]')).some(element => element.title.startsWith('Edit '))")
            try require(true, "rendered blocks have no Edit hover tooltips")
            try await resourceController.call("window.coflat.command('find')")
            try await waitUntil { resourceController.nativeSearch.fieldEditor != nil }
            try await waitForScript(resourceController, "document.querySelector('.cm-search') === null")
            try require(true, "Find focuses native search without opening a web panel")
            let screenshot = try await resourceController.webView.takeSnapshot(configuration: nil)
            if let data = screenshot.tiffRepresentation, let bitmap = NSBitmapImageRep(data: data), let png = bitmap.representation(using: .png, properties: [:]) {
                let output = URL(fileURLWithPath: ProcessInfo.processInfo.environment["COFLAT_TEST_OUTPUT"] ?? "/private/tmp/coflat-app-tests")
                try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
                try png.write(to: output.appendingPathComponent("editor.png"))
            }
            resourceDocument.close()
            try await checkTextEditor(app: app, folder: folder, alongside: controller.window)
            try await checkCodeModes(app: app, folder: folder, alongside: controller.window)
            second.close()
            document.close()

            let performanceFile = folder.appendingPathComponent("performance.md")
            let paragraph = "This is a mathematical paragraph with **emphasis** and $x^2 + y^2 = z^2$.\n\n"
            let largeSource = "# Performance\n\n" + String(repeating: paragraph, count: 10000) + "Localized TARGET paragraph.\n"
            try Data(largeSource.utf8).write(to: performanceFile)
            let started = Date()
            guard let large = await app.load(performanceFile, workspace: folder, alongside: nil), let largeController = large.editorController else { throw Failure(message: "Performance document failed") }
            try await waitUntil { largeController.isReady }
            largeController.window?.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            print("MEASURE large_document_ready_ms=\(Int(Date().timeIntervalSince(started) * 1000)) bytes=\(largeSource.utf8.count)")
            try await largeController.call("""
                const scroller = document.querySelector('.cm-scroller');
                const line = document.querySelector('.cm-line');
                const inset = parseFloat(document.querySelector('#editor').style.getPropertyValue('--toolbar-inset'));
                scroller.scrollTop += line.getBoundingClientRect().top - inset / 2;
                """)
            try await waitForScript(largeController, "Array.from(document.querySelectorAll('.cm-line')).some(line => { const r = line.getBoundingClientRect(); return r.top >= 0 && r.top < parseFloat(document.querySelector('#editor').style.getPropertyValue('--toolbar-inset')); })")
            try require(true, "scrolling moves actual document lines beneath the translucent toolbar")
            try await captureWindow(largeController, name: "toolbar-scrolled")
            try await largeController.call("document.querySelector('.cm-scroller').scrollTop = 0")
            for (name, position) in [("near_start", 35), ("near_end", (largeSource as NSString).range(of: "TARGET").location)] {
                let measurements = try await largeController.call("return await window.coflat.measure(position)", arguments: ["position": position], timeout: 60)
                print("MEASURE \(name) \(String(describing: measurements))")
            }
            let nativeTimes = largeController.nativeChangeTimings.sorted()
            print("MEASURE native_change_p95_ms=\(nativeTimes[Int(Double(nativeTimes.count) * 0.95)])")
            try require(large.mirror.buffer.text == largeSource, "large-document typing and undo preserve the full source")
            large.close()

            let deletedFile = folder.appendingPathComponent("empty-recovery.md")
            let baseline = Data("Original text\n".utf8)
            try baseline.write(to: deletedFile)
            let emptyDraft = RecoveryRecord(id: UUID().uuidString, file: deletedFile.path, workspace: folder.path,
                                            source: Data(), baseline: baseline, position: 0)
            let conflictingFile = folder.appendingPathComponent("conflict-recovery.md")
            try Data("External version\n".utf8).write(to: conflictingFile)
            let conflictDraft = RecoveryRecord(id: UUID().uuidString, file: conflictingFile.path, workspace: folder.path,
                                               source: Data("Recovered local version\n".utf8), baseline: baseline, position: 0)
            try await RecoveryVault.shared.write(emptyDraft)
            try await RecoveryVault.shared.write(conflictDraft)
            let textDraft = RecoveryRecord(id: UUID().uuidString, file: nil, workspace: folder.path,
                                           source: Data("# Recovered plain text\n".utf8), baseline: Data(), position: 0,
                                           fileType: "public.plain-text")
            try await RecoveryVault.shared.write(textDraft)
            let corrupt = RecoveryVault.directory.appendingPathComponent("corrupt.json")
            try Data("invalid json".utf8).write(to: corrupt)
            let records = RecoveryVault.records()
            try require(records.records.count == 3 && records.errors.count == 1, "one corrupt recovery record does not hide valid drafts")
            await app.restoreSession()
            let restored = app.documents.documents.compactMap { $0 as? MarkdownDocument }
            try await waitUntil { restored.allSatisfy { $0.editorController?.isReady == true } }
            try require(restored.contains { $0.fileURL == deletedFile && $0.mirror.buffer.text.isEmpty }, "recovery retains a draft that deleted all text")
            try require(restored.contains { $0.fileURL == nil && $0.mirror.buffer.text == "Recovered local version\n" }, "conflicting recovery opens an untitled copy")
            guard let recoveredText = restored.first(where: { $0.mirror.buffer.text == "# Recovered plain text\n" }),
                  let recoveredTextEditor = recoveredText.editorController else { throw Failure(message: "Missing recovered text draft") }
            try require(recoveredTextEditor.isCodeMode && recoveredTextEditor.codeEditor?.text == recoveredText.mirror.buffer.text, "recovered text opens natively")
            try require(true, "untitled recovery drafts retain plain-text editing")
            try require(try Data(contentsOf: conflictingFile) == Data("External version\n".utf8), "recovery leaves the external version intact")
            restored.forEach { $0.close() }
            try FileManager.default.removeItem(at: corrupt)

            var blank: EditorWindowController? = app.openWorkspace(folder)
            weak var releasedWorkspace = blank
            let created = app.makeDocument(workspace: blank?.workspace, alongside: blank?.window)
            try await waitUntil { created.editorController?.isReady == true }
            try require(created.workspace == folder.standardizedFileURL.resolvingSymlinksInPath() && blank?.window?.isVisible == false,
                        "New creates a document in the folder and replaces its blank workspace")
            blank = nil
            try await waitUntil { releasedWorkspace == nil }
            created.close()
            blank = app.openWorkspace(folder)
            releasedWorkspace = blank
            blank?.close()
            blank = nil
            try await waitUntil { releasedWorkspace == nil }
            try require(true, "closing blank workspaces releases their controllers")

            let untitled = app.makeDocument()
            try await waitUntil { untitled.editorController?.isReady == true }
            try await checkNativeTyping(untitled.editorController!)
            try require(!untitled.isDocumentEdited, "typing and undo restore a clean untitled document")
            untitled.close()

            for _ in 0..<5 {
                var transient: MarkdownDocument? = app.makeDocument()
                weak let weakDocument = transient
                weak let weakController = transient?.editorController
                try await waitUntil { transient?.editorController?.isReady == true }
                transient?.close()
                transient = nil
                try await waitUntil { weakDocument == nil && weakController == nil }
            }
            try require(true, "repeated close releases native documents and WebKit controllers")
            if let visualFailure { throw visualFailure }
            print("INTEGRATION TESTS PASSED")
            exit(0)
        } catch {
            fputs("INTEGRATION FAILED: \(error)\n", stderr)
            exit(1)
        }
    }
}
#endif
