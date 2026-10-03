# Native editor sources

CodeEditSourceEditor Sources are vendored from https://github.com/CodeEditApp/CodeEditSourceEditor at `1fa4d3c3ffba007482111466cb9721416f97ae00` (MIT; LICENSE).
The local manifest omits the unused CodeEditSymbols import/dependency and development-only lint/test dependencies. This supports command-line builds without an identity override or an asset compiler.

PandocMarkdown and PandocMarkdownInline contain the generated C parsers/scanners and Tree-sitter headers from `sxlxc/pandocmd-languageserver` at `54f8664e24a9656cb7aed24560b567f9fa3683a2`, `vendor/tree-sitter-pandoc-markdown` (MIT; Pandoc-LICENSE). Queries are from `sxlxc/zed-pandoc-markdown` at `5529bd8ddb52572db3a108db03d00af98c5678ff` (MIT; Zed-Pandoc-LICENSE).

Local editor changes:
- The manifest declares the `_RopeModule` dependency used by range storage and line folding directly, rather than relying on CodeEditTextView to pull in all of Swift Collections.
- PandocLanguage resolves Markdown block/inline parsers and bundled queries.
- TreeSitterState resolves the Pandoc inline injection name.
- CaptureName and EditorTheme style markup captures; block heading styles remain beneath inline styles in TreeSitterClient+Highlight. TreeSitterClient orders outer captures before delimiters at the same offset so overlapping delimiter captures cannot discard emphasis.
- MinimapView hit testing respects hidden views so a disabled minimap cannot intercept clicks on the editor's right side; fallback hit testing retains superview coordinates. CodeEditorLayoutTests covers clicks near wrapped line ends.

Keep these patches when updating upstream. IntegrationCodeTests exercises markup colors/fonts, injected code, edits, and cursor visibility after switching modes.
