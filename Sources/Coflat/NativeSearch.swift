import AppKit
import DocumentCore

struct SearchSnapshot: Decodable {
    let generation: Int
    let version: Int
    let total: Int
    let activeIndex: Int
    let pending: Bool
}

private struct SearchResult: Decodable {
    let index: Int
    let from: Int
    let to: Int
    let line: Int
    let snippet: String
    let highlightFrom: Int
    let highlightTo: Int
}

private struct SearchPage: Decodable {
    let state: SearchSnapshot
    let rows: [SearchResult]
}

private final class SearchTable: NSTableView {
    var finish: (() -> Void)?
    var cancel: (() -> Void)?
    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 36, 76: finish?()
        case 53: cancel?()
        default: super.keyDown(with: event)
        }
    }
}

private final class SearchResultCell: NSTableCellView {
    // Do not register this as NSTableCellView.textField: source-list styling
    // replaces that field's attributed fonts and hides the match emphasis.
    let label = NSTextField(wrappingLabelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        label.maximumNumberOfLines = 3
        label.lineBreakMode = .byWordWrapping
        label.cell?.truncatesLastVisibleLine = true
        label.allowsEditingTextAttributes = true
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            label.topAnchor.constraint(equalTo: topAnchor, constant: 5),
            label.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor, constant: -5),
        ])
    }

    required init?(coder: NSCoder) { fatalError("Programmatic search cell") }
}

/// Native chrome owns the query; matches come from the active editing surface.
@MainActor
final class NativeSearch: NSViewController, NSSearchFieldDelegate, NSTableViewDataSource, NSTableViewDelegate {
    private weak var owner: EditorWindowController?
    let toolbarItem = NSSearchToolbarItem(itemIdentifier: .init("search"))
    private let table = SearchTable()
    private let heading = NSTextField(labelWithString: "Search")
    private let message = NSTextField(wrappingLabelWithString: "")
    private var rows: [Int: SearchResult] = [:]
    private var pages: [Int: Task<Void, Never>] = [:]
    private var queryTask: Task<Void, Never>?
    private var selecting = false
    private(set) var query = ""
    private(set) var generation = 0
    private(set) var snapshot: SearchSnapshot?
    private var caseSensitive = false
    private var wholeWord = false
    private var available = true
    private var sourceSearch: SourceSearch?
    var isSearching: Bool { !query.isEmpty }
    var field: NSSearchField { toolbarItem.searchField }
    var fieldEditor: NSTextView? {
        guard let editor = field.currentEditor() as? NSTextView,
              owner?.window?.firstResponder === editor else { return nil }
        return editor
    }

