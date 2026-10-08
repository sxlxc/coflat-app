# Coflat for macOS

A small native macOS 27 application for the Coflat Pandoc Markdown editor. Swift/AppKit owns windows, document tabs, folders, and persistence; system WebKit hosts Coflat's CST-backed Markdown mode. A native Swift/AppKit code editor provides source editing and Tree-sitter syntax highlighting.

The app runs entirely from its bundle. Bun, Node, Pandoc, a web server, and the source checkout are not runtime requirements.

## Build and run

Requires Apple Silicon, macOS 27 or later, the macOS 27 SDK with Swift 6.4, Bun 1.4.2, and Node.js 22.12 or later (for the Vite/TypeScript build tools). Apple Command Line Tools are sufficient; full Xcode and a developer signing account are not required. This is a macOS app and cannot be compiled on Linux or Windows.

Clone this repository normally, then run the following from its root. No sibling repositories, submodule initialization, private Git credentials, or prebuilt editor files are needed. The first build needs internet access to download public npm and Swift package dependencies.

```sh
bun install --frozen-lockfile
bun run build
open build/Coflat.app
```

The build installs the vendored editor's dependencies, builds its public distribution, bundles its exported editor/styles and runtime peers, compiles an optimized Swift executable, generates the app icon, collects dependency notices, and ad-hoc signs `build/Coflat.app`. You can move that app to another folder on this Mac.

Native compilation, the web pipeline, and icon generation run in parallel. SwiftPM also parallelizes compilation using its default job count for the machine and reuses `.build` outputs on subsequent builds. The web pipeline refreshes `vendor/coflat/dist` before typechecking and bundling the app. The icon is cached in `.build/Coflat.icns` and regenerated when `scripts/icon.swift` changes or the cached file is removed. Packaging and signing wait for all build steps to succeed.

The frontend resolves `@chaoxu/coflat` to the vendored editor's **public `dist` entrypoints**, using Vite aliases and a TypeScript path mapping. It never imports Coflat's private editor/parser sources. Runtime peers are deduplicated in the app bundle.

## Dependencies and source layout

- `vendor/coflat/` contains the editor build inputs, including its nested `pandocmd-cst` parser snapshot and KaTeX patch. [UPSTREAM.md](vendor/coflat/UPSTREAM.md) records the exact source revision and update procedure.
- `Packages/CodeEditSourceEditor/` and `Packages/CodeEditTextView/` contain the patched native editor sources. Their `UPSTREAM.md` files record revisions and local changes.
- `bun.lock` pins the app's JavaScript dependencies; `vendor/coflat/bun.lock` pins the editor's dependencies. Builds install both with `--frozen-lockfile`.
- `Package.resolved` pins the remaining public Swift packages. Build and test scripts require these recorded versions. After intentionally changing Swift dependencies, run `swift package resolve` and commit the updated lockfile.
- `Sources/` contains the native app and document core; `web/` contains the WebKit host bridge; `scripts/` contains build and verification tools.

Keep vendored sources and lockfiles in version control. `node_modules/`, `vendor/coflat/dist/`, `.build/`, `web-dist/`, and `build/` are generated and ignored. To troubleshoot toolchain selection, check `swift --version`, `xcrun --sdk macosx --show-sdk-version`, `bun --version`, and `node --version`.

Update Coflat with `bun run update:coflat`, which fetches `dev` from `https://github.com/chaoxu/coflat.git` (or `COFLAT_UPSTREAM_REPO` if set) and records the exact commit in `vendor/coflat/UPSTREAM.md`. To select a commit or branch, use `bun run update:coflat -- <commit-or-ref>`. The updater replaces the build-input snapshot and removes obsolete files; it refuses uncommitted vendor changes unless you pass `--discard-local-changes` before the revision. Make editor changes in the upstream repository, then update and commit the snapshot here. Validate updates with `bun run check`, `bun run build`, and `bun run test:integration`.

## Use

