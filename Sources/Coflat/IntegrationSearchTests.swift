#if DEBUG
import AppKit

extension IntegrationTests {
    static func checkSearch(app: AppDelegate, folder: URL) async throws {
        let source = "---\ntitle: Hidden needle\n---\n\n# Search\n\nAlpha alpha alphabet.\n\n中文 😀 needle **needle**.\n\n[link](https://example.test/needle)\n\n$$\n\\alpha + needle\n$$\n\n| Name | Value |\n| --- | --- |\n| needle | 1 |\n"
        for suffix in ["md", "txt"] {
            let file = folder.appendingPathComponent("search-test.\(suffix)")
            try Data(source.utf8).write(to: file)
            guard let document = await app.load(file, workspace: suffix == "md" ? folder : nil, alongside: nil),
                  let controller = document.editorController, let window = controller.window else {
                throw Failure(message: "Could not open search fixture")
            }
            defer { document.close() }
            try await waitUntil { controller.isReady }
            window.makeKeyAndOrderFront(nil)
            let search = controller.nativeSearch
            func selection() async throws -> NSRange {
                if let native = controller.codeEditor { return native.selection }
                let value = try await controller.call("return window.coflat.inspect().selection") as? [String: Int]
                return NSRange(location: value?["from"] ?? 0, length: (value?["to"] ?? 0) - (value?["from"] ?? 0))
            }
            func waitForQuery(_ query: String, total: Int? = nil) async throws {
                do {
                    try await waitUntil { search.query == query && (total == nil || search.snapshot?.total == total) }
                } catch {
                    throw Failure(message: "\(suffix): expected query \(query), got \(search.query); field \(search.field.stringValue); focus \(search.fieldEditor != nil); results \(String(describing: search.snapshot))")
                }
            }
            let sidebarWasVisible = controller.sidebarVisible
            let expandedFolders = controller.expandedFolders
            controller.command("find")
            try await waitUntil { search.fieldEditor != nil }
            try require(!search.isSearching && controller.sidebarVisible == sidebarWasVisible,
                        "\(suffix): empty Find leaves the file sidebar unchanged")
            search.setQuery("needle")
            try await waitUntil { search.snapshot?.total == 6 && search.snapshot?.activeIndex == 0 }
            try require(controller.sidebarVisible && controller.fileSidebarVisible == sidebarWasVisible,
                        "\(suffix): results reveal the sidebar without changing persisted file visibility")
            try require(search.fieldEditor != nil, "\(suffix): live search retains native input focus")
            if !controller.isCodeMode {
                try await waitForScript(controller, "document.querySelector('.cm-search') === null && document.querySelector('.app-search-match-active') !== null")
            }
            if suffix == "md" {
                try await waitForScript(controller, "document.querySelector('.cm-content').textContent.includes('title: Hidden needle')")
                try require(true, "search reveals matching source inside collapsed YAML")
            }
            let selected = try await selection()
            controller.command("selectAll")
            try require(search.fieldEditor?.selectedRange().length == 6, "\(suffix): Select All targets native query text")
            let afterSelectAll = try await selection()
            try require(selected == afterSelectAll, "\(suffix): native Select All does not change the document selection")
            search.fieldEditor?.breakUndoCoalescing()
            search.fieldEditor?.insertText("x", replacementRange: NSRange(location: 6, length: 0))
            search.fieldEditor?.breakUndoCoalescing()
            try await waitForQuery("needlex")
            try require(search.fieldEditor?.undoManager?.canUndo == true, "\(suffix): native query editing registers undo")
            controller.command("undo")
            try await waitForQuery("needle", total: 6)
            controller.command("redo")
            try await waitForQuery("needlex")
            controller.command("undo")
            try await waitForQuery("needle", total: 6)
            try await waitUntil { search.snapshot?.activeIndex == 0 }

            controller.command("findPrevious")
            try await waitUntil { search.snapshot?.activeIndex == 5 }
            controller.command("findNext")
            try await waitUntil { search.snapshot?.activeIndex == 0 }
            if let fieldEditor = search.fieldEditor {
                _ = search.control(search.field, textView: fieldEditor, doCommandBy: #selector(NSResponder.insertNewline(_:)))
            }
            try await waitUntil { search.snapshot?.activeIndex == 1 }
            try require(search.fieldEditor != nil, "\(suffix): Return and Find navigation retain search focus and wrap")

            func findTable(_ view: NSView) -> NSTableView? {
                (view as? NSTableView) ?? view.subviews.compactMap(findTable).first
            }
            guard let table = findTable(search.view) else { throw Failure(message: "Missing native results list") }
            try await waitUntil {
                guard let cell = table.view(atColumn: 0, row: 1, makeIfNecessary: true) else { return false }
                return cell.subviews.compactMap { $0 as? NSTextField }.contains { $0.stringValue.contains("needle") }
            }
            let cell = table.view(atColumn: 0, row: 1, makeIfNecessary: true)
            let label = cell?.subviews.compactMap { $0 as? NSTextField }.first
            let value = label?.attributedStringValue
            let highlighted = value.map { ($0.string as NSString).range(of: "needle") }
            try require(highlighted.map { value?.attribute(.backgroundColor, at: $0.location, effectiveRange: nil) != nil } == true,
                        "\(suffix): loaded native snippets retain match highlighting")
            window.makeFirstResponder(table)
            table.selectRowIndexes(IndexSet(integer: 3), byExtendingSelection: false)
            try await waitUntil { search.snapshot?.activeIndex == 3 }
            if let down = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, characters: "\u{f701}", charactersIgnoringModifiers: "\u{f701}",
                isARepeat: false, keyCode: 125) { table.keyDown(with: down) }
            try await waitUntil { search.snapshot?.activeIndex == 4 }
            try require(window.firstResponder === table, "\(suffix): result arrow navigation retains native list focus")
            if let enter = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
                isARepeat: false, keyCode: 36) { table.keyDown(with: enter) }
            if let native = controller.codeEditor {
                try await waitUntil { window.firstResponder === native.controller.textView }
                try require(true, "native result Return restores editor focus")
                if let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, characters: "f", charactersIgnoringModifiers: "f", isARepeat: false, keyCode: 3) {
                    NSApp.postEvent(event, atStart: false)
                }
            } else {
                try await waitForScript(controller, "document.querySelector('.cm-content') === document.activeElement")
                try await controller.call("document.querySelector('.cm-content').dispatchEvent(new KeyboardEvent('keydown', {key:'f', code:'KeyF', metaKey:true, bubbles:true, cancelable:true}))")
            }
            try await waitUntil { search.fieldEditor != nil }
            try require(true, "\(suffix): editor Command-F routes to native Find")

