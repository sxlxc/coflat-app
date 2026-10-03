import AppKit
import Testing
import DocumentCore
@testable import Coflat
@testable import CodeEditSourceEditor

@MainActor
@Suite(.serialized)
struct CodeEditorTests {
    init() { _ = NSApplication.shared }

    private func eventually(_ condition: () -> Bool) async throws {
        for _ in 0..<200 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(condition())
    }

    @Test(arguments: ["pasted\r\ntext\r\n", "pasted\rtext\r", "pasted\r\ntext\r"])
    func pasteNormalizesBeforePersistenceAndUndo(paste: String) throws {
        var buffer = try TextBuffer(data: Data("original\r\n".utf8))
        let editor = NativeCodeEditor(source: buffer.text, url: nil, markdown: false)
        defer { editor.dispose() }
        editor.changed = { range, text in
            do { try buffer.apply([TextEdit(from: range.location, to: NSMaxRange(range), insert: text)]) }
            catch { Issue.record(error) }
        }
        editor.insert(paste, range: NSRange(location: 0, length: 0))
        #expect(editor.text == "pasted\ntext\noriginal\n")
        #expect(!editor.text.utf16.contains(13))
        #expect(buffer.data() == Data("pasted\r\ntext\r\noriginal\r\n".utf8))
        editor.command("undo")
        #expect(editor.text == "original\n")
        #expect(buffer.data() == Data("original\r\n".utf8))
    }

