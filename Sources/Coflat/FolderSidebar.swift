import AppKit

private final class FileNode: NSObject {
    let url: URL
    let directory: Bool
    var children: [FileNode]?
    init(_ url: URL, directory: Bool) { self.url = url.standardizedFileURL; self.directory = directory }
}

@MainActor
final class FolderSidebar: NSViewController, NSOutlineViewDataSource, NSOutlineViewDelegate {
    private let outline = NSOutlineView()
    private let heading = NSTextField(labelWithString: "FOLDER")
    private var root: FileNode?
    private var watchers: [String: DispatchSourceFileSystemObject] = [:]
    private var refreshWork: DispatchWorkItem?
    var openFile: ((URL) -> Void)?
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
        dispose()
        root = url.map { FileNode($0.standardizedFileURL.resolvingSymlinksInPath(), directory: true) }
        heading.stringValue = url?.lastPathComponent.uppercased() ?? "OPEN A FOLDER"
        heading.toolTip = url?.path
        outline.reloadData()
    }

    private func children(_ node: FileNode) -> [FileNode] {
        if let cached = node.children { return cached }
        do {
            let urls = try FileManager.default.contentsOfDirectory(at: node.url,
                includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: [.skipsHiddenFiles])
            let nodes = urls.map { url -> FileNode in
                // A broken link or unreadable entry must not hide its siblings.
                let attributes = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                // Show links, but do not traverse them into cycles or outside the folder.
                let directory = attributes?.isDirectory == true && attributes?.isSymbolicLink != true
                return FileNode(url, directory: directory)
            }.sorted {
                if $0.directory != $1.directory { return $0.directory }
                return $0.url.lastPathComponent.localizedStandardCompare($1.url.lastPathComponent) == .orderedAscending
            }
            node.children = nodes
            watch(node.url)
            return nodes
        } catch {
            heading.toolTip = error.localizedDescription
            return []
        }
    }

    private func watch(_ url: URL) {
        guard watchers[url.path] == nil else { return }
        let descriptor = Darwin.open(url.path, O_EVTONLY)
        guard descriptor >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor,
            eventMask: [.write, .delete, .rename], queue: .main)
        source.setEventHandler { [weak self] in
            guard let self else { return }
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
        let expanded = (0..<outline.numberOfRows).compactMap { index -> String? in
            guard let node = outline.item(atRow: index) as? FileNode, outline.isItemExpanded(node) else { return nil }
            return node.url.path
        }
        let selected = (outline.item(atRow: outline.selectedRow) as? FileNode)?.url
        let retained = Set([root.url.path] + expanded)
        for path in Array(watchers.keys) where !retained.contains(path) { watchers.removeValue(forKey: path)?.cancel() }
        selecting = true
        root.children = nil
        outline.reloadData()
        var index = 0
        while index < outline.numberOfRows {
            if let node = outline.item(atRow: index) as? FileNode, expanded.contains(node.url.path) { outline.expandItem(node) }
            index += 1
        }
        if let selected { select(selected) }
        selecting = false
    }

    func select(_ url: URL) {
        let url = url.standardizedFileURL.resolvingSymlinksInPath()
        if let selected = outline.item(atRow: outline.selectedRow) as? FileNode, selected.url == url { return }
        let wasSelecting = selecting
        selecting = true
        defer { selecting = wasSelecting }
        if let root {
            var parent = root
            while let ancestor = children(parent).first(where: { $0.directory && url.path.hasPrefix($0.url.path + "/") }) {
                outline.expandItem(ancestor)
                parent = ancestor
            }
        }
        for row in 0..<outline.numberOfRows {
            if let node = outline.item(atRow: row) as? FileNode, node.url == url {
                outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
                outline.scrollRowToVisible(row)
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
        let cell = NSTableCellView()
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
        cell.toolTip = node.url.path
        return cell
    }
    func outlineViewSelectionDidChange(_ notification: Notification) {
        guard !selecting, let node = outline.item(atRow: outline.selectedRow) as? FileNode, !node.directory else { return }
        openFile?(node.url)
    }
    func outlineViewItemDidCollapse(_ notification: Notification) {
        guard let node = notification.userInfo?["NSObject"] as? FileNode else { return }
        node.children = nil
        for path in Array(watchers.keys) where path == node.url.path || path.hasPrefix(node.url.path + "/") {
            watchers.removeValue(forKey: path)?.cancel()
        }
    }
    func dispose() {
        refreshWork?.cancel(); refreshWork = nil
        watchers.values.forEach { $0.cancel() }; watchers.removeAll()
    }
}