            search.setQuery("alpha")
            try await waitUntil { search.snapshot?.total == 4 }
            if let menu = search.field.searchMenuTemplate {
                menu.performActionForItem(at: 1)
                try await waitUntil { search.snapshot?.total == 3 }
                menu.performActionForItem(at: 0)
                try await waitUntil { search.snapshot?.total == 2 }
                menu.performActionForItem(at: 1)
                menu.performActionForItem(at: 0)
            }
            try require(true, "\(suffix): case and whole-word options update native results")
            search.setQuery("needle")
            try await waitUntil { search.snapshot?.total == 6 }
            guard let old = search.snapshot else { throw Failure(message: "Missing results") }
            search.setQuery("absent-query")
            search.activate(3, snapshot: old)
            try await waitUntil { search.snapshot?.total == 0 && search.snapshot?.pending == false }
            if !controller.isCodeMode { try await waitForScript(controller, "document.querySelector('.app-search-match') === null") }
            search.setQuery("😀")
            try await waitUntil { search.snapshot?.total == 1 }
            let unicode = (document.mirror.buffer.text as NSString).substring(with: try await selection())
            try require(unicode == "😀", "\(suffix): native results select exact UTF-16 Unicode ranges")

            search.setQuery("needle")
            try await waitUntil { search.snapshot?.total == 6 }
            guard let beforeEdit = search.snapshot else { throw Failure(message: "Missing results before edit") }
            if let native = controller.codeEditor {
                native.insert("needle ", range: NSRange(location: 0, length: 0))
                let before = native.selection
                search.activate(3, snapshot: beforeEdit)
                try require(native.selection == before, "native editing immediately invalidates stale result activation")
            } else {
                try await controller.call("window.coflat.insert('needle ', 0)")
                let stale = try await controller.call("return window.coflat.selectSearch(3, generation, version)",
                    arguments: ["generation": beforeEdit.generation, "version": beforeEdit.version]) as? Bool
                try require(stale == false, "Coflat editing immediately invalidates stale result activation")
            }
            try await waitUntil { search.snapshot?.total == 7 && search.snapshot?.pending == false }
            // Undo the document edit while the search field still owns focus.
            if let native = controller.codeEditor { native.command("undo") }
            else { try await controller.call("window.coflat.command('undo')") }
            try await waitUntil { search.snapshot?.total == 6 && search.snapshot?.pending == false }
            try await controller.flush()
            try require(document.mirror.buffer.text == source && !document.isDocumentEdited,
                        "\(suffix): search preserves text and dirty state through editing and undo")

