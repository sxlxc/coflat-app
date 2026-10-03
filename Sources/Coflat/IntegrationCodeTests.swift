#if DEBUG
import AppKit
import CodeEditLanguages
import DocumentCore

extension IntegrationTests {
    static func checkCodeModes(app: AppDelegate, folder: URL, alongside: NSWindow?) async throws {
        let file = folder.appendingPathComponent("dual-mode.md")
        let bytes = Data("\u{feff}# Heading\r\n\r\n中文 😀 **bold**\r\n".utf8)
        try bytes.write(to: file)
        guard let document = await app.load(file, workspace: folder, alongside: alongside),
              let editor = document.editorController else { throw Failure(message: "Could not open mode-switch document") }
        try await waitUntil { editor.isReady }
        try require(!editor.isCodeMode, "Markdown defaults to Coflat mode")
        try await editor.call("window.coflat.insert('Web edit\\n', 0)")
        try await editor.setCodeMode(true)
        guard let native = editor.codeEditor else { throw Failure(message: "Missing Code mode") }
        try require(native.text.hasPrefix("Web edit\n") && document.isDocumentEdited, "mode switch retains pending Coflat edits and dirty state")
        try require(native.controller.language == .markdown, "Markdown Code mode selects the Markdown grammar")
        native.insert("Native edit\n", range: NSRange(location: 0, length: 0))
        editor.command("undo")
        try require(!native.text.hasPrefix("Native"), "Code mode supports native undo")
        editor.command("redo")
        let expected = native.text
        native.select(NSRange(location: 0, length: 6))
        editor.nativeSearch.setQuery("absent query")
        editor.nativeSearch.navigate(1)
        try await waitUntil { editor.nativeSearch.snapshot?.total == 0 }
        editor.nativeSearch.navigate(-1)
        editor.nativeSearch.setQuery("edit")
        editor.nativeSearch.navigate(1)
        try await waitUntil { editor.nativeSearch.snapshot?.total == 2 }
        let sourceSelection = native.selection
        try await captureWindow(editor, name: "markdown-code-mode")
        try await editor.setCodeMode(false)
        try await waitUntil { editor.isReady }
        try await editor.flush()
        try require(document.mirror.buffer.text == expected, "returning to Coflat preserves native edits")
        try await waitForScript(editor, "window.coflat.inspect().source === window.coflat.inspect().cstText")
        try await waitForScript(editor, "window.coflat.inspect().selection.from === \(sourceSelection.location) && window.coflat.inspect().selection.to === \(NSMaxRange(sourceSelection))")
        try await waitUntil { editor.nativeSearch.snapshot?.total == 2 }
        try await save(document, to: file)
        try require(try Data(contentsOf: file) == document.mirror.buffer.data(), "Markdown saves after round-trip mode switching")
        try require(document.mirror.buffer.bom && document.mirror.buffer.endings.allSatisfy { $0 == "\r\n" }, "mode switching retains BOM and line endings")
        try await editor.setCodeMode(true)
        let codeCopy = folder.appendingPathComponent("dual-mode-copy.md")
        try await save(document, to: codeCopy, operation: .saveAsOperation)
        document.close()
        guard let reopened = await app.load(codeCopy, workspace: folder, alongside: alongside),
              let reopenedEditor = reopened.editorController else { throw Failure(message: "Could not reopen Code mode") }
        try require(reopenedEditor.isCodeMode && reopenedEditor.codeEditor?.text == expected, "Markdown remembers Code mode after Save As and reopening")
        // Exercise the first-ever WebKit load after launching directly into Code mode.
        try await reopenedEditor.setCodeMode(false)
        try await waitUntil { reopenedEditor.isReady }
        try await waitForScript(reopenedEditor, "window.coflat.inspect().source === window.coflat.inspect().cstText")
        reopened.close()

        let swift = folder.appendingPathComponent("highlight.swift")
        try Data("let value = 42 // comment\n".utf8).write(to: swift)
        guard let code = await app.load(swift, workspace: folder, alongside: alongside),
              let sourceEditor = code.editorController?.codeEditor else { throw Failure(message: "Missing highlighting editor") }
        try require(sourceEditor.controller.language == .swift, "file extension selects Swift syntax highlighting")
        try await waitUntil {
            let storage = sourceEditor.controller.textView.textStorage
            let keyword = storage?.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor
            let value = storage?.attribute(.foregroundColor, at: 4, effectiveRange: nil) as? NSColor
            return keyword != nil && value != nil && keyword != value
        }
        try require(true, "Tree-sitter applies distinct syntax colors to native text")
        try await captureWindow(code.editorController!, name: "native-swift-highlighting")
        try Data("let externallyChanged = true\n".utf8).write(to: swift)
        await code.refreshExternalChanges()
        try require(sourceEditor.text == "let externallyChanged = true\n", "clean native documents reload external edits")
        sourceEditor.insert("// Local\n", range: NSRange(location: 0, length: 0))
        try Data("// External conflict\n".utf8).write(to: swift)
        await code.refreshExternalChanges()
        try require(sourceEditor.text.hasPrefix("// Local") && code.isDocumentEdited,
                    "native external conflicts preserve local edits")
        code.close()
    }
}
#endif
