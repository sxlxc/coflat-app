import AppKit

@MainActor
private final class FolderExpansionState {
    private static let workspaces = NSMapTable<NSString, FolderExpansionState>.strongToWeakObjects()
    var paths: Set<String> = []
    let sidebars = NSHashTable<FolderSidebar>.weakObjects()

    static func forFolder(_ url: URL?) -> FolderExpansionState {
        guard let url else { return FolderExpansionState() }
        let key = url.path as NSString
        if let state = workspaces.object(forKey: key) { return state }
        let state = FolderExpansionState()
        workspaces.setObject(state, forKey: key)
        return state
    }

    func update(_ paths: Set<String>, from source: FolderSidebar? = nil) {
        guard self.paths != paths else { return }
        self.paths = paths
        // Outline notifications arrive while AppKit is still changing rows.
        // Only reconcile the other views; the source already has this change.
        for sidebar in sidebars.allObjects where sidebar !== source { sidebar.restoreExpandedRows() }
    }
}

private final class FileNode: NSObject {
    let url: URL
    let directory: Bool
    var children: [FileNode]?
    var loading: Task<Void, Never>?
    init(_ url: URL, directory: Bool) { self.url = url.standardizedFileURL; self.directory = directory }
}

@MainActor
final class FolderSidebar: NSViewController, NSOutlineViewDataSource, NSOutlineViewDelegate {
    private let outline = NSOutlineView()
    private let heading = NSTextField(labelWithString: "FOLDER")
    private var root: FileNode?
    private var watchers: [String: DispatchSourceFileSystemObject] = [:]
    private var refreshWork: DispatchWorkItem?
    private var changedDirectories: Set<String> = []
    private var expansionState = FolderExpansionState()
    private var expandedPaths: Set<String> { expansionState.paths }
    private var restoringExpansion = false
    private var revealingSelection = false
    private var selectedURL: URL?
    private var generation = UUID()
    var openFile: ((URL) -> Void)?
    var expandedFolders: [String] { Array(expandedPaths).sorted() }
    func restoreExpandedFolders(_ paths: [String]) {
        expansionState.update(Set(paths))
        restoreExpandedRows()
    }
    private var selecting = false

