import Foundation

public enum ResourceAccess {
    public static func resolve(_ path: String, document: URL?, root: URL?) throws -> URL {
        guard let document, let root, !path.isEmpty,
              let reference = URL(string: path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? ""),
              reference.scheme == nil, !path.hasPrefix("/"), !path.contains(":")
        else { throw DocumentError.inaccessibleResource }
        let base = document.deletingLastPathComponent()
        let candidate = base.appendingPathComponent(path).standardizedFileURL
        guard candidate.path.hasPrefix(root.standardizedFileURL.path + "/") else { throw DocumentError.inaccessibleResource }
        guard FileManager.default.fileExists(atPath: candidate.path) else {
            throw CocoaError(.fileReadNoSuchFile, userInfo: [NSFilePathErrorKey: candidate.path])
        }
        let target = candidate.resolvingSymlinksInPath()
        let allowed = root.standardizedFileURL.resolvingSymlinksInPath()
        guard target.path.hasPrefix(allowed.path + "/") else { throw DocumentError.inaccessibleResource }
        return target
    }
}
