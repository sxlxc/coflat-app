import AppKit
import CodeEditSourceEditor
import CodeEditTextView
import CodeEditLanguages

/// Owns the native editing surface. All persistence stays in MarkdownDocument.
@MainActor
final class NativeCodeEditor: NSObject, @preconcurrency TextViewCoordinator, @preconcurrency TextViewDelegate {
    private(set) var controller: TextViewController!
    var changed: ((NSRange, String) -> Void)?
    var selectionChanged: (() -> Void)?
    private var loading = false
    private var inputDelegate: NormalizedCodeInput?
    private var undoObservers: [NSObjectProtocol] = []
    private var viewportObserver: NSObjectProtocol?
    private var searchMatches: [NSRange] = []
    private var activeSearchMatch: NSRange?
    private var visibleSearchMatches: [NSRange] = []
    private var visibleActiveSearchMatch: NSRange?
    private var searchRefreshScheduled = false
    private var disposed = false

    init(source: String, url: URL?, markdown: Bool) {
        super.init()
        controller = TextViewController(
            string: source,
            language: Self.language(source: source, url: url, markdown: markdown),
            configuration: .init(
                appearance: .init(theme: Self.theme, font: .monospacedSystemFont(ofSize: 14, weight: .regular), wrapLines: true),
                peripherals: .init(showMinimap: false, showFoldingRibbon: false)),
            cursorPositions: [.init(range: NSRange(location: 0, length: 0))],
            coordinators: [self])
        controller.loadViewIfNeeded()
        // Keep wrapped text clear of the right edge and overlay scrollbar. The
        // controller manages textInsets separately for the gutter and minimap.
        controller.textView.edgeInsets = .init(left: 0, right: 24)
        let input = NormalizedCodeInput(delegate: controller)
        inputDelegate = input
        controller.textView.delegate = input
        viewportObserver = NotificationCenter.default.addObserver(
            forName: TextViewController.scrollPositionDidUpdateNotification, object: controller, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleSearchRefresh() }
        }
        for name in [Notification.Name.NSUndoManagerDidUndoChange, .NSUndoManagerDidRedoChange, .NSUndoManagerDidCloseUndoGroup] {
            undoObservers.append(NotificationCenter.default.addObserver(forName: name, object: controller.textView.undoManager, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.selectionChanged?() }
            })
        }
    }

    var view: NSView { controller.view }
    var text: String { controller.text }
    var selection: NSRange { controller.cursorPositions.first?.range ?? NSRange(location: 0, length: 0) }
    var canUndo: Bool { controller.textView.undoManager?.canUndo == true }
    var canRedo: Bool { controller.textView.undoManager?.canRedo == true }
    var isComposing: Bool { controller.textView.hasMarkedText() }

    func prepareCoordinator(controller: TextViewController) {}
    func textView(_ textView: TextView, didReplaceContentsIn range: NSRange, with string: String) {
        guard !loading else { return }
        changed?(range, string)
    }
    func textViewDidChangeSelection(controller: TextViewController, newPositions: [CursorPosition]) {
        if !loading { selectionChanged?() }
    }

    func load(_ source: String, selection: NSRange) {
        loading = true
        controller.setText(source)
        select(selection)
        loading = false
    }

    func updateLanguage(url: URL?, markdown: Bool) {
        let language = Self.language(source: text, url: url, markdown: markdown)
        if controller.language != language { controller.language = language }
    }

    private static func language(source: String, url: URL?, markdown: Bool) -> CodeLanguage {
        if markdown { return .markdown }
        guard let url else { return .default }
        let detected = CodeLanguage.detectLanguageFrom(url: url)
        if detected != .default { return detected }
        return CodeLanguage.detectLanguageFrom(url: url, prefixBuffer: String(source.prefix(2048)), suffixBuffer: String(source.suffix(2048)))
    }

    func select(_ range: NSRange) {
        let count = controller.textView.textStorage.length
        let start = min(max(0, range.location), count)
        controller.setCursorPositions([.init(range: NSRange(location: start, length: min(range.length, count - start)))])
        revealSelection(positioned: true)
        // AppKit finishes mounting/resizing a new editor on the next run-loop turn.
        let selected = selection
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.disposed, self.selection == selected else { return }
            self.revealSelection(positioned: true)
        }
    }

    func focus() {
        view.window?.contentView?.layoutSubtreeIfNeeded()
        view.window?.makeFirstResponder(controller.textView)
        revealSelection()
    }

    private func revealSelection(positioned: Bool = false) {
        guard view.window != nil else { return }
        view.window?.contentView?.layoutSubtreeIfNeeded()
        let textView = controller.textView!
        textView.scrollToRange(selection)
        textView.scrollSelectionToVisible()
        guard positioned, let scroll = textView.enclosingScrollView else { return }
        // Layout is virtualized; positioning can reveal wrapped lines whose
        // measured height replaces an estimate. Settle that adjustment locally.
        for _ in 0..<4 {
            textView.layoutManager.layoutLines()
            guard let caret = textView.layoutManager.rectForOffset(selection.location) else { break }
            var bounds = scroll.contentView.bounds
            bounds.origin.y = caret.midY - bounds.height * 0.625
            let origin = scroll.contentView.constrainBoundsRect(bounds).origin
            if abs(origin.y - scroll.contentView.bounds.minY) < 0.5 { break }
            scroll.contentView.scroll(to: origin)
            scroll.reflectScrolledClipView(scroll.contentView)
        }
    }
    func setEditable(_ value: Bool) { controller.configuration.behavior.isEditable = value }
    func updateAppearance() {
        view.effectiveAppearance.performAsCurrentDrawingAppearance {
            controller.configuration.appearance.theme = Self.theme
        }
    }

    func command(_ name: String) {
        switch name {
        case "undo": controller.textView.undoManager?.undo()
        case "redo": controller.textView.undoManager?.redo()
        case "selectAll": controller.textView.selectAll(nil)
        case "focus": focus()
        default: break
        }
        selectionChanged?()
    }

    func insert(_ text: String, range: NSRange? = nil) {
        // Use the same native input path as typing/paste, including undo and indentation.
        controller.textView.insertText(text, replacementRange: range ?? selection)
    }

    func setSearchMatches(_ ranges: [NSRange]) {
        searchMatches = ranges
        activeSearchMatch = nil
        refreshSearchOverlays()
    }

    func selectSearchMatch(_ range: NSRange?) {
        activeSearchMatch = range
        refreshSearchOverlays()
    }

    private func scheduleSearchRefresh() {
        guard !disposed, !searchMatches.isEmpty, !searchRefreshScheduled else { return }
        searchRefreshScheduled = true
        // Scrolling notifications can precede text layout. Coalesce them and create
        // layers only after the new viewport has been laid out.
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.disposed else { return }
            self.searchRefreshScheduled = false
            self.refreshSearchOverlays()
        }
    }

    private func refreshSearchOverlays() {
        guard !disposed else { return }
        let textView = controller.textView!
        var visible: [NSRange] = []
        var active: NSRange?
        if !searchMatches.isEmpty {
            textView.layoutManager.layoutLines()
            if let viewport = visibleSearchRange() {
                // Search results are ordered and nonoverlapping. Visit only the
                // matches intersecting the viewport, including multiline matches.
                var low = 0, high = searchMatches.count
                while low < high {
                    let middle = (low + high) / 2
                    if NSMaxRange(searchMatches[middle]) <= viewport.location { low = middle + 1 }
                    else { high = middle }
                }
                for index in low..<searchMatches.count {
                    let match = searchMatches[index]
                    if match.location >= NSMaxRange(viewport) { break }
                    guard let clipped = match.intersection(viewport), clipped.length > 0,
                          textView.layoutManager.roundedPathForRange(clipped) != nil else { continue }
                    visible.append(clipped)
                    if match == activeSearchMatch { active = clipped }
                }
            }
        }
        let manager = textView.emphasisManager
        if visible != visibleSearchMatches {
            visibleSearchMatches = visible
            manager?.replaceEmphases(visible.map { Emphasis(range: $0, inactive: true) }, for: "coflat.search")
        }
        if active != visibleActiveSearchMatch {
            visibleActiveSearchMatch = active
            manager?.replaceEmphases(active.map { [Emphasis(range: $0)] } ?? [], for: "coflat.search.active")
        }
    }

    private func visibleSearchRange() -> NSRange? {
        let textView = controller.textView!
        let layout = textView.layoutManager!
        let rect = textView.visibleRect
        guard rect.width > 0, rect.height > 0 else { return nil }
        // Use visual fragments, since a single wrapped logical line can contain
        // thousands of matches outside the viewport.
        func fragment(at y: CGFloat) -> NSRange? {
            let y = min(max(0, y), max(0, layout.estimatedHeight().nextDown))
            guard let line = layout.textLineForPosition(y),
                  let fragment = line.data.lineFragments.getLine(atPosition: max(0, y - line.yPos)) else { return nil }
            return NSRange(location: line.range.location + fragment.range.location, length: fragment.range.length)
        }
        guard let first = fragment(at: rect.minY), let last = fragment(at: rect.maxY) else { return nil }
        return NSRange(location: first.location, length: max(0, NSMaxRange(last) - first.location))
            .intersection(textView.documentRange)
    }

    func dispose() {
        disposed = true
        if let viewportObserver { NotificationCenter.default.removeObserver(viewportObserver) }
        viewportObserver = nil
        undoObservers.forEach { NotificationCenter.default.removeObserver($0) }
        undoObservers.removeAll()
        changed = nil
        selectionChanged = nil
        controller.configuration.peripherals.showFoldingRibbon = false
        controller.textView.emphasisManager?.removeAllEmphases()
        controller.view.removeFromSuperview()
        controller.removeFromParent()
    }

    deinit {
        if let viewportObserver { NotificationCenter.default.removeObserver(viewportObserver) }
        undoObservers.forEach { NotificationCenter.default.removeObserver($0) }
    }

    private static var theme: EditorTheme {
        // The source editor reads brightnessComponent; semantic catalog colors must
        // be resolved into RGB under the current appearance before passing them in.
        func rgb(_ color: NSColor) -> NSColor { color.usingColorSpace(.deviceRGB) ?? .black }
        func attribute(_ color: NSColor) -> EditorTheme.Attribute { .init(color: rgb(color)) }
        return EditorTheme(text: attribute(.textColor), insertionPoint: rgb(.textColor),
                    invisibles: attribute(.tertiaryLabelColor), background: rgb(.textBackgroundColor),
                    lineHighlight: rgb(.quaternaryLabelColor), selection: rgb(.selectedTextBackgroundColor),
                    keywords: attribute(.systemPurple), commands: attribute(.systemBlue),
                    types: attribute(.systemTeal), attributes: attribute(.systemOrange),
                    variables: attribute(.textColor), values: attribute(.systemPurple),
                    numbers: attribute(.systemBlue), strings: attribute(.systemRed),
                    characters: attribute(.systemRed), comments: attribute(.secondaryLabelColor))
    }
}

/// Normalize pasted CR/CRLF before the editor records coordinates or undo actions.
@MainActor
private final class NormalizedCodeInput: @preconcurrency TextViewDelegate {
    private weak var delegate: TextViewDelegate?
    init(delegate: TextViewDelegate) { self.delegate = delegate }
    func textView(_ textView: TextView, shouldReplaceContentsIn range: NSRange, with string: String) -> Bool {
        if string.utf16.contains(13) {
            textView.replaceCharacters(in: range, with: string.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n"))
            return false
        }
        return delegate?.textView(textView, shouldReplaceContentsIn: range, with: string) ?? true
    }
    func textView(_ textView: TextView, willReplaceContentsIn range: NSRange, with string: String) {
        delegate?.textView(textView, willReplaceContentsIn: range, with: string)
    }
    func textView(_ textView: TextView, didReplaceContentsIn range: NSRange, with string: String) {
        delegate?.textView(textView, didReplaceContentsIn: range, with: string)
    }
}
