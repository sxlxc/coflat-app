#if DEBUG
import AppKit
import DocumentCore

extension IntegrationTests {
    static func checkNarrowLayout(_ controller: EditorWindowController) async throws {
        guard let window = controller.window else { throw Failure(message: "Missing layout window") }
        let original = window.frame
        defer { window.setFrame(original, display: true) }
        for width in [650.0, 850.0, 1200.0] {
            window.setContentSize(NSSize(width: width, height: 650))
            window.contentView?.layoutSubtreeIfNeeded()
            try require(window.frame.width <= width + 2, "window supports \(width)-point layout")
            try await checkLayout(controller)
        }
    }

    static func checkRendererSafety(app: AppDelegate, folder: URL) async throws {
        let file = folder.appendingPathComponent("renderer-safety.md")
        try Data("Original\n".utf8).write(to: file)
        guard let document = await app.load(file, workspace: folder, alongside: nil),
              let controller = document.editorController else { throw Failure(message: "Missing renderer test document") }
        defer { document.close() }
        try await waitUntil { controller.isReady }
        try await controller.call("window.coflat.insert('Acknowledged ', 0)")
        try await controller.flush()
        let acknowledged = document.mirror.buffer.data()
        let baseline = try Data(contentsOf: file)

        do {
            try await controller.call("return await new Promise(resolve => setTimeout(resolve, 5000))", timeout: 0.05)
            throw Failure(message: "UI call should time out")
        } catch DocumentError.editorTimeout {}
        try require(controller.isReady, "cosmetic RPC timeout does not disable saving")

        let oldCall = Task { @MainActor in
            try await controller.call("return await new Promise(resolve => setTimeout(resolve, 5000))", timeout: 0.5, requiresResponsiveEditor: true)
        }
        try await Task.sleep(for: .milliseconds(50))
        controller.reloadSource()
        do {
            _ = try await oldCall.value
            throw Failure(message: "Old page invocation should be cancelled")
        } catch let error as CocoaError {
            try require(error.code == .userCancelled, "reload immediately cancels old-page calls")
        }
        try await waitUntil { controller.isReady }
        try await Task.sleep(for: .milliseconds(600))
        try require(controller.isReady, "old-page deadline cannot invalidate the new renderer")

        do {
            try await controller.call("return await new Promise(resolve => setTimeout(resolve, 5000))", timeout: 0.05, requiresResponsiveEditor: true)
            throw Failure(message: "Synchronization call should time out")
        } catch DocumentError.editorTimeout {}
        try require(!controller.isReady, "synchronization timeout pauses normal saves")
        for operation in [NSDocument.SaveOperationType.saveOperation, .autosaveInPlaceOperation, .saveAsOperation] {
            do {
                try await save(document, to: file, operation: operation)
                throw Failure(message: "Unresponsive editor unexpectedly saved")
            } catch DocumentError.notReady {}
        }
        try require(try Data(contentsOf: file) == baseline, "normal save paths leave original bytes unchanged while stalled")
        let copy = folder.appendingPathComponent("synchronized-copy.md")
        try await document.writeSynchronizedCopy(to: copy)
        try require(try Data(contentsOf: copy) == acknowledged && document.fileURL == file && document.isDocumentEdited,
                    "explicit recovery copy preserves acknowledged text without changing document state")
        do {
            try await document.writeSynchronizedCopy(to: file)
            throw Failure(message: "Recovery copy overwrote original")
        } catch let error as NSError {
            try require(error.domain == "Coflat.Recovery", "recovery copy refuses the original path")
        }
        controller.reloadSource()
        try await waitUntil { controller.isReady }
        try await save(document, to: file)
        try require(try Data(contentsOf: file) == acknowledged, "normal saving resumes after renderer initialization")

        controller.notice("Conflict", category: "conflict")
        controller.notice("Bibliography", category: "bibliography")
        try await waitForScript(controller, "document.querySelector('#notice').textContent.includes('Conflict') && document.querySelector('#notice').textContent.includes('Bibliography')")
        controller.notice("", category: "conflict")
        try await waitForScript(controller, "!document.querySelector('#notice').textContent.includes('Conflict') && document.querySelector('#notice').textContent.includes('Bibliography')")
        try require(true, "resolving one notice does not erase unrelated feedback")
        let barrier = try await controller.call("return await window.coflat.barrier()") as? [String: Any]
        try require(barrier?["source"] == nil && barrier?["revision"] != nil, "normal save barrier does not transfer a full source snapshot")
    }

