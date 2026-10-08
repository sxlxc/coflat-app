import AppKit

struct DocumentHeading: Decodable, Equatable {
    let from: Int
    let level: Int
    let number: String
    let title: String
    var label: String { number.isEmpty ? title : "\(number)  \(title)" }
}

private final class OutlineTable: NSTableView {
    var finish: (() -> Void)?
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 36 || event.keyCode == 76 { finish?() }
        else { super.keyDown(with: event) }
    }
}

/// The sidebar and toolbar share the same CST-derived headings and selection.
@MainActor
final class DocumentOutline: NSViewController, NSTableViewDataSource, NSTableViewDelegate {
    private weak var owner: EditorWindowController?
    private let table = OutlineTable()
    private let message = NSTextField(wrappingLabelWithString: "No sections in this document.")
    let selector = NSPopUpButton(frame: .zero, pullsDown: false)
    private(set) var headings: [DocumentHeading] = []
    private var revision = -1
    private var selecting = false
    private var available = false
    private var selectorSourceTitle = ""

    init(owner: EditorWindowController) {
        self.owner = owner
        super.init(nibName: nil, bundle: nil)
        selector.target = self
        selector.action = #selector(selectSection)
        selector.autoenablesItems = false
        selector.font = .systemFont(ofSize: 12)
        selector.usesItemFromMenu = false
        (selector.cell as? NSPopUpButtonCell)?.menuItem = NSMenuItem(title: "Sections", action: nil, keyEquivalent: "")
        selector.lineBreakMode = .byTruncatingTail
        selector.setAccessibilityLabel("Current section")
        selector.addItem(withTitle: "Sections")
        selector.isEnabled = false
        selector.translatesAutoresizingMaskIntoConstraints = false
        // Toolbar sizing uses fitting-size measurements; allow the popup's
        // intrinsic title width to compress below that measurement priority.
        selector.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        NSLayoutConstraint.activate([
            selector.widthAnchor.constraint(greaterThanOrEqualToConstant: 80),
            selector.widthAnchor.constraint(lessThanOrEqualToConstant: 220),
        ])
    }

    required init?(coder: NSCoder) { fatalError("Programmatic document outline") }

