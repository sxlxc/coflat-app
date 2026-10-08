import AppKit
import Testing
@testable import Coflat

@MainActor
@Suite(.serialized)
struct FolderSidebarTests {
    init() { _ = NSApplication.shared }

    private func outline(in view: NSView) -> NSOutlineView? {
        (view as? NSOutlineView) ?? view.subviews.compactMap { outline(in: $0) }.first
    }

    private func eventually(_ condition: () -> Bool) async throws {
        for _ in 0..<200 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(condition())
    }

    @Test func workspaceExpansionSurvivesOpeningAndSwitchingFiles() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("sidebar-" + UUID().uuidString).resolvingSymlinksInPath()
        let nested = folder.appendingPathComponent("nested/child")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        let file = nested.appendingPathComponent("first.md")
        let secondFile = folder.appendingPathComponent("second.md")
        try Data().write(to: file)
        try Data().write(to: secondFile)
        defer { try? FileManager.default.removeItem(at: folder) }

        let first = FolderSidebar()
        let second = FolderSidebar()
        let unrelated = FolderSidebar()
        defer { first.dispose(); second.dispose(); unrelated.dispose() }
        first.setFolder(folder)
        first.select(file)
        let firstOutline = try #require(outline(in: first.view))
        try await eventually { firstOutline.selectedRow >= 0 }
        let expanded = first.expandedFolders
        #expect(expanded.count == 2)

        second.setFolder(folder.appendingPathComponent("."))
        second.select(secondFile)
        let secondOutline = try #require(outline(in: second.view))
        try await eventually { secondOutline.numberOfRows == 4 }
        #expect(second.expandedFolders == expanded)
        unrelated.setFolder(nested)
        #expect(unrelated.expandedFolders.isEmpty)

        let branch = try #require(secondOutline.item(atRow: 0))
        secondOutline.collapseItem(branch)
        #expect(first.expandedFolders.isEmpty)
        #expect(firstOutline.numberOfRows == 2)
        // Activating the old file must not reopen a folder collapsed in another tab.
        first.select(file)
        #expect(first.expandedFolders.isEmpty)
        #expect(firstOutline.numberOfRows == 2)

        secondOutline.expandItem(branch)
        try await eventually { firstOutline.numberOfRows == 3 && secondOutline.numberOfRows == 3 }
        #expect(first.expandedFolders == second.expandedFolders)
        // Session restoration replaces the shared state, including nested expansions.
        second.restoreExpandedFolders(expanded)
        try await eventually { firstOutline.numberOfRows == 4 && secondOutline.numberOfRows == 4 }
        first.dispose()
        #expect(second.expandedFolders == expanded)
        second.setFolder(nested)
        #expect(second.expandedFolders.isEmpty)
    }
}
