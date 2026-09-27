#if DEBUG
import AppKit
import WebKit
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
        let editorFrame = controller.webView.convert(controller.webView.bounds, to: nil)
        try require(editorFrame.width >= 900, "editor has at least 900 points of width beside the sidebar")
        let inset = editorFrame.maxY - window.contentLayoutRect.maxY
        try require(inset > 0, "live document extends under the toolbar")
        try await waitForScript(controller, "parseFloat(document.querySelector('#editor').style.getPropertyValue('--toolbar-inset')) >= \(inset - 1)")
        try await waitForScript(controller, "parseFloat(getComputedStyle(document.querySelector('.cm-content')).paddingTop) >= \(inset)")
        try require(true, "initial document text clears the toolbar and native tab bar")
        func checkLabels(_ view: NSView) throws {
            if let label = view as? NSTextField, let button = window.standardWindowButton(.closeButton) {
                let labelFrame = label.convert(label.bounds, to: nil)
                let buttonFrame = button.convert(button.bounds, to: nil)
                try require(!labelFrame.intersects(buttonFrame), "native labels do not overlap traffic lights")
                if label.stringValue.contains("UTF-8") {
                    try require(labelFrame.maxY < editorFrame.minY,
                                "status text stays below the editor")
                }
            }
            for child in view.subviews { try checkLabels(child) }
        }
        if let content = window.contentView { try checkLabels(content) }
    }

    static func checkSidebar(_ folder: URL) throws {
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
    }

    @discardableResult
    static func captureWindow(_ controller: EditorWindowController, name: String) throws -> NSBitmapImageRep? {
        guard let frame = controller.window?.contentView?.superview,
              let bitmap = frame.bitmapImageRepForCachingDisplay(in: frame.bounds) else { return nil }
        frame.cacheDisplay(in: frame.bounds, to: bitmap)
        guard let png = bitmap.representation(using: .png, properties: [:]) else { return nil }
        let output = URL(fileURLWithPath: ProcessInfo.processInfo.environment["COFLAT_TEST_OUTPUT"] ?? "/private/tmp/coflat-app-tests")
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        try png.write(to: output.appendingPathComponent(name + ".png"))
        return bitmap
    }

    static func checkToolbar(_ controller: EditorWindowController) async throws {
        guard let background = controller.webView.superview?.subviews.compactMap({ $0 as? NSVisualEffectView }).first else {
            throw Failure(message: "Missing translucent toolbar background")
        }
        // Render the active-window appearance even if another app takes focus
        // during the test. AppKit makes inactive titlebars deliberately opaque.
        let previousState = background.state
        background.state = .active
        defer { background.state = previousState }
        // Color the live document to make an opaque toolbar unmistakable in
        // the visual artifacts. No reflection or duplicate content is created.
        var samples: [NSColor] = []
        for color in ["red", "blue"] {
            try await controller.call("document.querySelector('.cm-content').style.backgroundColor = color", arguments: ["color": color])
            try await Task.sleep(for: .milliseconds(300))
            if let bitmap = try captureWindow(controller, name: "toolbar-" + color),
               let frame = controller.window?.contentView?.superview {
                let editorFrame = controller.webView.convert(controller.webView.bounds, to: frame)
                let scale = CGFloat(bitmap.pixelsWide) / frame.bounds.width
                let x = Int(editorFrame.midX * scale)
                let y = Int((frame.bounds.maxY - editorFrame.maxY + 5) * scale)
                if let sample = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) { samples.append(sample) }
            }
        }
        try await controller.call("document.querySelector('.cm-content').style.removeProperty('background-color')")
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency {
            try require(samples.count == 2 && samples[0].redComponent > samples[1].redComponent + 0.05
                        && samples[1].blueComponent > samples[0].blueComponent + 0.05,
                        "rendered toolbar tint changes with actual document content underneath")
        }
    }

    static func checkSidebarMenu(_ controller: EditorWindowController) async throws {
        guard let toolbar = controller.window?.toolbar,
              let item = toolbar.items.compactMap({ $0 as? NSMenuToolbarItem }).first else {
            throw Failure(message: "Missing leading sidebar menu")
        }
        let menu = item.menu
        controller.menuNeedsUpdate(menu)
        try require(menu.items.map(\.title) == ["Hide Sidebar", "", "Open Folder…"],
                    "sidebar menu contains visibility and open-folder actions")
        try require(menu.items.last?.action == #selector(EditorWindowController.openFolder(_:)) && menu.items.last?.target === controller,
                    "folder menu action opens the native folder picker")
        menu.performActionForItem(at: 0)
        try await Task.sleep(for: .milliseconds(350))
        controller.menuNeedsUpdate(menu)
        try require(menu.items.first?.title == "Show Sidebar" && item.isVisible,
                    "sidebar menu remains accessible after hiding the sidebar")
        try captureWindow(controller, name: "sidebar-hidden")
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
              let controller = document.editorController else { throw Failure(message: "Could not open text file") }
        try await waitUntil { controller.isReady }
        try await checkLayout(controller)
        try require(document.fileType == "public.plain-text", "text files retain their native document type")
        try await waitForScript(controller, "document.querySelector('.text-editor') !== null && window.coflat.inspect().math === 0 && window.coflat.inspect().cstText == null")
        try require(true, "text editor shows Markdown and math as literal text")
        try await waitForScript(controller, "getComputedStyle(document.querySelector('.cm-scroller')).fontFamily.includes('monospace')")
        try require(true, "basic text editor uses a monospace font")
        try await save(document, to: file)
        try require(try Data(contentsOf: file) == Data(source.utf8), "text save preserves UTF-8 BOM and CRLF")
        try await controller.call("window.coflat.insert('Edited 😀\\n', 0)")
        try await controller.flush()
        try require(document.mirror.buffer.text.hasPrefix("Edited 😀\n"), "plain-text edits cross the save bridge")
        try await controller.call("window.coflat.command('undo')")
        try await controller.flush()
        try require(document.mirror.buffer.data() == Data(source.utf8), "plain-text undo restores original bytes")
        try await controller.call("window.coflat.command('redo')")
        try await controller.flush()
        let copy = folder.appendingPathComponent("notes-copy.txt")
        try await save(document, to: copy, operation: .saveAsOperation)
        try require(try Data(contentsOf: copy) == document.mirror.buffer.data(), "text Save As writes current edits")
        try require(document.recoveryRecord().fileType == "public.plain-text", "text recovery records preserve the editor type")
        try await controller.call("window.coflat.command('find')")
        try await waitForScript(controller, "document.querySelector('.cm-search') !== null")
        controller.webViewWebContentProcessDidTerminate(controller.webView)
        try await waitUntil { controller.isReady }
        try await waitForScript(controller, "document.querySelector('.text-editor') !== null && window.coflat.inspect().source.startsWith('Edited')")
        try require(true, "renderer recovery restores the plain-text editor and edits")
        document.close()
        guard let reopened = await app.load(copy, workspace: folder, alongside: alongside),
              let reopenedEditor = reopened.editorController else { throw Failure(message: "Could not reopen saved text") }
        try await waitUntil { reopenedEditor.isReady }
        try await waitForScript(reopenedEditor, "document.querySelector('.text-editor') !== null && window.coflat.inspect().source.startsWith('Edited')")
        try require(true, "saved text reopens in the basic editor with edits intact")
        reopened.close()
        for name in ["refs.bib", "config.yaml", "settings.json", ".gitignore", "Makefile"] {
            let other = folder.appendingPathComponent(name)
            try Data("# Raw text\n\t$x$\n".utf8).write(to: other)
            guard let opened = await app.load(other, workspace: folder, alongside: alongside),
                  let editor = opened.editorController else { throw Failure(message: "Could not open \(name)") }
            try await waitUntil { editor.isReady }
            try await waitForScript(editor, "document.querySelector('.text-editor') !== null && window.coflat.inspect().math === 0")
            opened.close()
        }
        try require(true, "source, configuration, hidden, and extensionless text files use the basic editor")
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
                try captureWindow(workspace, name: "blank-workspace")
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
            try checkSidebar(folder)
            try await checkLayout(controller)
            try captureWindow(controller, name: "native-toolbar")
            try await checkToolbar(controller)
            try await checkSidebarMenu(controller)
            let inspected = try await controller.call("return window.coflat.inspect()") as? [String: Any]
            try require(inspected?["source"] as? String == document.mirror.buffer.text, "bundled editor mounts the native document")
            try require(inspected?["cstText"] as? String == document.mirror.buffer.text, "CST text matches native mirror")
            try require((inspected?["math"] as? Int ?? 0) > 0, "math renders in system WebKit")
            try await controller.call("window.coflat.insert(text, 0)", arguments: ["text": "😀 中文\n\n"])
            try await controller.flush()
            try require(document.mirror.buffer.text.hasPrefix("😀 中文\n\n"), "Unicode edits cross the revision bridge")
            try await controller.call("window.coflat.command('undo')")
            try await controller.flush()
            try require(document.mirror.buffer.text == source.replacingOccurrences(of: "\r\n", with: "\n"), "undo restores native source")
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
            let secondFile = folder.appendingPathComponent("second.md")
            try Data("Second document\n".utf8).write(to: secondFile)
            guard let second = await app.load(secondFile, workspace: folder, alongside: controller.window) else { throw Failure(message: "Could not open second tab") }
            try await waitUntil { second.editorController?.isReady == true }
            try require(controller.window?.tabGroup?.windows.count == 2, "files open in native document tabs")
            if let secondController = second.editorController { try await checkLayout(secondController) }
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
            let resourceSource = "---\ntitle: 'Resources $\\R^2$'\nmath:\n  R: '\\mathbb{R}'\nbibliography: refs.bib\n---\n\n# Resources\n\nSee [@smith2024].\n\n![Tiny image](pixel.png)\n\nEnd.\n"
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
            try await resourceController.call("window.coflat.command('find')")
            try await waitForScript(resourceController, "document.querySelector('.cm-search') !== null")
            try require(true, "Find and Replace opens the CodeMirror search panel")
            let screenshot = try await resourceController.webView.takeSnapshot(configuration: nil)
            if let data = screenshot.tiffRepresentation, let bitmap = NSBitmapImageRep(data: data), let png = bitmap.representation(using: .png, properties: [:]) {
                let output = URL(fileURLWithPath: ProcessInfo.processInfo.environment["COFLAT_TEST_OUTPUT"] ?? "/private/tmp/coflat-app-tests")
                try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
                try png.write(to: output.appendingPathComponent("editor.png"))
            }
            resourceDocument.close()
            try await checkTextEditor(app: app, folder: folder, alongside: controller.window)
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
            try captureWindow(largeController, name: "toolbar-scrolled")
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
            try await waitForScript(recoveredTextEditor, "document.querySelector('.text-editor') !== null")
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
            print("INTEGRATION TESTS PASSED")
            exit(0)
        } catch {
            fputs("INTEGRATION FAILED: \(error)\n", stderr)
            exit(1)
        }
    }
}
#endif
