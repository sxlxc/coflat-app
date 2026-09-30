import Foundation

public enum DocumentError: LocalizedError, Sendable {
    case invalidEncoding, binaryFile, invalidChange, staleRevision, inaccessibleResource, notReady, editorTimeout

    public var errorDescription: String? {
        switch self {
        case .invalidEncoding: "This file is not valid UTF-8. Convert it to UTF-8 before opening it in Coflat."
        case .binaryFile: "This file contains binary data and cannot be opened as text."
        case .invalidChange: "The editor sent an invalid text change. Save again to synchronize the complete document."
        case .staleRevision: "The editor and document revisions differ. Save again to synchronize them."
        case .inaccessibleResource: "This resource is outside the open folder, or its URL is unsupported. Open its enclosing project folder to grant access."
        case .notReady: "Saving is paused until the editor is ready. If it is not responding, use Save Copy in the recovery bar or reload the editor."
        case .editorTimeout: "The editor did not respond in time. If synchronization has stopped, use Save Copy in the recovery bar to preserve the acknowledged text before reloading."
        }
    }
}

public struct TextEdit: Codable, Sendable {
    public let from: Int
    public let to: Int
    public let insert: String
    public init(from: Int, to: Int, insert: String) { self.from = from; self.to = to; self.insert = insert }
}

/// Swift String equality is canonically equivalent; persisted Markdown requires exact bytes.
public func sameSource(_ lhs: String, _ rhs: String) -> Bool {
    var left = lhs, right = rhs
    return left.withUTF8 { a in
        right.withUTF8 { b in
            guard a.count == b.count else { return false }
            return a.isEmpty || memcmp(a.baseAddress!, b.baseAddress!, a.count) == 0
        }
    }
}

/// File-format metadata stays outside the LF-normalized editor/CST coordinates.
public struct TextBuffer: Sendable, Equatable {
    public private(set) var text: String
    public private(set) var endings: [String]
    public let bom: Bool
    public let preferredEnding: String
    private var lineBreaks: [Int]

    public init(data: Data) throws {
        var bytes = data
        bom = bytes.starts(with: [0xef, 0xbb, 0xbf])
        if bom { bytes.removeFirst(3) }
        guard let source = String(validating: bytes, as: UTF8.self) else { throw DocumentError.invalidEncoding }
        guard !source.utf8.contains(0) else { throw DocumentError.binaryFile }
        var output = ""
        var separators: [String] = []
        var offsets: [Int] = []
        var offset = 0
        // Unicode scalars avoid treating CRLF as one Swift Character.
        var iterator = source.unicodeScalars.makeIterator()
        var pending = iterator.next()
        while let scalar = pending {
            pending = iterator.next()
            if scalar == "\r" {
                if pending == "\n" { separators.append("\r\n"); pending = iterator.next() }
                else { separators.append("\r") }
                output.append("\n")
                offsets.append(offset)
                offset += 1
            } else {
                output.unicodeScalars.append(scalar)
                if scalar == "\n" { separators.append("\n"); offsets.append(offset) }
                offset += scalar.value > 0xffff ? 2 : 1
            }
        }
        text = output
        endings = separators
        lineBreaks = offsets
        let counts = Dictionary(grouping: separators, by: { $0 }).mapValues(\.count)
        preferredEnding = separators.first(where: { counts[$0] == counts.values.max() }) ?? "\n"
    }

    public init(text: String = "") {
        self.text = text
        endings = text.utf16.filter { $0 == 10 }.map { _ in "\n" }
        lineBreaks = text.utf16.enumerated().compactMap { $0.element == 10 ? $0.offset : nil }
        bom = false
        preferredEnding = "\n"
    }

    public func data() -> Data {
        var result = bom ? "\u{feff}" : ""
        var index = 0
        for scalar in text.unicodeScalars {
            if scalar == "\n" { result += endings[index]; index += 1 }
            else { result.unicodeScalars.append(scalar) }
        }
        return Data(result.utf8)
    }

    public mutating func apply(_ changes: [TextEdit]) throws {
        let original = text as NSString
        var previousEnd = 0
        for change in changes {
            guard change.from >= previousEnd, change.to >= change.from, change.to <= original.length,
                  !change.insert.contains("\r"), isScalarBoundary(change.from), isScalarBoundary(change.to)
            else { throw DocumentError.invalidChange }
            previousEnd = change.to
        }
        let mutable = NSMutableString(string: text)
        for change in changes.reversed() {
            let line = lowerBound(change.from)
            let endLine = lowerBound(change.to)
            let insertedBreaks = change.insert.utf16.enumerated().compactMap { $0.element == 10 ? change.from + $0.offset : nil }
            let delta = change.insert.utf16.count - (change.to - change.from)
            for index in endLine..<lineBreaks.count { lineBreaks[index] += delta }
            lineBreaks.replaceSubrange(line..<endLine, with: insertedBreaks)
            endings.replaceSubrange(line..<endLine, with: repeatElement(preferredEnding, count: insertedBreaks.count))
            mutable.replaceCharacters(in: NSRange(location: change.from, length: change.to - change.from), with: change.insert)
        }
        text = mutable as String
    }

    private func lowerBound(_ offset: Int) -> Int {
        var low = 0, high = lineBreaks.count
        while low < high {
            let middle = (low + high) / 2
            if lineBreaks[middle] < offset { low = middle + 1 } else { high = middle }
        }
        return low
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        sameSource(lhs.text, rhs.text) && lhs.endings == rhs.endings && lhs.bom == rhs.bom && lhs.preferredEnding == rhs.preferredEnding
    }

    public mutating func replace(with source: String) throws {
        // Retain line-ending metadata outside the smallest changed source span.
        let old = Array(text.utf16), new = Array(source.utf16)
        var prefix = 0
        while prefix < min(old.count, new.count), old[prefix] == new[prefix] { prefix += 1 }
        while prefix > 0, !isScalarBoundary(prefix) { prefix -= 1 }
        var suffix = 0
        while suffix < min(old.count, new.count) - prefix, old[old.count - suffix - 1] == new[new.count - suffix - 1] { suffix += 1 }
        while suffix > 0, !isScalarBoundary(old.count - suffix) { suffix -= 1 }
        try apply([TextEdit(from: prefix, to: old.count - suffix,
                           insert: String(decoding: new[prefix..<(new.count - suffix)], as: UTF16.self))])
    }

    private func isScalarBoundary(_ offset: Int) -> Bool {
        let source = text as NSString
        if offset == 0 || offset == source.length { return true }
        return !(0xd800...0xdbff).contains(source.character(at: offset - 1)) || !(0xdc00...0xdfff).contains(source.character(at: offset))
    }
}

public struct DocumentMirror: Sendable {
    public private(set) var buffer: TextBuffer
    public private(set) var revision = 0
    public private(set) var session: String

    public init(buffer: TextBuffer = TextBuffer(), session: String = UUID().uuidString) {
        self.buffer = buffer; self.session = session
    }

    public mutating func apply(session: String, base: Int, revision: Int, changes: [TextEdit]) throws {
        guard session == self.session, base == self.revision, revision == base + 1 else { throw DocumentError.staleRevision }
        try buffer.apply(changes)
        self.revision = revision
    }

    public mutating func resynchronize(session: String, revision: Int, source: String) throws {
        guard session == self.session, revision >= self.revision else { throw DocumentError.staleRevision }
        try buffer.replace(with: source)
        self.revision = revision
    }

    public mutating func restart() { session = UUID().uuidString; revision = 0 }
}
