# Native text layout sources

Sources are vendored from https://github.com/CodeEditApp/CodeEditTextView at `d7ac3f11f22ec2e820187acce8f3a3fb7aa8ddec` (0.12.1; MIT; LICENSE).
The local manifest omits upstream test targets and the development-only SwiftLint plugin.

Local changes:
- `Typesetter.layoutTextUntilLineBreak` treats the suggested break as an end offset, subtracting the current start when creating the Core Text range. Previously, wrapped fragments after the first drew characters belonging to subsequent rows, overflowing into the right margin. The single-character fit check also uses the resulting length and allows oversized glyphs on empty rows so layout can make progress.
- The manifest depends on `DequeModule`, the only Swift Collections module used here, to avoid compiling unrelated collection types.
- Removed unused layout values and the disabled scroll animation branch, and made the unchanged attachment list a constant, resolving compiler warnings without changing behavior.

Keep these patches when updating upstream. `CodeEditorLayoutTests` checks that each Core Text line draws exactly its fragment's range, alongside right padding and mouse placement after resizing and scrolling.
