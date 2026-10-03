import AppKit
import Testing
import CodeEditTextView
@testable import Coflat
@testable import CodeEditSourceEditor

@MainActor
@Suite(.serialized)
struct CodeEditorLayoutTests {
    init() { _ = NSApplication.shared }

    @Test(arguments: [CGFloat(8), 280])
    func wrappedFragmentsDrawOnlyTheirOwnText(width: CGFloat) throws {
        let source = NSAttributedString(
            string: #"A long paragraph with distinct words and $\frac{a+b}{c}$, followed by 中文 and 😀, must wrap without drawing the following line twice."#,
            attributes: [.font: NSFont.monospacedSystemFont(ofSize: 14, weight: .regular)])
        let typesetter = Typesetter()
        typesetter.typeset(source, documentRange: NSRange(location: 0, length: source.length),
            displayData: .init(maxWidth: width, lineHeightMultiplier: 1, estimatedLineHeight: 20, breakStrategy: .word),
            markedRanges: nil)
        #expect(typesetter.lineFragments.count > 2)
        for fragment in typesetter.lineFragments {
            let content = try #require(fragment.data.contents.first)
            guard case .text(let ctLine) = content.data else {
                Issue.record("Expected a text fragment")
                continue
            }
            let drawnRange = CTLineGetStringRange(ctLine)
            #expect(drawnRange.location == fragment.range.location)
            #expect(drawnRange.length == fragment.range.length,
                    "A wrapped row must draw only its assigned characters")
        }
    }

    @Test(arguments: [CGFloat(360), 650, 1000])
    func wrappedMathReceivesClicksAcrossTheLine(width: CGFloat) throws {
        let source = "Intro\n" + String(repeating: #"Some math $\frac{a_i+b_i}{c_i} = \sum_{j=1}^{n} x_j$ and more text. "#, count: 80)
        let editor = NativeCodeEditor(source: source, url: nil, markdown: true)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 500),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentViewController = editor.controller
        window.setContentSize(NSSize(width: width, height: 500))
        defer {
            editor.dispose()
            window.contentViewController = nil
        }
        let textView = editor.controller.textView!
        let layout = textView.layoutManager!
        for resizedWidth in [width, width + 100] {
            window.setContentSize(NSSize(width: resizedWidth, height: 500))
            editor.view.layoutSubtreeIfNeeded()
            textView.updateFrameIfNeeded()
            layout.layoutLines()
            #expect(textView.visibleRect.width == resizedWidth)
            for scrollOffset in [0, source.utf16.count - 100] {
                textView.scrollToRange(NSRange(location: scrollOffset, length: 0))
                layout.layoutLines()
                if scrollOffset > 0 { #expect(textView.visibleRect.minY > 0) }
                let line = try #require(layout.textLineForIndex(1))
                #expect(line.data.lineFragments.count > 1)
                let visibleFragments = Array(line.data.lineFragments.filter {
                    let y = line.yPos + $0.yPos + $0.height / 2
                    return y >= textView.visibleRect.minY && y < textView.visibleRect.maxY
                }.prefix(3))
                #expect(!visibleFragments.isEmpty)
                for fragment in visibleFragments {
                    let start = line.range.location + fragment.range.location
                    let fragmentText = (source as NSString).substring(with: NSRange(location: start, length: fragment.range.length))
                    let lastCharacter = start + fragmentText.trimmingCharacters(in: .whitespacesAndNewlines).utf16.count - 1
                    let endRect = try #require(layout.rectForOffset(lastCharacter))
                    #expect(endRect.maxX <= textView.visibleRect.maxX - 24)
                    let offset = line.range.location + NSMaxRange(fragment.range) - 3
                    let rect = try #require(layout.rectForOffset(offset))
                    let point = NSPoint(x: rect.minX + 1, y: rect.midY)
                    #expect(layout.textOffsetAtPoint(point) == offset)
                    let target = editor.view.hitTest(textView.convert(point, to: editor.view.superview))
                    let reachedText = target === textView
                    #expect(reachedText, "Click at \(point) went to \(String(describing: target))")
                    for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                        let event = try #require(NSEvent.mouseEvent(with: type,
                            location: textView.convert(point, to: nil), modifierFlags: [], timestamp: 0,
                            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 0))
                        if type == .leftMouseDown { target?.mouseDown(with: event) }
                        else { target?.mouseUp(with: event) }
                    }
                    #expect(editor.selection == NSRange(location: offset, length: 0))
                }
            }
        }
    }
}
