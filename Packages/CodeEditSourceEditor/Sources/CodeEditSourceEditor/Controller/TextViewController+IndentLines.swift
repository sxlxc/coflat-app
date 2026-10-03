//
//  TextViewController+IndentLines.swift
//  CodeEditTextView
//
//  Created by Ludwig, Tom on 11.09.24.
//

import AppKit
import CodeEditTextView

extension TextViewController {
    /// Indents each selected line once and maps all selection endpoints through the
    /// actual edits. Short indentation and unindented lines remove only what exists.
    public func handleIndent(inwards: Bool = false) {
        guard textView.isEditable, !cursorPositions.isEmpty else { return }
        let selections = textView.selectionManager.textSelections
        var ranges = selections.map(\.range)
        var lineIndexes = IndexSet()
        for range in ranges {
            if let lines = getOverlappingLines(for: range) {
                lineIndexes.insert(integersIn: lines.lowerBound..<(lines.upperBound + 1))
            }
        }

        let indentation = configuration.behavior.indentOption.stringValue
        var edits: [(range: NSRange, text: String)] = []
        for index in lineIndexes {
            guard let line = textView.layoutManager.textLineForIndex(index) else { continue }
            if inwards {
                guard let content = textView.textStorage.substring(from: line.range) else { continue }
                let count = configuration.behavior.indentOption == .tab
                    ? (content.first == "\t" ? 1 : 0)
                    : countLeadingSpacesUpTo(line: content, maxCount: indentation.utf16.count)
                if count > 0 {
                    edits.append((NSRange(location: line.range.location, length: count), ""))
                }
            } else if !indentation.isEmpty {
                edits.append((NSRange(location: line.range.location, length: 0), indentation))
            }
        }
        guard !edits.isEmpty else { return }

        textView.undoManager?.beginUndoGrouping()
        defer { textView.undoManager?.endUndoGrouping() }
        // Work backwards so every edit still uses its original document coordinates.
        for edit in edits.reversed() {
            let oldLength = textView.textStorage.length
            textView.replaceCharacters(in: edit.range, with: edit.text, skipUpdateSelection: true)
            let delta = textView.textStorage.length - oldLength
            guard delta != 0 else { continue } // A delegate may reject the edit.
            func mapped(_ offset: Int, moveAtInsertion: Bool) -> Int {
                if edit.range.length == 0 {
                    return offset > edit.range.location || (offset == edit.range.location && moveAtInsertion)
                        ? offset + delta : offset
                }
                if offset <= edit.range.location { return offset }
                return max(edit.range.location, offset + delta)
            }
            ranges = ranges.map { range in
                let start = mapped(range.location, moveAtInsertion: true)
                let end = mapped(NSMaxRange(range), moveAtInsertion: range.length == 0)
                return NSRange(location: start, length: max(0, end - start))
            }
        }
        for (selection, range) in zip(selections, ranges) { selection.range = range }
        textView.selectionManager.notifyAfterEdit(force: true)
    }

    /// This method is used to handle tabs appropriately when multiple lines are selected,
    /// allowing normal use of tabs.
    ///
    /// - Returns: A Boolean value indicating whether multiple lines are highlighted.
    func multipleLinesHighlighted() -> Bool {
        for cursorPosition in self.cursorPositions {
            if let startLineInfo = textView.layoutManager.textLineForOffset(cursorPosition.range.lowerBound),
               let endLineInfo = textView.layoutManager.textLineForOffset(cursorPosition.range.upperBound),
               startLineInfo.index != endLineInfo.index {
                return true
            }
        }
        return false
    }

    /// Find the range of lines overlapping a text range.
    ///
    /// Use this method to determine what lines to apply a text transformation on using a text selection. For instance,
    /// when indenting a selected line.
    ///
    /// Does not determine the *visible* lines, which is a very slight change from most
    /// ``CodeEditTextView/TextLayoutManager`` APIs.
    /// Given the text:
    /// ```
    /// A
    /// B
    /// ```
    /// This method will return lines `0...0` for the text range `0..<2`. The layout manager might return lines
    /// `0...1`, as the text range contains the newline, which appears *visually* in line index `1`.
    ///
    /// - Parameter range: The text range in the document to find contained lines for.
    /// - Returns: A closed range of line indexes (0-indexed) where each line is overlapping the given text range.
    func getOverlappingLines(for range: NSRange) -> ClosedRange<Int>? {
        guard let startLineInfo = textView.layoutManager.textLineForOffset(range.lowerBound) else {
            return nil
        }

        guard let endLineInfo = textView.layoutManager.textLineForOffset(range.upperBound),
              endLineInfo.index != startLineInfo.index else {
            return startLineInfo.index...startLineInfo.index
        }

        // If we've selected up to the start of a line (just over the newline character), the layout manager tells us
        // we've selected the next line. However, we aren't overlapping the *text line* with that range, so we
        // decrement it, including an empty final line.
        var endLineIndex = endLineInfo.index
        if range.length > 0 && endLineInfo.range.lowerBound == range.upperBound {
            endLineIndex -= 1
        }

        return startLineInfo.index...endLineIndex
    }

    func countLeadingSpacesUpTo(line: String, maxCount: Int) -> Int {
        guard maxCount > 0 else { return 0 }
        var count = 0
        for char in line {
            if char == " " {
                count += 1
            } else {
                break  // Stop as soon as a non-space character is encountered
            }
            // Stop early if we've counted the max number of spaces
            if count == maxCount {
                break
            }
        }

        return count
    }
}