- **Command-N:** new Markdown document. **Command-O:** open Markdown or UTF-8 text files. **Shift-Command-O:** open a project folder.
- Opening a folder shows a workspace with a file-selection hint and a New Document action. It does not create an untitled draft. Reopening an active project focuses its existing window.
- Select a text file in the native sidebar to open or focus its document tab. Each tab retains its editor, selection, and undo history. The Window menu supports moving a tab into its own window.
- Named documents autosave. **Command-S** explicitly saves; **Shift-Command-S** saves under another name. Closing an untitled document asks where to save it.
- Markdown documents have a **Coflat / Code** toolbar switch. Coflat is the default; the selected mode is remembered for each named file. Switching synchronizes unsaved text and transfers the selection. **Switching modes starts a new undo history.** Other text files open directly in Code mode.
- **Command-Z / Shift-Command-Z:** undo/redo. **Command-F:** focus the native toolbar search field. **Command-G / Shift-Command-G:** next/previous match, wrapping at the document ends. Return/Shift-Return also navigate while typing a query.
- Search covers the active document's source, including Markdown syntax, metadata, URLs, and math commands. The search field menu provides **Match Case** and **Whole Words**, both off by default; queries are literal text. A nonempty query replaces the file explorer with a native list of highlighted snippets and line numbers. Select a result to reveal its source in the editor; arrow keys navigate the list and Return focuses the editor. Clearing the query restores the previous file sidebar state. Escape from the field or results clears search and returns to editing. Queries and options stay with each open document tab but are not restored after quitting. Replacement controls are not included.
- The menu button beside the traffic lights contains **Show/Hide Sidebar**, **Files**, **Table of Contents**, and **Open Folder…**. The TOC and native section selector after the document title show level-one and level-two headings in Coflat mode. The selector displays the current section number and title, truncates long titles, and jumps to the chosen section. The sidebar choice is restored with the window. **Control-Command-S** also toggles the sidebar. Appearance follows the system.
- Explicit navigation reveals the cursor about 62.5% down the visible editor, within the document's scroll limits. This includes section and Option-click reference jumps, search results, and positions restored after external file changes; native Code-mode jumps use the same placement.
- Images, bibliography files, and CSL files resolve relative to the Markdown file, within its open project folder. Standalone documents use their containing directory. Parent-directory references work inside the selected project. Remote resources are not loaded; external web links open in your default browser.

YAML titles render inline math using the document's math macros. Image previews reveal their Markdown source when selected, so paths and alternative text remain editable.

The Preview-style unified toolbar combines AppKit's native Liquid Glass controls with its blurred scroll-edge background and a subtle separator that stays visible with or without toolbar hover. A viewport-sized `NSScrollView` hosts the web editor to enable the native blur; CodeMirror retains scrolling, and there is no custom glass overlay. Its inactive background stays brighter than the folder sidebar. Unsaved changes show “Edited” beneath the filename; saving or undoing back to saved content clears it. The editor extends to the bottom of the window without a status bar. Dragging an empty area of the top bar moves the window, including above the sidebar. The document scrolls underneath it without mirrored content; initial text and cursor scrolling account for the toolbar and tab bar. The sidebar heading leaves room for the traffic lights.

The sidebar lists visible entries, including generated folders, and loads subfolders asynchronously on demand. Dotfiles and Finder-hidden entries are omitted; they can still be opened through File → Open. Directory changes refresh only the affected branches. Files ending in `.md` and `.markdown` support both Coflat and Code modes. Other UTF-8 text files, including `.txt`, `.bib`, configuration files, and files without an extension, use CodeEditSourceEditor, a native monospace editor with line numbers, indentation, bracket pairing, undo/redo, and the same native search. Tree-sitter highlighting is selected from the filename and supported shebang/modeline hints; unsupported languages remain editable as plain text. Markdown Code mode uses the bundled Pandoc Markdown block/inline Tree-sitter grammars and the highlighting queries from the Pandoc Zed extension. Code mode does not load a web page. Text files share the same save, autosave, and recovery support. Binary files remain visible but cannot be edited. Symlinks are listed but directories linked through them are not traversed. Use Finder for file management. Reopen a document to refresh externally edited bibliography/image resources.

## Persistence and recovery

In Coflat mode, the editor/CST publishes the authoritative Markdown text. A private bridge delivers ordered, revisioned UTF-16 changes to a native persistence mirror. Full snapshots are used for initialization and explicit resynchronization, rather than being sent on every keystroke. Saves wait for pending acknowledgements; overlapping saves are serialized. Document activities queue without blocking the main event loop, so editor replies can finish even when another save or close is requested. Native file writes use NSDocument's safe-write path with immutable snapshots.

Code mode publishes ordered UTF-16 edits directly to the native document mirror. Saving verifies that the native editor and mirror agree. Pasted CR/CRLF is normalized before recording edits; the codec retains the original file format. Mode changes flush the active editor before changing the synchronization session, and inactive WebKit events cannot alter Code-mode documents.

The native codec retains the UTF-8 BOM and existing LF, CRLF, or CR separators, including mixed endings. New line breaks use the document's most common separator. Invalid UTF-8 is rejected. The editor and bridge use normalized LF coordinates.

Clean documents reload external edits. Autosave pauses when the disk version conflicts with local changes; an explicit save offers a replacement decision. Save As can keep both copies. A renderer restart restores the latest native-acknowledged text and resets undo history. A stalled synchronization call times out without blocking the native interface. Normal Save, Save As, and autosave pause until the editor is ready. A native recovery bar offers **Save Copy…** for the acknowledged text and **Reload…** with a warning about unsynchronized edits. Recovery copies cannot replace the original and do not clear its edited state. Cosmetic JavaScript call timeouts do not disable saving; replacing a page cancels all calls belonging to that page.