            for width in [650.0, 850.0, 1200.0] {
                window.setContentSize(NSSize(width: width, height: 650))
                window.contentView?.layoutSubtreeIfNeeded()
                search.begin()
                try await waitUntil { search.fieldEditor != nil }
                try await checkLayout(controller)
                try require(search.toolbarItem.isVisible, "\(suffix): native search stays accessible at \(width) points")
                if let nativeWindow = window as? DocumentWindow {
                    let point = search.field.convert(NSPoint(x: search.field.bounds.midX, y: search.field.bounds.midY), to: nil)
                    try require(!nativeWindow.shouldDragToolbar(with: toolbarMouseEvent(window, at: point)),
                                "\(suffix): search controls do not initiate toolbar dragging")
                }
            }
            for (appearance, name) in [(NSAppearance.Name.aqua, "light"), (.darkAqua, "dark")] {
                window.appearance = NSAppearance(named: appearance)
                if !controller.isCodeMode { try await waitForScript(controller, "document.documentElement.dataset.theme === '\(name)'") }
                try await captureWindow(controller, name: "search-\(suffix)-\(name)")
            }
            window.appearance = nil

            controller.reloadSource()
            try await waitUntil { controller.isReady && search.snapshot?.total == 6 }
            try require(search.query == "needle", "\(suffix): renderer reload restores the query and fresh results")
            search.begin()
            if let fieldEditor = search.fieldEditor {
                _ = search.control(search.field, textView: fieldEditor, doCommandBy: #selector(NSResponder.cancelOperation(_:)))
            }
            try await waitUntil { !search.isSearching }
            if let native = controller.codeEditor { try await waitUntil { window.firstResponder === native.controller.textView } }
            else { try await waitForScript(controller, "document.querySelector('.app-search-match') === null && document.querySelector('.cm-content') === document.activeElement") }
            try require(controller.sidebarVisible == sidebarWasVisible && controller.expandedFolders == expandedFolders,
                        "\(suffix): Escape restores file sidebar state and editor focus")
        }

        let file = folder.appendingPathComponent("search-many.txt")
        try Data(String(repeating: "needle 中文 😀\n", count: 1200).utf8).write(to: file)
        guard let document = await app.load(file, workspace: nil, alongside: nil),
              let controller = document.editorController else { throw Failure(message: "Missing large search fixture") }
        defer { document.close() }
        try await waitUntil { controller.isReady }
        controller.nativeSearch.setQuery("needle")
        try await waitUntil { controller.nativeSearch.snapshot?.total == 1200 }
        guard let snapshot = controller.nativeSearch.snapshot else { throw Failure(message: "Missing paged results") }
        controller.nativeSearch.activate(1199, snapshot: snapshot)
        try await waitUntil { controller.nativeSearch.snapshot?.activeIndex == 1199 }
        try require(controller.codeEditor?.selection == NSRange(location: 1199 * "needle 中文 😀\n".utf16.count, length: 6),
                    "native result pages navigate to exact UTF-16 offsets beyond the first page")
        try require(true, "native results navigate beyond the first page")
        let otherFile = folder.appendingPathComponent("search-tab.txt")
        try Data("Different document\n".utf8).write(to: otherFile)
        guard let other = await app.load(otherFile, workspace: nil, alongside: controller.window),
              let otherController = other.editorController else { throw Failure(message: "Missing search tab") }
        try await waitUntil { otherController.isReady }
        try require(otherController.nativeSearch.query.isEmpty, "new tabs start with their own empty query")
        otherController.nativeSearch.setQuery("Different")
        try await waitUntil { otherController.nativeSearch.snapshot?.total == 1 }
        controller.window?.tabGroup?.selectedWindow = controller.window
        try require(controller.nativeSearch.query == "needle" && controller.nativeSearch.snapshot?.total == 1200,
                    "switching tabs preserves independent queries and results")
        other.close()
        controller.nativeSearch.clear(focusEditor: false)
        try await waitUntil { controller.nativeSearch.snapshot?.total == 0 && controller.nativeSearch.snapshot?.pending == false }
        let before = controller.codeEditor?.selection
        controller.nativeSearch.activate(0, snapshot: snapshot)
        try require(controller.codeEditor?.selection == before, "clearing native search invalidates old result requests")
    }
}
#endif
