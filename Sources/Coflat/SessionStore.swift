import Foundation

struct SessionEntry: Codable {
    let file: String
    let workspace: String?
    let position: Int
}

struct WindowSession: Codable {
    let documents: [SessionEntry]
    let workspace: String?
    let selectedFile: String?
    let frame: String
    let sidebarVisible: Bool
    let expandedFolders: [String]
    var sidebarMode: String? = nil
}

enum SessionStore {
    static func save(_ windows: [WindowSession]) {
        guard let data = try? JSONEncoder().encode(windows) else { return }
        UserDefaults.standard.set(data, forKey: "workspaceWindows.v1")
    }

    static func load() -> [WindowSession]? {
        guard let data = UserDefaults.standard.data(forKey: "workspaceWindows.v1") else { return nil }
        return try? JSONDecoder().decode([WindowSession].self, from: data)
    }

    static func legacyDocuments() -> [SessionEntry] {
        guard let data = UserDefaults.standard.data(forKey: "openDocuments") else { return [] }
        return (try? JSONDecoder().decode([SessionEntry].self, from: data)) ?? []
    }
}
