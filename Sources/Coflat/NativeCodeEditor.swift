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
        let input = NormalizedCodeInput(delegate: controller)
        inputDelegate = input
        controller.textView.delegate = input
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
        revealSelection()
        // AppKit finishes mounting/resizing a new editor on the next run-loop turn.
        DispatchQueue.main.async { [weak self] in self?.revealSelection() }
    }

    func focus() {
        view.window?.contentView?.layoutSubtreeIfNeeded()
        view.window?.makeFirstResponder(controller.textView)
        revealSelection()
    }

    private func revealSelection() {
        guard view.window != nil else { return }
        view.window?.contentView?.layoutSubtreeIfNeeded()
        controller.textView.scrollToRange(selection)
        controller.textView.scrollSelectionToVisible()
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
        let manager = controller.textView.emphasisManager
        manager?.removeEmphases(for: "coflat.search.active")
        manager?.replaceEmphases(ranges.map { Emphasis(range: $0, inactive: true) }, for: "coflat.search")
    }

    func selectSearchMatch(_ range: NSRange?) {
        // Moving the caret only changes one overlay, not all search-result layers.
        controller.textView.emphasisManager?.replaceEmphases(
            range.map { [Emphasis(range: $0)] } ?? [], for: "coflat.search.active")
    }

    func dispose() {
        undoObservers.forEach { NotificationCenter.default.removeObserver($0) }
        undoObservers.removeAll()
        changed = nil
        selectionChanged = nil
        controller.view.removeFromSuperview()
        controller.removeFromParent()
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
        if string.contains("\r") {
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