    @Test(arguments: ["hello\nworld\n", "  hello\n world\n", "    hello\nworld\n", "  😀\n x\n", "\thello\nworld\n\tlast\n"])
    func unindentKeepsTheActualSelection(source: String) {
        let editor = NativeCodeEditor(source: source, url: nil, markdown: false)
        defer { editor.dispose() }
        if source.hasPrefix("\t") { editor.controller.configuration.behavior.indentOption = .tab }
        editor.select(NSRange(location: 0, length: source.utf16.count))
        editor.controller.handleIndent(inwards: true)
        let expected = source.split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.drop(while: { $0 == " " || $0 == "\t" }) }.joined(separator: "\n")
        #expect(editor.text == expected)
        #expect(editor.selection == NSRange(location: 0, length: expected.utf16.count))
        editor.insert("replacement")
        #expect(editor.text == "replacement")
    }

    @Test func indentationMapsMultipleSelectionsAndDeduplicatesLines() {
        let source = "  one\nsecond\n    three\n"
        let editor = NativeCodeEditor(source: source, url: nil, markdown: false)
        defer { editor.dispose() }
        editor.controller.setCursorPositions(["one", "three"].map {
            .init(range: (source as NSString).range(of: $0))
        })
        editor.controller.handleIndent(inwards: true)
        #expect(editor.text == "one\nsecond\nthree\n")
        #expect(editor.controller.cursorPositions.map(\.range) == ["one", "three"].map {
            (editor.text as NSString).range(of: $0)
        })
        editor.command("undo")
        #expect(editor.text == source)

        editor.load("  abc\n", selection: NSRange(location: 1, length: 0))
        editor.controller.setCursorPositions([.init(range: NSRange(location: 1, length: 0)),
                                              .init(range: NSRange(location: 4, length: 0))])
        editor.controller.handleIndent(inwards: true)
        #expect(editor.text == "abc\n")
        #expect(editor.controller.cursorPositions.map(\.range) == [NSRange(location: 0, length: 0),
                                                                  NSRange(location: 2, length: 0)])
    }

    @Test func indentRoundTripExcludesTheUnselectedFinalLine() {
        let editor = NativeCodeEditor(source: "one\ntwo\n", url: nil, markdown: false)
        defer { editor.dispose() }
        editor.select(NSRange(location: 0, length: editor.text.utf16.count))
        editor.controller.handleIndent()
        #expect(editor.text == "    one\n    two\n")
        #expect(editor.selection == NSRange(location: 4, length: 12))
        editor.controller.handleIndent(inwards: true)
        #expect(editor.text == "one\ntwo\n")
        #expect(editor.selection == NSRange(location: 0, length: 8))
    }

    @Test func disabledFoldingDoesNoWorkAndCanBeEnabledAndStopped() async throws {
        let editor = NativeCodeEditor(source: "one\n    two\n", url: nil, markdown: false)
        defer { editor.dispose() }
        let provider = CountingFoldProvider()
        editor.controller.foldProvider = provider
        for _ in 0..<20 { editor.insert("x", range: NSRange(location: 0, length: 0)) }
        try await Task.sleep(for: .milliseconds(50))
        #expect(editor.controller.gutterView.foldingRibbon.model == nil)
        #expect(provider.calls == 0)

        editor.controller.configuration.peripherals.showFoldingRibbon = true
        weak let model = editor.controller.gutterView.foldingRibbon.model
        try await eventually { provider.calls > 0 }
        editor.controller.configuration.peripherals.showFoldingRibbon = false
        try await eventually { model == nil }
        let calls = provider.calls
        editor.insert("after stop", range: NSRange(location: 0, length: 0))
        try await Task.sleep(for: .milliseconds(50))
        #expect(provider.calls == calls)
    }

    @Test func foldingListenersReleaseTheirOwnersAndFinishOutput() async throws {
        var editor: NativeCodeEditor? = NativeCodeEditor(source: "one\n    two\n", url: nil, markdown: false)
        editor?.controller.configuration.peripherals.showFoldingRibbon = true
        weak let model = editor?.controller.gutterView.foldingRibbon.model
        weak let controller = editor?.controller
        try await Task.sleep(for: .milliseconds(50))
        // No explicit disposal: releasing the controller must also stop idle listeners.
        editor = nil
        try await eventually { controller == nil && model == nil }

        let owner = NativeCodeEditor(source: "test\n", url: nil, markdown: false)
        defer { owner.dispose() }
        let (changes, continuation) = AsyncStream<Void>.makeStream()
        var calculator: LineFoldCalculator? = LineFoldCalculator(
            foldProvider: owner.controller.foldProvider, controller: owner.controller, textChangedStream: changes)
        weak let weakCalculator = calculator
        let values = await calculator!.valueStream
        try await Task.sleep(for: .milliseconds(50))
        calculator = nil
        try await eventually { weakCalculator == nil }
        var iterator = values.makeAsyncIterator()
        #expect(await iterator.next() == nil)
        continuation.finish()
    }

    @Test func markdownCapturesRemainDisjointWithoutDroppingInlineSyntax() {
        let resolved = TreeSitterClient.resolveMarkdownOverlaps([
            HighlightRange(range: NSRange(location: 0, length: 30), capture: .markupHeading),
            HighlightRange(range: NSRange(location: 5, length: 20), capture: .markupStrong),
            HighlightRange(range: NSRange(location: 10, length: 5), capture: .markupLiteral),
            HighlightRange(range: NSRange(location: 17, length: 5), capture: .markupEmphasis)
        ])
        #expect(resolved.map(\.range) == [NSRange(location: 0, length: 5), NSRange(location: 5, length: 5),
                                         NSRange(location: 10, length: 5), NSRange(location: 15, length: 2),
                                         NSRange(location: 17, length: 5), NSRange(location: 22, length: 3),
                                         NSRange(location: 25, length: 5)])
        #expect(resolved.map(\.capture) == [.markupHeading, .markupStrong, .markupLiteral, .markupStrong,
                                           .markupEmphasis, .markupStrong, .markupHeading])
    }

    @Test func markdownParserRetainsHeadingAndNestedInlineCaptures() async throws {
        let source = "# Heading *italic* and `code` and $x^2$\n\n**bold `nested`**\n"
        let editor = NativeCodeEditor(source: source, url: nil, markdown: true)
        defer { editor.dispose() }
        let client = try #require(editor.controller.treeSitterClient)
        let highlights: [HighlightRange] = try await withCheckedThrowingContinuation { continuation in
            client.queryHighlightsFor(textView: editor.controller.textView,
                                      range: NSRange(location: 0, length: source.utf16.count)) {
                continuation.resume(with: $0)
            }
        }
        for (token, expected) in [("Heading", CaptureName.markupHeading), ("italic", .markupEmphasis),
                                   ("code", .markupLiteral), ("x^2", .markupLiteral),
                                   ("bold", .markupStrong), ("nested", .markupLiteral)] {
            let offset = (source as NSString).range(of: token).location
            let captures = highlights.filter { $0.range.contains(offset) }
            #expect(captures.count == 1, "Exactly one highlight for \(token)")
            #expect(captures.first?.capture == expected, "Syntax capture for \(token)")
        }
    }
}

@MainActor
private final class CountingFoldProvider: LineFoldProvider {
    var calls = 0
    func foldLevelAtLine(lineNumber: Int, lineRange: NSRange, previousDepth: Int,
                         controller: TextViewController) -> [LineFoldProviderLineInfo] {
        calls += 1
        return []
    }
}
