import AppKit
import DocumentCore
import Synchronization

struct StoredDocument: Sendable {
    var mirror = DocumentMirror()
    var saved = Data()
    var savedText = ""
    var savingData: Data?
}

private struct SaveSnapshot {
    let text: String
    let data: Data
}

@MainActor
final class MarkdownDocument: NSDocument {
    nonisolated let storage = Mutex(StoredDocument())
    let recoveryID = UUID().uuidString
    var workspace: URL?
    var position = 0
    var editorController: EditorWindowController?
    private var recoveryTimer: Timer?
    private var checkpointTask: Task<Void, Never>?
    private var pendingCheckpoint: RecoverySnapshot?
    private var saving = false
    private var saveWaiters: [CheckedContinuation<Void, Never>] = []
    private var preparedAutosave: SaveSnapshot?
    private var closed = false
    private var fileWatchers: [DispatchSourceFileSystemObject] = []
    private var externalRefresh: Task<Void, Never>?

    override class var autosavesInPlace: Bool { true }
    // Private checkpoints protect untitled documents; closing still asks where to save.
    override class var autosavesDrafts: Bool { false }
    override var hasUndoManager: Bool { get { false } set {} }
    override func performActivity(withSynchronousWaiting waitSynchronously: Bool,
                                  using block: @escaping (@escaping () -> Void) -> Void) {
        // Saving must await WebKit replies and MainActor tasks. AppKit's
        // synchronous activity wait would block those replies when another
        // action (such as close or Save) arrives during an autosave. Keep the
        // activities serialized, but let the main run loop finish the save.
        super.performActivity(withSynchronousWaiting: false, using: block)
    }
    override var fileURL: URL? {
        didSet { Task { @MainActor [weak self] in self?.watchFile() } }
    }

    var mirror: DocumentMirror { storage.withLock { $0.mirror } }
    var resourceRoot: URL? {
        if let workspace, let fileURL, fileURL.path.hasPrefix(workspace.path + "/") { return workspace }
        return fileURL?.deletingLastPathComponent()
    }

    nonisolated override func read(from data: Data, ofType typeName: String) throws {
        let buffer = try TextBuffer(data: data)
        storage.withLock { $0 = StoredDocument(mirror: DocumentMirror(buffer: buffer), saved: data, savedText: buffer.text) }
    }

    nonisolated override func data(ofType typeName: String) throws -> Data {
        storage.withLock { $0.savingData ?? $0.mirror.buffer.data() }
    }

    nonisolated override func canAsynchronouslyWrite(to url: URL, ofType typeName: String, for saveOperation: NSDocument.SaveOperationType) -> Bool {
        true
    }

    override func makeWindowControllers() {
        let controller = EditorWindowController(document: self)
        editorController = controller
        addWindowController(controller)
        watchFile()
    }

    override func prepareSavePanel(_ savePanel: NSSavePanel) -> Bool {
        if fileType == "public.plain-text" { savePanel.allowsOtherFileTypes = true }
        return true
    }

    func acceptChanges(session: String, base: Int, revision: Int, changes: [TextEdit]) throws {
        try storage.withLock { try $0.mirror.apply(session: session, base: base, revision: revision, changes: changes) }
        sourceChanged()
    }

    func synchronize(session: String, revision: Int, source: String) throws {
        try storage.withLock { try $0.mirror.resynchronize(session: session, revision: revision, source: source) }
        sourceChanged()
    }