While editing, private recovery checkpoints are encoded off the main actor and written approximately once per second. Pending checkpoints are coalesced while storage is busy. They are stored in `~/Library/Application Support/Coflat/Recovery`. They protect untitled documents and edits not yet autosaved to the original. Following an abnormal exit, drafts are restored; if the original changed independently, recovered edits open as an untitled copy. A crash may lose changes that had not reached a checkpoint; a WebKit-only crash may lose changes not yet acknowledged by native code. Normal close removes the recovery record after the document close decision.

The application remembers named documents, tab order and selection, separate windows, empty folder workspaces, caret positions, window geometry, sidebar visibility, and expanded folders across launches. Untitled crash recovery is separate from that session list.

Selecting an already-open standalone document from a project workspace adopts the project's resource root after synchronizing pending edits. The editor is remounted to refresh cached relative resources; this resets undo history.

## Verification

```sh
bun install --frozen-lockfile # Once after cloning, or after app dependency changes
bun run check              # TypeScript, bridge tests, native Swift Testing
bun run build              # Release app bundle
bun run test:integration   # Launches an isolated native test app and real WKWebViews
python3 scripts/measure-launch.py # Ten fresh-process launch and memory samples
```

`bun run typecheck`, `bun run check`, `bun run build:web`, and `bun run test:integration` build the vendored editor automatically, so they work before a release build. `bun run build:editor` rebuilds only the editor distribution. Native tests use Swift Testing and SwiftPM's default build system without an Xcode project. Test-only entrypoints are excluded from release builds. Integration tests and launch measurements require a logged-in macOS graphical session; launch measurements also require Python 3 and `build/CoflatTests.app`, produced by `bun run test:integration`.

Integration fixtures exercise empty folder workspaces, asynchronous sidebar refresh, 650/850/1200-point layouts, native toolbar/tab layout, titlebar drag handling, actual bundle loading, CST/source agreement, Unicode, undo/redo, CRLF saving, tabs, renderer recovery, stale RPC cancellation, stalled-save protection, recovery copies, workspace adoption, session restoration, external edits/conflicts, Save As, local bibliography/images, search, a roughly 700 KB paper, and release of closed window controllers. They write compositor screenshots of the app's own windows under `build/test-results`, verify the native toolbar blur responds to document content and the inactive toolbar stays visibly brighter than the sidebar, and report measured typing/bridge times. Recovery storage and preferences are isolated from the production app, and AppKit window restoration is disabled for tests. A compositor-only toolbar assertion is reported at the end rather than preventing later persistence tests from running.

See [PERFORMANCE.md](PERFORMANCE.md) for measured results and unmet performance targets. Enable Safari inspection in a debug build with `COFLAT_INSPECTOR=1`; it is disabled by default and unavailable in release builds.

Before distribution, manually exercise Chinese/Japanese IME composition, VoiceOver, clipboard interactions with other applications, Save/Cancel sheets, and both system appearances. Simulated renderer-termination tests exercise the recovery handler; they do not forcibly terminate unrelated WebKit processes.

## Boundaries

This release is for local use and is ad-hoc signed, not notarized or App Store sandboxed. Its resource handler confines document resources to the selected file/folder context and does not expose a general filesystem bridge. AppKit and WebKit APIs are public.

Coflat's current editor/parser behavior is retained. Large structural edits can cost more than localized typing; timing results are not a latency guarantee for every Pandoc construct. Publication preview/export remains with the existing Pandoc/Lua tools. The app consumes Coflat’s public `getOutline()` API for cached CST heading data; it does not parse Markdown for navigation. Code mode uses a separate Tree-sitter parser for coloring, independently of Coflat’s Pandoc parser, and does not provide a TOC.

Build outputs, dependency directories, screenshots, and generated icons are ignored. The app includes Coflat's MIT license and generated third-party notices for JavaScript and Swift dependencies.

## Native editor dependency

CodeEditSourceEditor and CodeEditTextView are vendored at the revisions recorded in their `Packages/*/UPSTREAM.md` files, with transitive revisions in `Package.resolved`. CodeEditTextView includes a fix for wrapped rows drawing beyond their assigned text range. The upstream projects are still in development. No language server is configured, so IDE completion and diagnostics are not provided. IME composition and VoiceOver still need manual validation in Code mode.

`Packages/CodeEditSourceEditor` vendors the editor sources with the unused symbol dependency removed and Pandoc highlighting integrated. See its `UPSTREAM.md` for source revisions and local patches. Release builds omit debug information because the precompiled language grammars do not distribute the original debug object files; debug builds retain symbols.

The build scripts copy Swift package resource bundles into the app so language queries work outside the checkout. `COFLAT_CODE_ONLY=1 bun run test:integration` runs the focused native editor and Markdown mode-switching checks.