    init(owner: EditorWindowController) {
        self.owner = owner
        super.init(nibName: nil, bundle: nil)
        let field = NSSearchField()
        field.placeholderString = "Search"
        field.setAccessibilityLabel("Search document")
        field.sendsSearchStringImmediately = true
        field.sendsWholeSearchString = false
        field.delegate = self
        field.target = self
        field.action = #selector(searchChanged)
        field.isEnabled = owner.markdown != nil
        let menu = NSMenu(title: "Search Options")
        menu.autoenablesItems = false
        for (title, tag) in [("Match Case", 1), ("Whole Words", 2)] {
            let item = NSMenuItem(title: title, action: #selector(toggleOption), keyEquivalent: "")
            item.target = self
            item.tag = tag
            menu.addItem(item)
        }
        field.searchMenuTemplate = menu
        toolbarItem.searchField = field
        toolbarItem.label = "Search"
        toolbarItem.toolTip = "Search this document"
        toolbarItem.preferredWidthForSearchField = 220
        toolbarItem.visibilityPriority = .high
        toolbarItem.resignsFirstResponderWithCancel = false
        toolbarItem.isEnabled = owner.markdown != nil
    }

    required init?(coder: NSCoder) { fatalError("Programmatic search") }

    override func loadView() {
        let container = NSView()
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        table.headerView = nil
        table.backgroundColor = .clear
        table.style = .sourceList
        table.rowHeight = 70
        table.intercellSpacing = NSSize(width: 0, height: 4)
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.addTableColumn(NSTableColumn(identifier: .init("match")))
        table.dataSource = self
        table.delegate = self
        table.setAccessibilityLabel("Search results")
        table.finish = { [weak self] in self?.owner?.focusEditor() }
        table.cancel = { [weak self] in self?.clear(focusEditor: true) }
        scroll.documentView = table
        heading.font = .systemFont(ofSize: 11, weight: .semibold)
        heading.textColor = .secondaryLabelColor
        message.font = .systemFont(ofSize: 13)
        message.textColor = .secondaryLabelColor
        message.alignment = .center
        for child in [heading, scroll, message] {
            child.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(child)
        }
        NSLayoutConstraint.activate([
            heading.topAnchor.constraint(equalTo: container.safeAreaLayoutGuide.topAnchor, constant: 15),
            heading.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 18),
            heading.trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor, constant: -12),
            scroll.topAnchor.constraint(equalTo: heading.bottomAnchor, constant: 8),
            scroll.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            message.topAnchor.constraint(equalTo: heading.bottomAnchor, constant: 30),
            message.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 18),
            message.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -18),
        ])
        view = container
    }

    func begin() {
        guard owner?.markdown != nil else { return }
        toolbarItem.beginSearchInteraction()
        field.selectText(nil)
    }

    @objc private func searchChanged(_ sender: Any?) { setQuery(field.stringValue) }
    func controlTextDidChange(_ notification: Notification) { setQuery(field.stringValue) }

    func setQuery(_ value: String) {
        guard value != query else { return }
        let wasSearching = isSearching
        query = value
        if field.stringValue != value { field.stringValue = value }
        if wasSearching != isSearching { owner?.showSearchResults(isSearching) }
        sendQuery()
    }

    @objc private func toggleOption(_ sender: NSMenuItem) {
        if sender.tag == 1 { caseSensitive.toggle() } else { wholeWord.toggle() }
        // AppKit copies the search menu template when showing its menu.
        sender.state = (sender.tag == 1 ? caseSensitive : wholeWord) ? .on : .off
        for item in field.searchMenuTemplate?.items ?? [] {
            item.state = (item.tag == 1 ? caseSensitive : wholeWord) ? .on : .off
        }
        sendQuery()
    }

    func clear(focusEditor: Bool) {
        setQuery("")
        if focusEditor { owner?.focusEditor() }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            clear(focusEditor: true)
            return true
        }
        if commandSelector == #selector(NSResponder.insertNewline(_:)) || commandSelector == #selector(NSResponder.insertLineBreak(_:)) {
            navigate(NSApp.currentEvent?.modifierFlags.contains(.shift) == true ? -1 : 1)
            return true
        }
        if commandSelector == #selector(NSResponder.moveDown(_:)), let snapshot, snapshot.total > 0 {
            owner?.window?.makeFirstResponder(table)
            table.selectRowIndexes(IndexSet(integer: max(0, snapshot.activeIndex)), byExtendingSelection: false)
            return true
        }
        return false
    }

    private func resetResults() {
        pages.values.forEach { $0.cancel() }
        pages.removeAll()
        rows.removeAll()
        snapshot = nil
        selecting = true
        table.reloadData()
        selecting = false
    }

    func editorUnavailable() {
        queryTask?.cancel()
        resetResults()
        available = false
        renderStatus()
    }

    func editorReady() { sendQuery(selectMatch: false) }
    func sourceChanged() {
        if isSearching, owner?.isCodeMode == true { sendQuery(selectMatch: false) }
    }

    func selectionChanged() {
        guard let owner, owner.isCodeMode, let sourceSearch, let snapshot, !snapshot.pending,
              let selection = owner.codeEditor?.selection else { return }
        let index = sourceSearch.lowerBound(at: selection.location)
        let active = index < sourceSearch.ranges.count && sourceSearch.ranges[index] == selection ? index : -1
        guard active != snapshot.activeIndex else { return }
        receive(SearchSnapshot(generation: generation, version: snapshot.version, total: snapshot.total,
                               activeIndex: active, pending: false))
        owner.codeEditor?.selectSearchMatch(active >= 0 ? sourceSearch.ranges[active] : nil)
    }

    private func sendQuery(selectMatch: Bool = true) {
        generation += 1
        queryTask?.cancel()
        resetResults()
        available = owner?.isReady == true
        renderStatus()
        guard let owner, owner.isReady else { return }
        let generation = generation
        let session = owner.markdown?.mirror.session
        if owner.isCodeMode {
            sourceSearch = nil
            owner.codeEditor?.setSearchMatches([])
            let source = owner.markdown?.mirror.buffer.text ?? ""
            let query = query, caseSensitive = caseSensitive, wholeWord = wholeWord
            queryTask = Task { @MainActor [weak self, weak owner] in
                do { try await Task.sleep(for: .milliseconds(60)) } catch { return }
                let worker = Task.detached(priority: .userInitiated) {
                    try SourceSearch(source: source, query: query, caseSensitive: caseSensitive, wholeWord: wholeWord)
                }
                let result: SourceSearch
                do {
                    result = try await withTaskCancellationHandler {
                        try await worker.value
                    } onCancel: { worker.cancel() }
                } catch { return }
                guard let self, let owner, !Task.isCancelled, self.generation == generation,
                      owner.isCodeMode, owner.markdown?.mirror.session == session else { return }
                self.sourceSearch = result
                let selection = owner.codeEditor?.selection ?? NSRange(location: 0, length: 0)
                let next = result.lowerBound(at: selection.location)
                let active: Int
                if selectMatch { active = result.ranges.isEmpty ? -1 : (next < result.ranges.count ? next : 0) }
                else { active = next < result.ranges.count && result.ranges[next] == selection ? next : -1 }
                owner.codeEditor?.setSearchMatches(result.ranges)
                self.receive(SearchSnapshot(generation: generation, version: generation,
                                            total: result.ranges.count, activeIndex: active, pending: false))
                if selectMatch, active >= 0 { owner.codeEditor?.select(result.ranges[active]) }
                owner.codeEditor?.selectSearchMatch(active >= 0 ? result.ranges[active] : nil)
            }
            return
        }
        sourceSearch = nil
        let request: [String: Any] = ["generation": generation, "query": query,
                                     "caseSensitive": caseSensitive, "wholeWord": wholeWord,
                                     "selectMatch": selectMatch]
        queryTask = Task { @MainActor [weak self, weak owner] in
            guard let owner else { return }
            do {
                try await owner.call("window.coflat.setSearch(request)", arguments: ["request": request])
            } catch {
                guard let self, !Task.isCancelled, self.generation == generation,
                      owner.markdown?.mirror.session == session else { return }
                self.fail(error)
            }
        }
    }

    func receive(_ value: SearchSnapshot) {
        guard value.generation == generation, value.version >= (snapshot?.version ?? -1), available else { return }
        let changed = snapshot?.version != value.version || snapshot?.pending != value.pending
        if changed { resetResults() }
        snapshot = value
        selecting = true
        if changed { table.reloadData() }
        if value.activeIndex >= 0 && value.activeIndex < value.total {
            table.selectRowIndexes(IndexSet(integer: value.activeIndex), byExtendingSelection: false)
            table.scrollRowToVisible(value.activeIndex)
        } else { table.deselectAll(nil) }
        selecting = false
        renderStatus()
    }

    private func renderStatus() {
        loadViewIfNeeded()
        heading.stringValue = snapshot.map { "\($0.total) " + ($0.total == 1 ? "match" : "matches") } ?? "Search"
        if !available { message.stringValue = "Search unavailable" }
        else if snapshot == nil || snapshot?.pending == true { message.stringValue = isSearching ? "Searching…" : "" }
        else { message.stringValue = snapshot?.total == 0 && isSearching ? "No results" : "" }
        message.isHidden = message.stringValue.isEmpty
    }

    private func fail(_ error: Error) {
        resetResults()
        available = false
        renderStatus()
        message.toolTip = error.localizedDescription
    }

    func navigate(_ direction: Int) {
        guard isSearching else { begin(); return }
        guard let owner, owner.isReady, available else { return }
        if owner.isCodeMode {
            guard let sourceSearch, let snapshot, !sourceSearch.ranges.isEmpty else { return }
            let caret = owner.codeEditor?.selection.location ?? 0
            let index: Int
            if snapshot.activeIndex >= 0 {
                index = (snapshot.activeIndex + direction + sourceSearch.ranges.count) % sourceSearch.ranges.count
            } else if direction > 0 {
                let next = sourceSearch.lowerBound(at: caret)
                index = next < sourceSearch.ranges.count ? next : 0
            } else {
                let next = sourceSearch.lowerBound(at: caret)
                index = next > 0 ? next - 1 : sourceSearch.ranges.count - 1
            }
            activate(index, snapshot: snapshot)
            return
        }
        let generation = generation
        let session = owner.markdown?.mirror.session
        Task { @MainActor [weak self, weak owner] in
            guard let owner else { return }
            do {
                try await owner.call("return window.coflat.navigateSearch(direction, generation)",
                                     arguments: ["direction": direction, "generation": generation])
            } catch {
                guard let self, self.generation == generation, owner.markdown?.mirror.session == session else { return }
                self.fail(error)
            }
        }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { snapshot?.total ?? 0 }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let identifier = NSUserInterfaceItemIdentifier("searchResult")
        let cell = tableView.makeView(withIdentifier: identifier, owner: nil) as? SearchResultCell ?? SearchResultCell(frame: .zero)
        cell.identifier = identifier
        if let result = rows[row] {
            let title = "Line \(result.line)\n"
            let value = NSMutableAttributedString(string: title + result.snippet,
                                                  attributes: [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.labelColor])
            value.addAttributes([.foregroundColor: NSColor.secondaryLabelColor, .font: NSFont.systemFont(ofSize: 11)],
                                range: NSRange(location: 0, length: title.utf16.count))
            let range = NSRange(location: title.utf16.count + result.highlightFrom,
                                length: result.highlightTo - result.highlightFrom)
            if range.location >= 0, range.length > 0, NSMaxRange(range) <= value.length {
                value.addAttributes([.font: NSFont.boldSystemFont(ofSize: 12),
                                     .backgroundColor: NSColor.systemYellow.withAlphaComponent(0.3)], range: range)
            }
            cell.label.attributedStringValue = value
            cell.setAccessibilityLabel("Match \(row + 1), line \(result.line): \(result.snippet)")
        } else {
            cell.label.stringValue = "Loading…"
            cell.setAccessibilityLabel("Loading match \(row + 1)")
            requestPage(row / 200 * 200)
        }
        return cell
    }

    private func requestPage(_ offset: Int) {
        guard pages[offset] == nil, let snapshot, !snapshot.pending, let owner, owner.isReady, available else { return }
        if owner.isCodeMode, let sourceSearch {
            let indexes = offset..<min(offset + 200, sourceSearch.ranges.count)
            for (index, row) in zip(indexes, sourceSearch.rows(in: indexes)) {
                rows[index] = SearchResult(index: index, from: row.range.location, to: NSMaxRange(row.range), line: row.line,
                                           snippet: row.snippet, highlightFrom: row.highlight.location, highlightTo: NSMaxRange(row.highlight))
            }
            // Avoid recursively asking the table for views while it is laying out a row.
            Task { @MainActor [weak self] in
                guard self?.snapshot?.version == snapshot.version, self?.generation == snapshot.generation else { return }
                self?.table.reloadData(forRowIndexes: IndexSet(integersIn: indexes), columnIndexes: IndexSet(integer: 0))
            }
            return
        }
        let session = owner.markdown?.mirror.session
        pages[offset] = Task { @MainActor [weak self, weak owner] in
            guard let owner else { return }
            do {
                let result = try await owner.call("return window.coflat.searchPage(generation, version, offset)",
                    arguments: ["generation": snapshot.generation, "version": snapshot.version, "offset": offset])
                guard let self, !Task.isCancelled, owner.markdown?.mirror.session == session,
                      self.snapshot?.version == snapshot.version, self.generation == snapshot.generation else { return }
                self.pages.removeValue(forKey: offset)
                guard let result, !(result is NSNull) else { return }
                let page = try JSONDecoder().decode(SearchPage.self, from: JSONSerialization.data(withJSONObject: result))
                guard page.state.version == snapshot.version, page.state.generation == snapshot.generation else { return }
                for row in page.rows { self.rows[row.index] = row }
                self.table.reloadData(forRowIndexes: IndexSet(page.rows.map(\.index)), columnIndexes: IndexSet(integer: 0))
            } catch {
                guard let self, !Task.isCancelled, self.generation == snapshot.generation,
                      self.snapshot?.version == snapshot.version, owner.markdown?.mirror.session == session else { return }
                self.fail(error)
            }
        }
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !selecting, let snapshot, table.selectedRow >= 0 else { return }
        activate(table.selectedRow, snapshot: snapshot)
    }

    func activate(_ index: Int, snapshot: SearchSnapshot) {
        guard let owner, owner.isReady, available, snapshot.generation == generation,
              snapshot.version == self.snapshot?.version else { return }
        if owner.isCodeMode, let sourceSearch, sourceSearch.ranges.indices.contains(index) {
            owner.codeEditor?.select(sourceSearch.ranges[index])
            selectionChanged()
            return
        }
        Task { @MainActor [weak self, weak owner] in
            guard let owner else { return }
            do {
                try await owner.call("return window.coflat.selectSearch(index, generation, version)",
                    arguments: ["index": index, "generation": snapshot.generation, "version": snapshot.version])
            } catch {
                guard let self, self.generation == snapshot.generation, self.snapshot?.version == snapshot.version else { return }
                self.fail(error)
            }
        }
    }

    func dispose() {
        queryTask?.cancel()
        resetResults()
        owner = nil
    }
}