    private func sourceChanged() {
        let clean = storage.withLock { sameSource($0.mirror.buffer.text, $0.savedText) }
        updateChangeCount(clean ? .changeCleared : .changeDone)
        editorController?.updateStatus()
        if recoveryTimer == nil {
            recoveryTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.recoveryTimer = nil
                    self?.checkpoint()
                }
            }
        }
    }

    func restartSession() { storage.withLock { $0.mirror.restart() } }

    func checkpoint() {
        guard !closed else { return }
        guard (NSApp.delegate as? AppDelegate)?.testing != true else { return }
        pendingCheckpoint = recoverySnapshot()
        if checkpointTask == nil {
            checkpointTask = Task { @MainActor [weak self] in
                guard let self else { return }
                // Keep at most one queued snapshot while storage is busy.
                while let snapshot = pendingCheckpoint, !closed {
                    pendingCheckpoint = nil
                    do {
                        try await RecoveryVault.shared.write(snapshot)
                        editorController?.notice("", category: "recovery")
                    } catch {
                        editorController?.notice("Recovery backup could not be written: \(error.localizedDescription)", category: "recovery")
                    }
                }
                checkpointTask = nil
            }
        }
        (NSApp.delegate as? AppDelegate)?.rememberSession()
    }

    func recoverySnapshot() -> RecoverySnapshot {
        let snapshot = storage.withLock { $0 }
        return RecoverySnapshot(id: recoveryID, file: fileURL?.path, workspace: workspace?.path,
                                buffer: snapshot.mirror.buffer, baseline: snapshot.saved, position: position, fileType: fileType)
    }

    func recoveryRecord() -> RecoveryRecord { recoverySnapshot().record() }

    /// Recovery copies never change the document URL, baseline, or edited state.
    /// This is deliberately separate from Save/Save As and NSDocument autosave.
    @objc func saveSynchronizedCopy(_ sender: Any?) {
        guard let window = editorController?.window else { return }
        let panel = NSSavePanel()
        panel.title = "Save Synchronized Copy"
        panel.message = "This copy may not include edits that have not reached the native document. The original document will remain unchanged."
        panel.nameFieldStringValue = "Recovered-" + (fileURL?.lastPathComponent ?? "Untitled.md")
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let self, let url = panel.url else { return }
            Task { @MainActor in
                do { try await self.writeSynchronizedCopy(to: url) }
                catch { self.presentError(error) }
            }
        }
    }

    func writeSynchronizedCopy(to url: URL) async throws {
        if let original = fileURL,
           original.standardizedFileURL.resolvingSymlinksInPath() == url.standardizedFileURL.resolvingSymlinksInPath() {
            throw NSError(domain: "Coflat.Recovery", code: 2, userInfo: [NSLocalizedDescriptionKey: "Choose a different location for the synchronized copy. The original file cannot be replaced while the editor is unavailable."])
        }
        let buffer = storage.withLock { $0.mirror.buffer }
        try await Task.detached(priority: .userInitiated) { try buffer.data().write(to: url, options: .atomic) }.value
    }

    /// Every save path, including AppKit autosave, waits for the WebKit revision barrier.
    override func save(to url: URL, ofType typeName: String, for saveOperation: NSDocument.SaveOperationType,
                       completionHandler: @escaping (Error?) -> Void) {
        if let snapshot = preparedAutosave,
           [.autosaveInPlaceOperation, .autosaveElsewhereOperation, .autosaveAsOperation].contains(saveOperation) {
            // super.autosave owns file access here. Do not suspend before
            // super.save starts the write and can unblock that access itself.
            preparedAutosave = nil
            write(snapshot, to: url, ofType: typeName, for: saveOperation, completionHandler: completionHandler)
            return
        }
        Task { @MainActor in
            await beginSave()
            do {
                let snapshot = try await prepareSave(to: url, operation: saveOperation)
                write(snapshot, to: url, ofType: typeName, for: saveOperation) { error in
                    completionHandler(error)
                    self.finishSave()
                }
            } catch {
                checkpoint()
                completionHandler(error)
                finishSave()
            }
        }
    }

    override func autosave(withImplicitCancellability implicitlyCancellable: Bool,
                           completionHandler: @escaping (Error?) -> Void) {
        Task { @MainActor in
            await beginSave()
            do {
                // NSDocument acquires file access before calling save(to:...).
                // Flush WebKit first, otherwise the next edit's change-count
                // update can wait on a lock whose owner is waiting for WebKit.
                preparedAutosave = try await prepareSave(to: fileURL,
                    operation: fileURL == nil ? .autosaveElsewhereOperation : .autosaveInPlaceOperation)
                super.autosave(withImplicitCancellability: implicitlyCancellable) { error in
                    self.preparedAutosave = nil
                    completionHandler(error)
                    self.finishSave()
                }
            } catch {
                preparedAutosave = nil
                checkpoint()
                completionHandler(error)
                finishSave()
            }
        }
    }

    private func beginSave() async {
        if saving { await withCheckedContinuation { saveWaiters.append($0) } }
        saving = true
    }

    private func prepareSave(to url: URL?, operation: NSDocument.SaveOperationType) async throws -> SaveSnapshot {
        guard let controller = editorController, controller.isReady else { throw DocumentError.notReady }
        if let url { try await checkExternalChangesBeforeSaving(to: url, operation: operation) }
        // Flush after any conflict sheet, immediately before capturing the buffer.
        // No normal save path may fall back to an unverified native snapshot.
        try await controller.flush()
        let buffer = storage.withLock { $0.mirror.buffer }
        let data = await Task.detached(priority: .userInitiated) { buffer.data() }.value
        return SaveSnapshot(text: buffer.text, data: data)
    }

    private func write(_ snapshot: SaveSnapshot, to url: URL, ofType typeName: String,
                       for operation: NSDocument.SaveOperationType, completionHandler: @escaping (Error?) -> Void) {
        storage.withLock { $0.savingData = snapshot.data }
        // Retain NSDocument's safe-write/conflict checks and asynchronous disk IO.
        super.save(to: url, ofType: typeName, for: operation) { error in
            self.storage.withLock { $0.savingData = nil }
            if error == nil, operation != .saveToOperation {
                self.storage.withLock { $0.saved = snapshot.data; $0.savedText = snapshot.text }
                let clean = self.storage.withLock { sameSource($0.mirror.buffer.text, snapshot.text) }
                if !clean { self.updateChangeCount(.changeDone) }
                self.editorController?.updateStatus()
                self.editorController?.notice("", category: "conflict")
                self.checkpoint()
            }
            completionHandler(error)
        }
    }

    private func finishSave() {
        if saveWaiters.isEmpty { saving = false }
        else { saveWaiters.removeFirst().resume() }
    }

    override func canClose(withDelegate delegate: Any, shouldClose shouldCloseSelector: Selector?, contextInfo: UnsafeMutableRawPointer?) {
        // Failed opens have no editor to flush.
        guard editorController != nil else {
            super.canClose(withDelegate: delegate, shouldClose: shouldCloseSelector, contextInfo: contextInfo)
            return
        }
        Task { @MainActor in
            do {
                guard let controller = editorController else { throw DocumentError.notReady }
                if controller.isReady {
                    try await controller.flush()
                } else {
                    guard let window = controller.window else { throw DocumentError.notReady }
                    let alert = NSAlert()
                    alert.messageText = "Close without synchronizing the editor?"
                    alert.informativeText = "Unsaved edits will be discarded. Cancel and use Save Copy in the recovery bar to preserve the latest acknowledged text first."
                    alert.addButton(withTitle: "Cancel")
                    alert.addButton(withTitle: "Discard and Close")
                    guard await alert.beginSheetModal(for: window) == .alertSecondButtonReturn else { throw CocoaError(.userCancelled) }
                    updateChangeCount(.changeCleared)
                }
                checkpoint()
                super.canClose(withDelegate: delegate, shouldClose: shouldCloseSelector, contextInfo: contextInfo)
            } catch {
                if (error as? CocoaError)?.code != .userCancelled { presentError(error) }
                // NSDocumentController must receive a refusal, including during deferred quit.
                if let selector = shouldCloseSelector, let target = delegate as? NSObject,
                   target.responds(to: selector), let implementation = target.method(for: selector) {
                    typealias Reply = @convention(c) (AnyObject, Selector, NSDocument, Bool, UnsafeMutableRawPointer?) -> Void
                    unsafeBitCast(implementation, to: Reply.self)(target, selector, self, false, contextInfo)
                }
            }
        }
    }

    override func revert(toContentsOf url: URL, ofType typeName: String) throws {
        try super.revert(toContentsOf: url, ofType: typeName)
        editorController?.reloadSource()
        watchFile()
        checkpoint()
    }

    override func close() {
        closed = true
        recoveryTimer?.invalidate()
        recoveryTimer = nil
        pendingCheckpoint = nil
        externalRefresh?.cancel()
        fileWatchers.forEach { $0.cancel() }; fileWatchers.removeAll()
        editorController?.dispose()
        editorController = nil
        Task { await RecoveryVault.shared.remove(recoveryID) }
        super.close()
        (NSApp.delegate as? AppDelegate)?.rememberSession()
    }

    private func watchFile() {
        fileWatchers.forEach { $0.cancel() }; fileWatchers.removeAll()
        guard let fileURL, !closed else { return }
        for url in [fileURL, fileURL.deletingLastPathComponent()] {
            let descriptor = Darwin.open(url.path, O_EVTONLY)
            guard descriptor >= 0 else { continue }
            let watcher = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor, eventMask: [.write, .delete, .rename], queue: .main)
            watcher.setEventHandler { [weak self] in
                guard let self else { return }
                self.externalRefresh?.cancel()
                self.externalRefresh = Task { @MainActor [weak self] in
                    do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                    await self?.refreshExternalChanges()
                }
            }
            watcher.setCancelHandler { Darwin.close(descriptor) }
            fileWatchers.append(watcher); watcher.resume()
        }
    }

    func refreshExternalChanges() async {
        guard !closed, !saving, let fileURL, let controller = editorController, controller.isReady else { return }
        do {
            let data = try await Task.detached(priority: .utility) { try Data(contentsOf: fileURL) }.value
            guard !Task.isCancelled, data != storage.withLock({ $0.saved }) else { return }
            try await controller.flush(hold: true)
            if isDocumentEdited {
                controller.releaseInput()
                controller.notice("This file changed outside Coflat. Save to resolve the conflict, or Revert to load the disk version.", category: "conflict")
                return
            }
            try read(from: data, ofType: fileType ?? "net.daringfireball.markdown")
            fileModificationDate = (try? FileManager.default.attributesOfItem(atPath: fileURL.path)[.modificationDate]) as? Date
            updateChangeCount(.changeCleared)
            controller.reloadSource()
            watchFile()
        } catch {
            controller.releaseInput()
            if !Task.isCancelled { controller.notice("The file could not be refreshed: \(error.localizedDescription)", category: "conflict") }
        }
    }

    private func checkExternalChangesBeforeSaving(to target: URL, operation: NSDocument.SaveOperationType) async throws {
        guard target == fileURL else { return }
        let data: Data?
        do { data = try await Task.detached(priority: .userInitiated) { try Data(contentsOf: target) }.value }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { data = nil }
        let baseline = storage.withLock { $0.saved }
        guard data != baseline else { return }
        if operation == .autosaveInPlaceOperation || operation == .autosaveElsewhereOperation {
            editorController?.notice("Autosave paused: this file changed outside Coflat. Save to resolve the conflict.", category: "conflict")
            throw CocoaError(.userCancelled)
        }
        let alert = NSAlert()
        alert.messageText = "The file changed outside Coflat"
        alert.informativeText = "Replace the disk version with your edits, or cancel and use Save As to keep both versions."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Replace Disk Version")
        guard let window = editorController?.window else { throw CocoaError(.userCancelled) }
        let response = await alert.beginSheetModal(for: window)
        guard response == .alertSecondButtonReturn else { throw CocoaError(.userCancelled) }
        storage.withLock { $0.saved = data ?? Data(); $0.savedText = (try? TextBuffer(data: data ?? Data()).text) ?? "" }
        fileModificationDate = (try? FileManager.default.attributesOfItem(atPath: target.path)[.modificationDate]) as? Date
    }
}
