import Foundation
import DocumentCore

struct RecoverySnapshot: Sendable {
    let id: String
    let file: String?
    let workspace: String?
    let buffer: TextBuffer
    let baseline: Data
    let position: Int
    let fileType: String?

    func record() -> RecoveryRecord {
        RecoveryRecord(id: id, file: file, workspace: workspace, source: buffer.data(),
                       baseline: baseline, position: position, fileType: fileType)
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

    func write(_ snapshot: RecoverySnapshot) throws {
        guard !removed.contains(snapshot.id) else { return }
        try write(snapshot.record())
    }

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
