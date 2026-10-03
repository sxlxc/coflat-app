import Foundation
import Testing
@testable import DocumentCore

@Test func normalizationChangesAreRealSourceChanges() throws {
    #expect(!sameSource("e\u{301}", "é"))
    var buffer = TextBuffer(text: "e\u{301}\nnext")
    try buffer.apply([TextEdit(from: 0, to: 2, insert: "é")])
    #expect(buffer.data() == Data("é\nnext".utf8))
    try buffer.apply([TextEdit(from: 2, to: 6, insert: "last\nline")])
    #expect(buffer.data() == Data("é\nlast\nline".utf8))
}

@Test func losslessCodec() throws {
    for source in ["", "\u{feff}\u{feff}hello", "\u{feff}hello\r\nworld\r\n", "a\r\nb\nc\rd", "😀 e\u{301}\n中文", "no final newline"] {
        let bytes = Data(source.utf8)
        let buffer = try TextBuffer(data: bytes)
        #expect(buffer.data() == bytes)
        #expect(!buffer.text.contains("\r"))
    }
    #expect(throws: DocumentError.self) { try TextBuffer(data: Data([0xff, 0xfe])) }
}

@Test func editsPreserveUntouchedMixedEndings() throws {
    var buffer = try TextBuffer(data: Data("\u{feff}one\r\ntwo\nthree\r\n".utf8))
    try buffer.apply([TextEdit(from: 4, to: 7, insert: "TWO\nnew")])
    #expect(buffer.text == "one\nTWO\nnew\nthree\n")
    #expect(buffer.data() == Data("\u{feff}one\r\nTWO\r\nnew\nthree\r\n".utf8))
}

@Test func binaryFilesAreNotTreatedAsEditableText() throws {
    #expect(throws: DocumentError.binaryFile) { try TextBuffer(data: Data([65, 0, 66])) }
    let source = "\tkey=value\n中文 😀\n"
    #expect(try TextBuffer(data: Data(source.utf8)).text == source)
}

@Test func utf16BatchChangesAndAtomicRejection() throws {
    var buffer = TextBuffer(text: "😀 e\u{301}\n中文")
    try buffer.apply([TextEdit(from: 0, to: 2, insert: "🙂"), TextEdit(from: 7, to: 8, insert: "字")])
    #expect(buffer.text == "🙂 e\u{301}\n中字")
    let before = buffer
    #expect(throws: DocumentError.self) { try buffer.apply([TextEdit(from: 1, to: 2, insert: "x")]) }
    #expect(buffer == before)
    #expect(throws: DocumentError.self) { try buffer.apply([TextEdit(from: 0, to: 0, insert: "okay"), TextEdit(from: 50, to: 50, insert: "bad")]) }
    #expect(buffer == before)
}

@Test func resynchronizationKeepsUnchangedSeparators() throws {
    var buffer = try TextBuffer(data: Data("😀\r\nold\nend\r\n".utf8))
    try buffer.replace(with: "🙂\nnew\nend\n")
    #expect(buffer.text == "🙂\nnew\nend\n")
    #expect(String(data: buffer.data(), encoding: .utf8)?.hasSuffix("new\nend\r\n") == true)
}

@Test func revisionAndSessionIsolation() throws {
    var mirror = DocumentMirror(buffer: TextBuffer(text: "abc"), session: "a")
    try mirror.apply(session: "a", base: 0, revision: 1, changes: [TextEdit(from: 3, to: 3, insert: "!")])
    #expect(mirror.buffer.text == "abc!")
    #expect(throws: DocumentError.self) { try mirror.apply(session: "a", base: 0, revision: 1, changes: []) }
    #expect(throws: DocumentError.self) { try mirror.apply(session: "b", base: 1, revision: 2, changes: []) }
    try mirror.resynchronize(session: "a", revision: 3, source: "complete")
    #expect(mirror.revision == 3)
    mirror.restart()
    #expect(mirror.buffer.text == "complete")
    #expect(mirror.revision == 0)
    #expect(mirror.session != "a")
}

