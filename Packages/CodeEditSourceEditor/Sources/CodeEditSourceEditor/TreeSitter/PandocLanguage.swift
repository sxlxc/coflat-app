import Foundation
import CodeEditLanguages
import SwiftTreeSitter
import PandocMarkdown
import PandocMarkdownInline

extension CodeLanguage {
    var editorLanguage: Language? {
        switch id {
        case .markdown: return Language(language: tree_sitter_pandoc_markdown())
        case .markdownInline: return Language(language: tree_sitter_pandoc_markdown_inline())
        default: return language
        }
    }

    var editorQuery: Query? {
        switch id {
        case .markdown: return Self.pandocBlockQuery
        case .markdownInline: return Self.pandocInlineQuery
        default: return TreeSitterModel.shared.query(for: id)
        }
    }

    private static let pandocBlockQuery = pandocQuery(.markdown, directory: "PandocMarkdown")
    private static let pandocInlineQuery = pandocQuery(.markdownInline, directory: "PandocMarkdownInline")

    private static func pandocQuery(_ language: CodeLanguage, directory: String) -> Query? {
        guard let parser = language.editorLanguage else { return nil }
        let directory = Bundle.module.resourceURL!.appendingPathComponent("PandocQueries/" + directory)
        do {
            let source = try ["highlights", "injections"].map {
                try String(contentsOf: directory.appendingPathComponent($0 + ".scm"), encoding: .utf8)
            }.joined(separator: "\n")
            return try Query(language: parser, data: Data(source.utf8))
        } catch {
            assertionFailure("Cannot load Pandoc highlighting queries: \(error)")
            return nil
        }
    }
}
