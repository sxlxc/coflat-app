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
        let record = recoveryRecord()
        Task { @MainActor [weak self] in
            do { try await RecoveryVault.shared.write(record) }
            catch { self?.editorController?.notice("Recovery backup could not be written: \(error.localizedDescription)") }
        }
        (NSApp.delegate as? AppDelegate)?.rememberSession()
    }

    func recoveryRecord() -> RecoveryRecord {
        let snapshot = storage.withLock { $0 }
        return RecoveryRecord(id: recoveryID, file: fileURL?.path, workspace: workspace?.path,
                              source: snapshot.mirror.buffer.data(), baseline: snapshot.saved, position: position, fileType: fileType)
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
        if let controller = editorController, controller.isReady { try await controller.flush() }
        else if editorController?.recovering != true { throw DocumentError.notReady }
        if let url { try await checkExternalChangesBeforeSaving(to: url, operation: operation) }
        if let controller = editorController, controller.isReady { try await controller.flush() }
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
                if let controller = editorController, controller.isReady { try await controller.flush() }
                checkpoint()
                super.canClose(withDelegate: delegate, shouldClose: shouldCloseSelector, contextInfo: contextInfo)
            } catch {
                presentError(error)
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
                controller.notice("This file changed outside Coflat. Save to resolve the conflict, or Revert to load the disk version.")
                return
            }
            try read(from: data, ofType: fileType ?? "net.daringfireball.markdown")
            fileModificationDate = (try? FileManager.default.attributesOfItem(atPath: fileURL.path)[.modificationDate]) as? Date
            updateChangeCount(.changeCleared)
            controller.reloadSource()
            watchFile()
        } catch {
            controller.releaseInput()
            if !Task.isCancelled { controller.notice("The file could not be refreshed: \(error.localizedDescription)") }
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
            editorController?.notice("Autosave paused: this file changed outside Coflat. Save to resolve the conflict.")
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

struct RecoveryRecord: Codable, Sendable {
    let id: String
    let file: String?
    let workspace: String?
    let source: Data
    let baseline: Data
    let position: Int
    var fileType: String? = nil
}

actor RecoveryVault {
    static let shared = RecoveryVault()
    static var directory: URL {
        #if DEBUG
        if let path = ProcessInfo.processInfo.environment["COFLAT_TEST_RECOVERY_DIR"] { return URL(fileURLWithPath: path) }
        #endif
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Coflat/Recovery", isDirectory: true)
    }
    private var removed: Set<String> = []

    func write(_ record: RecoveryRecord) throws {
        guard !removed.contains(record.id) else { return }
        guard UUID(uuidString: record.id) != nil else { throw DocumentError.invalidChange }
        try FileManager.default.createDirectory(at: Self.directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(record).write(to: Self.directory.appendingPathComponent(record.id + ".json"), options: .atomic)
    }

    func remove(_ id: String) {
        guard UUID(uuidString: id) != nil else { return }
        removed.insert(id)
        let file = Self.directory.appendingPathComponent(id + ".json")
        if FileManager.default.fileExists(atPath: file.path) {
            do { try FileManager.default.removeItem(at: file) }
            catch { NSLog("Coflat recovery cleanup failed: %@", error.localizedDescription) }
        }
    }

    static func records() -> (records: [RecoveryRecord], errors: [Error]) {
        guard FileManager.default.fileExists(atPath: directory.path) else { return ([], []) }
        var records: [RecoveryRecord] = []
        var errors: [Error] = []
        do {
            for file in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) where file.pathExtension == "json" {
                do {
                    let record = try JSONDecoder().decode(RecoveryRecord.self, from: Data(contentsOf: file))
                    guard UUID(uuidString: record.id) != nil, file.deletingPathExtension().lastPathComponent == record.id else { throw DocumentError.invalidChange }
                    records.append(record)
                } catch { errors.append(error) }
            }
        } catch { errors.append(error) }
        return (records, errors)
    }
}