    static func checkSessionRestoration(app: AppDelegate, folder: URL) async throws {
        let project = folder.appendingPathComponent("session-project").standardizedFileURL.resolvingSymlinksInPath()
        let empty = folder.appendingPathComponent("empty-project").standardizedFileURL.resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        let files = ["one.md", "two.md", "separate.md"].map { project.appendingPathComponent($0) }
        for file in files { try Data("Session text\n".utf8).write(to: file) }
        let frame = NSStringFromRect(NSRect(x: 50, y: 80, width: 850, height: 650))
        let sessions = [
            WindowSession(documents: files.prefix(2).map { SessionEntry(file: $0.path, workspace: project.path, position: 3) },
                          workspace: project.path, selectedFile: files[0].path, frame: frame, sidebarVisible: false, expandedFolders: []),
            WindowSession(documents: [SessionEntry(file: files[2].path, workspace: project.path, position: 5)],
                          workspace: project.path, selectedFile: files[2].path, frame: frame, sidebarVisible: true, expandedFolders: []),
            WindowSession(documents: [], workspace: empty.path, selectedFile: nil, frame: frame, sidebarVisible: true, expandedFolders: [])
        ]
        let decoded = try JSONDecoder().decode([WindowSession].self, from: JSONEncoder().encode(sessions))
        await app.restoreWindows(decoded)
        let opened = app.documents.documents.compactMap { $0 as? MarkdownDocument }.filter { $0.workspace == project }
        defer {
            opened.forEach { $0.close() }
            app.openWorkspace(empty).close()
        }
        try await waitUntil { opened.allSatisfy { $0.editorController?.isReady == true } }
        let captured = app.captureSession().filter { $0.workspace == project.path || $0.workspace == empty.path }
        try require(captured.count == 3, "session restores separate windows in one project and an empty workspace")
        guard let tabs = captured.first(where: { $0.documents.count == 2 }) else { throw Failure(message: "Missing restored tab group") }
        try require(tabs.documents.map(\.file) == Array(files.prefix(2)).map(\.path) && tabs.selectedFile == files[0].path,
                    "session preserves tab order and selected document")
        try require(!tabs.sidebarVisible && tabs.documents.allSatisfy { $0.position == 3 }, "session preserves sidebar visibility and caret positions")
        try require(captured.contains { $0.documents.isEmpty && $0.workspace == empty.path }, "empty workspaces are persisted without untitled drafts")
    }

    static func checkWorkspaceAdoption(app: AppDelegate, folder: URL) async throws {
        let project = folder.appendingPathComponent("adoption")
        let chapters = project.appendingPathComponent("chapters")
        try FileManager.default.createDirectory(at: chapters, withIntermediateDirectories: true)
        let file = chapters.appendingPathComponent("paper.md")
        try Data("Paper\n".utf8).write(to: file)
        try Data("reference".utf8).write(to: project.appendingPathComponent("refs.bib"))
        guard let document = await app.load(file, workspace: nil, alongside: nil),
              let controller = document.editorController else { throw Failure(message: "Missing standalone document") }
        defer { document.close() }
        try await waitUntil { controller.isReady }
        try await controller.call("window.coflat.insert('Local ', 0)")
        let workspace = app.openWorkspace(project)
        let reopened = await app.load(file, workspace: project, alongside: workspace.window)
        try await waitUntil { controller.isReady }
        try require(reopened === document && document.mirror.buffer.text == "Local Paper\n", "workspace adoption preserves pending standalone edits")
        let resource = try ResourceAccess.resolve("../refs.bib", document: file, root: document.resourceRoot)
        try require(resource.lastPathComponent == "refs.bib", "workspace adoption grants parent-directory resources")
        try require(app.openWorkspace(project) === controller, "opening an active project focuses its existing document window")
    }
}
#endif