    override func loadView() {
        let container = NSView()
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        outline.headerView = nil
        outline.backgroundColor = .clear
        outline.rowHeight = 27
        outline.indentationPerLevel = 14
        outline.style = .sourceList
        outline.dataSource = self
        outline.delegate = self
        let column = NSTableColumn(identifier: .init("name"))
        outline.addTableColumn(column)
        outline.outlineTableColumn = column
        scroll.documentView = outline
        heading.font = .systemFont(ofSize: 11, weight: .semibold)
        heading.textColor = .secondaryLabelColor
        heading.lineBreakMode = .byTruncatingMiddle
        heading.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        for child in [heading, scroll] { child.translatesAutoresizingMaskIntoConstraints = false; container.addSubview(child) }
        NSLayoutConstraint.activate([
            heading.topAnchor.constraint(equalTo: container.safeAreaLayoutGuide.topAnchor, constant: 15),
            heading.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 18),
            heading.trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor, constant: -12),
            scroll.topAnchor.constraint(equalTo: heading.bottomAnchor, constant: 8),
            scroll.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: container.bottomAnchor)
        ])
        view = container
    }

    func setFolder(_ url: URL?) {
        loadViewIfNeeded()
        let folder = url?.standardizedFileURL.resolvingSymlinksInPath()
        let state = FolderExpansionState.forFolder(folder)
        dispose()
        expansionState = state
        expansionState.sidebars.add(self)
        selectedURL = nil
        revealingSelection = false
        root = folder.map { FileNode($0, directory: true) }
        heading.stringValue = url?.lastPathComponent.uppercased() ?? "OPEN A FOLDER"
        heading.toolTip = url?.path
        outline.reloadData()
    }

    private func children(_ node: FileNode, reload: Bool = false) -> [FileNode] {
        if !reload, let cached = node.children { return cached }
        guard node.loading == nil else { return [] }
        let generation = generation
        let url = node.url
        watch(url)
        node.loading = Task { @MainActor [weak self, weak node] in
            do {
                let entries = try await Task.detached(priority: .utility) {
                    let urls = try FileManager.default.contentsOfDirectory(at: url,
                        includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: [.skipsHiddenFiles])
                    return urls.map { url -> (URL, Bool) in
                        let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                        return (url, values?.isDirectory == true && values?.isSymbolicLink != true)
                    }.sorted {
                        if $0.1 != $1.1 { return $0.1 }
                        return $0.0.lastPathComponent.localizedStandardCompare($1.0.lastPathComponent) == .orderedAscending
                    }
                }.value
                guard !Task.isCancelled, let self, let node, self.generation == generation else { return }
                node.loading = nil
                let previous = Dictionary(uniqueKeysWithValues: (node.children ?? []).map { ($0.url.path, $0) })
                node.children = entries.map { url, directory in
                    if let existing = previous[url.standardizedFileURL.path], existing.directory == directory { return existing }
                    return FileNode(url, directory: directory)
                }
                let retained = Set(entries.map { $0.0.standardizedFileURL.path })
                for old in previous.values where !retained.contains(old.url.path) {
                    cancelLoads(old)
                    removeWatchers(under: old.url)
                }
                let wasSelecting = selecting
                selecting = true
                outline.reloadItem(node === root ? nil : node, reloadChildren: true)
                restoreExpandedRows()
                if let selectedURL { select(selectedURL) }
                selecting = wasSelecting
            } catch {
                guard !Task.isCancelled, let self, let node, self.generation == generation else { return }
                node.loading = nil
                node.children = []
                heading.toolTip = "Could not read \(url.path): \(error.localizedDescription)"
            }
        }
        return []
    }

    private func watch(_ url: URL) {
        guard watchers[url.path] == nil else { return }
        let descriptor = Darwin.open(url.path, O_EVTONLY)
        guard descriptor >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor,
            eventMask: [.write, .delete, .rename], queue: .main)
        source.setEventHandler { [weak self] in
            guard let self else { return }
            self.changedDirectories.insert(url.path)
            self.refreshWork?.cancel()
            let work = DispatchWorkItem { [weak self] in self?.refresh() }
            self.refreshWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: work)
        }
        source.setCancelHandler { Darwin.close(descriptor) }
        watchers[url.path] = source
        source.resume()
    }

    private func refresh() {
        guard let root else { return }
        let changed = changedDirectories
        changedDirectories.removeAll()
        func invalidate(_ node: FileNode) {
            if changed.contains(node.url.path) {
                node.loading?.cancel()
                node.loading = nil
                _ = children(node, reload: true)
                node.children?.forEach(invalidate)
            } else {
                node.children?.forEach(invalidate)
            }
        }
        invalidate(root)
    }

    fileprivate func restoreExpandedRows() {
        guard !restoringExpansion else { return }
        restoringExpansion = true
        let wasSelecting = selecting
        selecting = true
        defer { restoringExpansion = false; selecting = wasSelecting }
        var index = 0
        while index < outline.numberOfRows {
            if let node = outline.item(atRow: index) as? FileNode, node.directory {
                if expandedPaths.contains(node.url.path) {
                    outline.expandItem(node)
                } else if outline.isItemExpanded(node) {
                    revealingSelection = false
                    outline.collapseItem(node)
                }
            }
            index += 1
        }
    }

    private func cancelLoads(_ node: FileNode) {
        node.loading?.cancel()
        node.loading = nil
        node.children?.forEach(cancelLoads)
    }

    func select(_ url: URL) {
        let url = url.standardizedFileURL.resolvingSymlinksInPath()
        if selectedURL != url { revealingSelection = true }
        selectedURL = url
        if let selected = outline.item(atRow: outline.selectedRow) as? FileNode, selected.url == url { return }
        let wasSelecting = selecting
        selecting = true
        defer { selecting = wasSelecting }
        if revealingSelection, let root {
            var parent = root
            while let ancestor = children(parent).first(where: { $0.directory && url.path.hasPrefix($0.url.path + "/") }) {
                outline.expandItem(ancestor)
                parent = ancestor
            }
        }
        for row in 0..<outline.numberOfRows {
            if let node = outline.item(atRow: row) as? FileNode, node.url == url {
                outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
                if revealingSelection { outline.scrollRowToVisible(row) }
                revealingSelection = false
                return
            }
        }
        outline.deselectAll(nil)
    }

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        guard let node = (item as? FileNode) ?? root else { return 0 }
        return children(node).count
    }
    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        children((item as? FileNode) ?? root!)[index]
    }
    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool { (item as? FileNode)?.directory ?? false }
    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let node = item as? FileNode else { return nil }
        let identifier = NSUserInterfaceItemIdentifier("FileCell")
        if let cell = outlineView.makeView(withIdentifier: identifier, owner: self) as? NSTableCellView {
            configure(cell, for: node)
            return cell
        }
        let cell = NSTableCellView()
        cell.identifier = identifier
        let icon = NSImageView(image: NSImage(systemSymbolName: node.directory ? "folder" : "doc.text", accessibilityDescription: nil)!)
        icon.contentTintColor = node.directory ? .controlAccentColor : .secondaryLabelColor
        let label = NSTextField(labelWithString: node.url.lastPathComponent)
        label.font = .systemFont(ofSize: 13)
        label.lineBreakMode = .byTruncatingMiddle
        for child in [icon, label] { child.translatesAutoresizingMaskIntoConstraints = false; cell.addSubview(child) }
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2), icon.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 16), icon.heightAnchor.constraint(equalToConstant: 16),
            label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 7), label.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            label.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4)
        ])
        cell.textField = label
        cell.imageView = icon
        configure(cell, for: node)
        return cell
    }

    private func configure(_ cell: NSTableCellView, for node: FileNode) {
        cell.textField?.stringValue = node.url.lastPathComponent
        cell.imageView?.image = NSImage(systemSymbolName: node.directory ? "folder" : "doc.text", accessibilityDescription: nil)
        cell.imageView?.contentTintColor = node.directory ? .controlAccentColor : .secondaryLabelColor
        cell.toolTip = node.url.path
    }

    func outlineViewSelectionDidChange(_ notification: Notification) {
        guard !selecting, let node = outline.item(atRow: outline.selectedRow) as? FileNode, !node.directory else { return }
        selectedURL = node.url
        openFile?(node.url)
    }
    func outlineViewItemDidExpand(_ notification: Notification) {
        guard !restoringExpansion else { return }
        guard let node = notification.userInfo?["NSObject"] as? FileNode else { return }
        expansionState.update(expandedPaths.union([node.url.path]), from: self)
    }
    func outlineViewItemDidCollapse(_ notification: Notification) {
        guard let node = notification.userInfo?["NSObject"] as? FileNode else { return }
        guard !selecting else { return }
        revealingSelection = false
        expansionState.update(expandedPaths.filter { $0 != node.url.path && !$0.hasPrefix(node.url.path + "/") }, from: self)
        cancelLoads(node)
        node.children = nil
        removeWatchers(under: node.url)
    }

    private func removeWatchers(under url: URL) {
        for path in Array(watchers.keys) where path == url.path || path.hasPrefix(url.path + "/") {
            watchers.removeValue(forKey: path)?.cancel()
        }
    }

    func dispose() {
        expansionState.sidebars.remove(self)
        generation = UUID()
        if let root { cancelLoads(root) }
        changedDirectories.removeAll()
        refreshWork?.cancel(); refreshWork = nil
        watchers.values.forEach { $0.cancel() }; watchers.removeAll()
    }
}
