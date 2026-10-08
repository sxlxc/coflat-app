#if DEBUG
import AppKit

extension IntegrationTests {
    static func checkOutline(app: AppDelegate, folder: URL) async throws {
        let file = folder.appendingPathComponent("outline.md")
        let prose = String(repeating: "A paragraph with 中文 and 😀.\n\n", count: 60)
        let title = "A long section title that must be truncated in the toolbar while remaining available in the native selector"
        let source = "# Introduction\n\n" + prose + "## \(title) {#sec:target}\n\nTarget body.\n\n### Hidden third level\n\n"
            + prose + "# Conclusion\n\n[Return to target](#sec:target)\n\n" + prose + "# Aside {-}\n\n# Aside {-}\n"
        try Data(source.utf8).write(to: file)
        guard let document = await app.load(file, workspace: folder, alongside: nil),
              let controller = document.editorController, let window = controller.window else {
            throw Failure(message: "Missing outline fixture")
        }
        defer { document.close() }
        window.setContentSize(NSSize(width: 1200, height: 850))
        try await waitUntil { controller.isReady && controller.documentOutline.headings.count == 5 }
        let outline = controller.documentOutline
        try require(outline.headings.map(\.number) == ["1", "1.1", "2", "", ""],
                    "outline includes only levels one and two with displayed section numbering")
        try require(outline.selector.numberOfItems == 6, "native selector preserves duplicate unnumbered titles")
        outline.selector.menu?.update()
        try require(outline.selector.itemArray.dropFirst().allSatisfy(\.isEnabled), "native section menu choices are enabled")
        controller.showOutline(nil)
        window.makeKeyAndOrderFront(nil)
        try require(controller.showingOutline && controller.sidebarVisible, "TOC replaces the file dock")
        let target = (source as NSString).range(of: "## \(title)").location
        let ratioCheck = """
            (() => {
                const ratio = window.coflat.inspect().cursorViewportRatio;
                return ratio >= .60 && ratio <= .65;
            })()
            """
        // Dispatch the native control action without blocking on an open menu.
        outline.selector.selectItem(at: 2)
        outline.selector.sendAction(outline.selector.action, to: outline.selector.target)
        try await waitForScript(controller, "window.coflat.inspect().selection.from === \(target)")
        try await waitForScript(controller, ratioCheck)
        try require(outline.selector.title.hasSuffix("...") && outline.selector.title.count <= 35
                    && outline.selector.titleOfSelectedItem == outline.headings[1].label
                    && outline.selector.toolTip == outline.headings[1].label,
                    "toolbar caption is capped while the native menu and tooltip keep the full section title")
        if let frame = window.contentView?.superview {
            func labels(_ view: NSView) -> [NSTextField] {
                ((view as? NSTextField).map { [$0] } ?? []) + view.subviews.flatMap(labels)
            }
            guard let paperTitle = labels(frame).first(where: {
                $0.stringValue == window.title && $0.convert($0.bounds, to: nil).minY >= window.contentLayoutRect.maxY
            }) else { throw Failure(message: "Missing paper title beside section selector") }
            try require(outline.selector.convert(outline.selector.bounds, to: nil).minX >= paperTitle.convert(paperTitle.bounds, to: nil).maxX,
                        "section selector follows the native paper title")
        }
        let originalFrame = window.frame
        for width in [650.0, 850.0, 1200.0] {
            window.setContentSize(NSSize(width: width, height: 650))
            window.contentView?.layoutSubtreeIfNeeded()
            try await checkLayout(controller)
            try require(controller.nativeSearch.toolbarItem.isVisible, "search remains accessible beside sections at \(width) points")
            try require(window.toolbar?.items.first(where: { $0.itemIdentifier.rawValue == "section" })?.isVisible == true,
                        "section selector remains visible at \(width) points")
        }
        window.setFrame(originalFrame, display: true)
        try require(true, "native section selector scrolls the cursor to 60–65% of the visible editor")

        // Returning to the current section must work even though the row is already selected.
        controller.nativeSearch.setQuery("Target body")
        try await waitUntil { controller.nativeSearch.snapshot?.total == 1 }
        controller.nativeSearch.navigate(1)
        try await waitForScript(controller, "window.coflat.inspect().selection.from > \(target)")
        try await waitForScript(controller, ratioCheck)
        controller.nativeSearch.setQuery("")
        try require(controller.showingOutline && controller.sidebarVisible, "ending search restores the TOC dock")
        func findTable(_ view: NSView) -> NSTableView? {
            if let table = view as? NSTableView { return table }
            return view.subviews.compactMap(findTable).first
        }
        guard let table = findTable(outline.view) else { throw Failure(message: "Missing outline table") }
        table.sendAction(table.action, to: table.target)
        try await waitForScript(controller, "window.coflat.inspect().selection.from === \(target)")
        try await waitForScript(controller, ratioCheck)

        window.makeFirstResponder(table)
        guard let down = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                         windowNumber: window.windowNumber, context: nil, characters: "\u{f701}",
                                         charactersIgnoringModifiers: "\u{f701}", isARepeat: false, keyCode: 125),
              let enter = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                          windowNumber: window.windowNumber, context: nil, characters: "\r",
                                          charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36) else {
            throw Failure(message: "Could not create outline keyboard events")
        }
        table.keyDown(with: down)
        try await waitForScript(controller, "window.coflat.inspect().selection.from === \(outline.headings[2].from)")
        table.keyDown(with: enter)
        try await waitForScript(controller, "document.activeElement === document.querySelector('.cm-content')")
        try require(true, "TOC arrow keys navigate and Return focuses the editor")
        try await waitForScript(controller, "document.querySelector('a[href=\"#sec:target\"]') !== null")
        try await controller.call("""
            const link = document.querySelector('a[href="#sec:target"]');
            link.dispatchEvent(new MouseEvent('mousedown', { bubbles: true, cancelable: true, altKey: true }));
            link.dispatchEvent(new MouseEvent('click', { bubbles: true, cancelable: true, altKey: true }));
            """)
        try await waitForScript(controller, "window.coflat.inspect().selection.from === \(target)")
        try await waitForScript(controller, ratioCheck)
        try require(true, "Option-click fragment jumps use the same viewport placement")

        try await controller.call("window.coflat.insert('😀 prefix\\n\\n', 0)")
        let stale = try await controller.call("return window.coflat.jumpToSection(from, 0, window.coflat.inspect().session)", arguments: ["from": target]) as? Bool
        try require(stale == false, "edits invalidate stale section destinations immediately")
        try await waitUntil { outline.headings[1].from == target + "😀 prefix\n\n".utf16.count }
        try await controller.call("window.coflat.command('undo')")
        try await waitUntil { outline.headings[1].from == target }
        outline.selector.selectItem(at: 2)
        outline.selector.sendAction(outline.selector.action, to: outline.selector.target)
        try await waitForScript(controller, "window.coflat.inspect().selection.from === \(target)")
        try await controller.flush()
        try Data((source + "\nExternal change.\n").utf8).write(to: file)
        await document.refreshExternalChanges()
        try await waitUntil { controller.isReady }
        try await waitForScript(controller, ratioCheck)
        try require(true, "external file reload reveals the restored cursor at the same viewport position")

        try await controller.setCodeMode(true)
        try require(!outline.selector.isEnabled, "Code mode disables the rich document outline")
        guard let native = controller.codeEditor else { throw Failure(message: "Missing native editor") }
        for position in [target, target + 3, target / 2] {
            native.select(NSRange(location: position, length: 0))
            try await waitUntil {
                let textView = native.controller.textView!
                guard let caret = textView.layoutManager.rectForOffset(position) else { return false }
                let ratio = (caret.midY - textView.visibleRect.minY) / textView.visibleRect.height
                return ratio >= 0.60 && ratio <= 0.65
            }
        }
        try require(true, "native jumps reposition both visible and offscreen targets")
        try await controller.setCodeMode(false)
        try await waitUntil { controller.isReady && outline.selector.isEnabled }
        // Empty and replaced outlines must clear the old rows and destinations.
        try await controller.call("window.coflat.command('selectAll'); window.coflat.insert('No sections')")
        try await waitUntil { outline.headings.isEmpty && outline.selector.numberOfItems == 1 }
        try require(!outline.selector.isEnabled, "removing all sections clears both native navigation controls")
        try await controller.call("window.coflat.command('undo')")
        try await waitUntil { outline.headings.count == 5 }
        controller.showFiles(nil)
        try require(!controller.showingOutline && controller.sidebarVisible, "file dock can be restored after navigation")
    }
}
#endif
