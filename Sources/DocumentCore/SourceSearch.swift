import Foundation

/// UTF-16 coordinates match both AppKit and CodeMirror. Compute off the main actor.
public struct SourceSearch: Sendable {
    public let source: String
    public let ranges: [NSRange]
    private let lineStarts: [Int]

    public init(source: String, query: String, caseSensitive: Bool, wholeWord: Bool) throws {
        self.source = source
        try Task.checkCancellation()
        guard !query.isEmpty else { ranges = []; lineStarts = []; return }
        var starts = [0]
        var length = 0
        for unit in source.utf16 {
            if length % 4096 == 0 { try Task.checkCancellation() }
            length += 1
            if unit == 10 { starts.append(length) }
        }
        lineStarts = starts
        var pattern = NSRegularExpression.escapedPattern(for: query)
        if wholeWord { pattern = "(?<![\\p{L}\\p{N}\\p{M}_])" + pattern + "(?![\\p{L}\\p{N}\\p{M}_])" }
        let regex = try? NSRegularExpression(pattern: pattern, options: caseSensitive ? [] : [.caseInsensitive])
        var matches: [NSRange] = []
        regex?.enumerateMatches(in: source, options: [.reportProgress], range: NSRange(location: 0, length: length)) { match, _, stop in
            if Task.isCancelled { stop.pointee = true }
            else if let match { matches.append(match.range) }
        }
        try Task.checkCancellation()
        ranges = matches
    }

    /// Index of the first match at or after a UTF-16 offset, or ranges.count.
    public func lowerBound(at offset: Int) -> Int {
        var low = 0, high = ranges.count
        while low < high {
            let middle = (low + high) / 2
            if ranges[middle].location < offset { low = middle + 1 } else { high = middle }
        }
        return low
    }

    public struct Row: Sendable {
        public let range: NSRange
        public let line: Int
        public let snippet: String
        public let highlight: NSRange
    }

    public func row(at index: Int) -> Row? {
        guard ranges.indices.contains(index) else { return nil }
        return row(at: index, text: source as NSString)
    }

    public func rows(in indexes: Range<Int>) -> [Row] {
        let text = source as NSString
        return indexes.clamped(to: ranges.indices).map { row(at: $0, text: text) }
    }

    private func row(at index: Int, text: NSString) -> Row {
        let range = ranges[index]
        var low = 0, high = lineStarts.count
        while low < high {
            let middle = (low + high) / 2
            if lineStarts[middle] <= range.location { low = middle + 1 } else { high = middle }
        }
        let line = max(0, low - 1)
        // Keep snippets bounded, including matches in very long generated lines.
        var start = max(lineStarts[line], range.location - 60)
        var end = min(text.length, max(NSMaxRange(range), range.location + 100))
        end = min(end, start + 240)
        if start > 0, (0xdc00...0xdfff).contains(text.character(at: start)) { start -= 1 }
        if end < text.length, (0xdc00...0xdfff).contains(text.character(at: end)) { end += 1 }
        let snippet = text.substring(with: NSRange(location: start, length: end - start)).replacingOccurrences(of: "\n", with: " ")
        return Row(range: range, line: line + 1, snippet: snippet,
                   highlight: NSRange(location: range.location - start, length: min(range.length, end - range.location)))
    }
}