    override func loadView() {
        view = NSView()
        let heading = NSTextField(labelWithString: "TABLE OF CONTENTS")
        heading.font = .systemFont(ofSize: 11, weight: .semibold)
        heading.textColor = .secondaryLabelColor
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        table.headerView = nil
        table.backgroundColor = .clear
        table.style = .sourceList
        table.rowHeight = 28
        table.setAccessibilityLabel("Table of contents")
        table.addTableColumn(NSTableColumn(identifier: .init("section")))
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.action = #selector(clickSection)
        table.finish = { [weak self] in self?.owner?.focusEditor() }
        scroll.documentView = table
        message.font = .systemFont(ofSize: 12)
        message.textColor = .secondaryLabelColor
        for child in [heading, scroll, message] {
            child.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(child)
        }
        NSLayoutConstraint.activate([
            heading.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 15),
            heading.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 18),
            heading.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -12),
            scroll.topAnchor.constraint(equalTo: heading.bottomAnchor, constant: 8),
            scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            message.topAnchor.constraint(equalTo: heading.bottomAnchor, constant: 16),
            message.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 18),
            message.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -12),
        ])
    }

    func setAvailable(_ value: Bool) {
        // A new editor session must publish fresh destinations before old rows
        // become actionable, even when both sessions start at revision zero.
        if !value { revision = -1 }
        available = value && revision >= 0
        selector.isEnabled = available && !headings.isEmpty
        table.isEnabled = available
        table.isHidden = !available
        message.stringValue = value
            ? (available ? "No sections in this document." : "Loading sections…")
            : "Sections are available in Coflat mode."
        message.isHidden = available && !headings.isEmpty
        if !available {
            selecting = true
            table.deselectAll(nil)
            selecting = false
            selector.selectItem(at: 0)
            updateSelectorTitle()
            selector.toolTip = nil
        }
    }

    func update(headings: [DocumentHeading]?, position: Int, revision: Int) {
        self.revision = revision
        selecting = true
        defer { selecting = false }
        if let headings, headings != self.headings {
            self.headings = headings
            table.reloadData()
            selector.removeAllItems()
            selector.addItem(withTitle: "Sections")
            selector.item(at: 0)?.isEnabled = false
            for heading in headings {
                // addItem(withTitle:) coalesces duplicates; distinct sections may share a title.
                let item = NSMenuItem(title: heading.label, action: nil, keyEquivalent: "")
                item.indentationLevel = heading.level - 1
                selector.menu?.addItem(item)
            }
        }
        var low = 0, high = self.headings.count
        while low < high {
            let middle = (low + high) / 2
            if self.headings[middle].from <= position { low = middle + 1 }
            else { high = middle }
        }
        let index = low - 1
        selector.selectItem(at: index + 1)
        updateSelectorTitle()
        if table.selectedRow != index {
            if index >= 0 {
                table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
                table.scrollRowToVisible(index)
            } else { table.deselectAll(nil) }
        }
        setAvailable(true)
    }

    @objc private func selectSection(_ sender: NSPopUpButton) {
        updateSelectorTitle()
        jump(sender.indexOfSelectedItem - 1, focus: true)
    }

    private func updateSelectorTitle() {
        let index = selector.indexOfSelectedItem - 1
        let title: String
        if headings.indices.contains(index) {
            let heading = headings[index]
            title = heading.number.isEmpty ? heading.title : "\(heading.number) \(heading.title)"
            selector.toolTip = heading.label
        } else {
            title = "Sections"
            selector.toolTip = "Jump to a section"
        }
        guard title != selectorSourceTitle else { return }
        selectorSourceTitle = title

        // Keep the caption within the requested length and visual width, leaving
        // room for the popup arrow. The menu and tooltip retain the full title.
        let attributes: [NSAttributedString.Key: Any] = [.font: selector.font ?? .systemFont(ofSize: 12)]
        let maxWidth = ("6.1 The first division: contract..." as NSString).size(withAttributes: attributes).width
        let prefix = title.prefix(36)
        if prefix.count <= 35 && (title as NSString).size(withAttributes: attributes).width <= maxWidth {
            selector.title = title
            return
        }
        var shortened = String(prefix.prefix(32))
        while !shortened.isEmpty && ((shortened + "...") as NSString).size(withAttributes: attributes).width > maxWidth {
            shortened.removeLast()
        }
        selector.title = shortened + "..."
    }

    @objc private func clickSection(_ sender: NSTableView) {
        jump(sender.selectedRow, focus: false)
    }

    private func jump(_ index: Int, focus: Bool) {
        guard available, headings.indices.contains(index) else { return }
        owner?.jumpToSection(headings[index].from, revision: revision, focus: focus)
    }

    func numberOfRows(in tableView: NSTableView) -> Int { headings.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let identifier = NSUserInterfaceItemIdentifier("section")
        let cell = tableView.makeView(withIdentifier: identifier, owner: self) as? NSTableCellView ?? NSTableCellView()
        if cell.textField == nil {
            cell.identifier = identifier
            let label = NSTextField(labelWithString: "")
            label.font = .systemFont(ofSize: 13)
            label.lineBreakMode = .byTruncatingTail
            label.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(label)
            cell.textField = label
            NSLayoutConstraint.activate([
                label.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 8),
                label.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -8),
                label.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            ])
        }
        let heading = headings[row]
        cell.textField?.stringValue = (heading.level == 2 ? "    " : "") + heading.label
        cell.toolTip = heading.label
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        // Mouse activation also fires for an already selected row. Keyboard and
        // accessibility selection changes arrive through the delegate instead.
        if !selecting && NSApp.currentEvent?.type != .leftMouseDown { jump(table.selectedRow, focus: false) }
    }
}
