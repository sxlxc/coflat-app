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
            document.save(to: file, ofType: "net.daringfireball.markdown", for: operation) { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            }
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
            guard let document = await app.load(file, workspace: folder, alongside: nil), let controller = document.editorController else {
                throw Failure(message: "Could not open native document")
            }
            try await waitUntil { controller.isReady }
            if launchOnly {
                print("LAUNCH_READY")
                let hold = Double(ProcessInfo.processInfo.environment["COFLAT_LAUNCH_HOLD_SECONDS"] ?? "0.5") ?? 0.5
                try await Task.sleep(for: .seconds(hold))
                document.close()
                exit(0)
            }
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
            let resourceSource = "---\nbibliography: refs.bib\n---\n\n# Resources\n\nSee [@smith2024].\n\n![Tiny image](pixel.png)\n\nEnd.\n"
            try Data(resourceSource.utf8).write(to: resourceFile)
            try Data("@article{smith2024, author={Smith, Jane}, title={A Test Paper}, year={2024}, journal={Testing}}".utf8).write(to: folder.appendingPathComponent("refs.bib"))
            let pixel = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1, pixelsHigh: 1, bitsPerSample: 8,
                samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 4, bitsPerPixel: 32)!
            pixel.setColor(NSColor(deviceRed: 0.2, green: 0.4, blue: 0.7, alpha: 1), atX: 0, y: 0)
            let png = pixel.representation(using: .png, properties: [:])!
            try png.write(to: folder.appendingPathComponent("pixel.png"))
            guard let resourceDocument = await app.load(resourceFile, workspace: folder, alongside: controller.window), let resourceController = resourceDocument.editorController else { throw Failure(message: "Resource document failed") }
            try await waitUntil { resourceController.isReady }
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
            let corrupt = RecoveryVault.directory.appendingPathComponent("corrupt.json")
            try Data("invalid json".utf8).write(to: corrupt)
            let records = RecoveryVault.records()
            try require(records.records.count == 2 && records.errors.count == 1, "one corrupt recovery record does not hide valid drafts")
            await app.restoreSession()
            let restored = app.documents.documents.compactMap { $0 as? MarkdownDocument }
            try await waitUntil { restored.allSatisfy { $0.editorController?.isReady == true } }
            try require(restored.contains { $0.fileURL == deletedFile && $0.mirror.buffer.text.isEmpty }, "recovery retains a draft that deleted all text")
            try require(restored.contains { $0.fileURL == nil && $0.mirror.buffer.text == "Recovered local version\n" }, "conflicting recovery opens an untitled copy")
            try require(try Data(contentsOf: conflictingFile) == Data("External version\n".utf8), "recovery leaves the external version intact")
            restored.forEach { $0.close() }
            try FileManager.default.removeItem(at: corrupt)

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