@Test func resourceBoundaries() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder.appendingPathComponent("chapters"), withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let document = folder.appendingPathComponent("chapters/paper.md")
    try Data().write(to: folder.appendingPathComponent("ref.bib"))
    #expect(try ResourceAccess.resolve("../ref.bib", document: document, root: folder).path == folder.appendingPathComponent("ref.bib").resolvingSymlinksInPath().path)
    #expect(throws: DocumentError.self) { try ResourceAccess.resolve("../../private.txt", document: document, root: folder) }
    #expect(throws: DocumentError.self) { try ResourceAccess.resolve("https://example.com/a.png", document: document, root: folder) }
    #expect(throws: DocumentError.self) { try ResourceAccess.resolve("/etc/passwd", document: document, root: folder) }
    let outside = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: outside) }
    try Data().write(to: outside.appendingPathComponent("secret"))
    try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("escape"), withDestinationURL: outside)
    #expect(throws: DocumentError.self) { try ResourceAccess.resolve("../escape/secret", document: document, root: folder) }
}

@Test func deterministicEditRoundtrips() throws {
    var buffer = try TextBuffer(data: Data("start\r\nnext\n".utf8))
    var expected = buffer.text
    var seed: UInt64 = 42
    for _ in 0..<500 {
        seed = seed &* 6364136223846793005 &+ 1
        let source = expected as NSString
        let index = Int(seed % UInt64(source.length + 1))
        let inserted = seed % 3 == 0 ? "\n" : "x"
        try buffer.apply([TextEdit(from: index, to: index, insert: inserted)])
        expected = source.replacingCharacters(in: NSRange(location: index, length: 0), with: inserted)
        #expect(buffer.text == expected)
        #expect(try TextBuffer(data: buffer.data()).text == expected)
    }
}

@Test func nativeSearchUsesUTF16AndLiteralQueries() throws {
    let search = try SourceSearch(source: "😀 [x]\n中文 [x]", query: "[x]", caseSensitive: true, wholeWord: false)
    #expect(search.ranges == [NSRange(location: 3, length: 3), NSRange(location: 10, length: 3)])
    #expect(search.row(at: 1)?.line == 2)
    #expect(search.row(at: 1)?.highlight == NSRange(location: 3, length: 3))
    #expect(try SourceSearch(source: "abc", query: "", caseSensitive: false, wholeWord: false).ranges.isEmpty)
}

@Test func nativeSearchWholeWordsAndCase() throws {
    let text = "cat Cat catfish cat_1 écat caté cat\u{301} cat"
    #expect(try SourceSearch(source: text, query: "cat", caseSensitive: false, wholeWord: true).ranges.count == 3)
    #expect(try SourceSearch(source: text, query: "cat", caseSensitive: true, wholeWord: true).ranges.count == 2)
}

@Test func nativeSearchBoundsUnicodeSnippets() throws {
    let search = try SourceSearch(source: String(repeating: "😀", count: 100) + "needle" + String(repeating: "😀", count: 100),
                              query: "needle", caseSensitive: true, wholeWord: false)
    let row = try #require(search.row(at: 0))
    #expect(!row.snippet.contains("�"))
    #expect((row.snippet as NSString).substring(with: row.highlight) == "needle")
    #expect(row.snippet.utf16.count <= 242)
    #expect(search.row(at: 1) == nil)
}

@Test func nativeSearchLookupAndPaging() throws {
    let search = try SourceSearch(source: "😀 hit\nhit hit", query: "hit", caseSensitive: true, wholeWord: false)
    #expect(search.lowerBound(at: 0) == 0)
    #expect(search.lowerBound(at: 3) == 0)
    #expect(search.lowerBound(at: 4) == 1)
    #expect(search.lowerBound(at: 99) == 3)
    let rows = search.rows(in: 1..<20)
    #expect(rows.map(\.range) == Array(search.ranges.dropFirst()))
    #expect(rows.map(\.line) == [2, 2])
}

@Test func nativeSearchHonorsCancellation() async {
    let worker = Task {
        withUnsafeCurrentTask { $0?.cancel() }
        return try SourceSearch(source: String(repeating: "hit ", count: 100_000), query: "hit", caseSensitive: true, wholeWord: false)
    }
    do {
        _ = try await worker.value
        Issue.record("Cancelled search completed")
    } catch { #expect(error is CancellationError) }
}
